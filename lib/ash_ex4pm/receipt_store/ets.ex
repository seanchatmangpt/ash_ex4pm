defmodule AshEx4pm.ReceiptStore.Ets do
  @moduledoc """
  Real ETS-backed `AshEx4pm.ReceiptStore`: durable for the runtime of the
  owning process (start it under `AshEx4pm.Supervisor`, or add
  `AshEx4pm.ReceiptStore.Ets` to your own supervision tree).

  The GenServer owns a named `:protected` table whose name is the server name
  (`:name` option, default `AshEx4pm.ReceiptStore.Ets`). Every mutation
  (`reserve/2`, `seal/2`, `release/2`) is serialized through the owner, so
  reservation is atomic and `seal/2` is a compare-and-swap: it only succeeds
  against a reservation with the caller's fingerprint and never overwrites a
  sealed entry (`{:error, :seal_conflict}` otherwise). If the owner is not
  running every callback returns `{:error, :receipt_store_unavailable}` rather
  than raising.

  Rows are `{key, state, deadline_ms, mon_ref}` with `state` either
  `{:in_flight, fingerprint}` or `{:sealed, entry}`.

  ## In-flight expiry

  An in-flight reservation must not outlive its claimant forever:

    * the owner monitors the reserving process (only when a row was inserted);
      if it dies while the row is still `:in_flight` the row is deleted;
    * a reaper (`Process.send_after`) deletes `:in_flight` rows whose deadline
      (`monotonic ms`) has passed -- covers a hung but alive claimant;
    * `reserve/2` on an expired `:in_flight` row takes the row over;
    * `seal/2` with the matching fingerprint succeeds even after expiry, as
      long as the row has not been replaced by a different fingerprint;
    * sealed rows never expire.

  Options: `:name`, `:in_flight_ttl_ms` (default
  `Application.get_env(:ash_ex4pm, :receipt_in_flight_ttl_ms, 300_000)`),
  `:reap_interval_ms` (default `max(div(ttl, 2), 1)`).

  Every callback also has an arity variant taking the server name first
  (`reserve/3`, `seal/3`, `release/3`).
  """
  @behaviour AshEx4pm.ReceiptStore

  use GenServer

  @default_ttl_ms 300_000

  @doc "Child spec keyed by the server name so several instances can coexist."
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)

    ttl =
      Keyword.get_lazy(opts, :in_flight_ttl_ms, fn ->
        Application.get_env(:ash_ex4pm, :receipt_in_flight_ttl_ms, @default_ttl_ms)
      end)

    reap_interval = Keyword.get(opts, :reap_interval_ms, max(div(ttl, 2), 1))

    table = :ets.new(name, [:set, :protected, :named_table, {:read_concurrency, true}])
    schedule_reap(reap_interval)
    {:ok, %{table: table, ttl: ttl, reap_interval: reap_interval}}
  end

  @impl AshEx4pm.ReceiptStore
  def reserve(key, fingerprint), do: reserve(__MODULE__, key, fingerprint)

  @impl AshEx4pm.ReceiptStore
  def seal(key, entry), do: seal(__MODULE__, key, entry)

  @impl AshEx4pm.ReceiptStore
  def release(key, fingerprint), do: release(__MODULE__, key, fingerprint)

  @doc "`reserve/2` against the store registered as `server`."
  def reserve(server, key, fingerprint), do: call(server, {:reserve, key, fingerprint})

  @doc "`seal/2` against the store registered as `server`."
  def seal(server, key, entry), do: call(server, {:seal, key, entry})

  @doc "`release/2` against the store registered as `server`; always `:ok`."
  def release(server, key, fingerprint) do
    case call(server, {:release, key, fingerprint}) do
      {:error, _} -> :ok
      :ok -> :ok
    end
  end

  @impl GenServer
  def handle_call({:reserve, key, fingerprint}, {pid, _tag}, state) do
    {:reply, do_reserve(state, key, fingerprint, pid), state}
  end

  def handle_call({:seal, key, %{fingerprint: fp} = entry}, _from, %{table: table} = state) do
    reply =
      case :ets.lookup(table, key) do
        [{^key, {:in_flight, ^fp}, _deadline, ref}] ->
          demonitor(ref)
          true = :ets.insert(table, {key, {:sealed, entry}, :infinity, nil})
          :ok

        _ ->
          {:error, :seal_conflict}
      end

    {:reply, reply, state}
  end

  def handle_call({:seal, _key, _entry}, _from, state) do
    {:reply, {:error, :seal_conflict}, state}
  end

  def handle_call({:release, key, fingerprint}, _from, %{table: table} = state) do
    case :ets.lookup(table, key) do
      [{^key, {:in_flight, ^fingerprint}, _deadline, ref}] ->
        demonitor(ref)
        :ets.delete(table, key)

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{table: table} = state) do
    :ets.match_delete(table, {:_, {:in_flight, :_}, :_, ref})
    {:noreply, state}
  end

  def handle_info(:reap, %{table: table, reap_interval: interval} = state) do
    now = now_ms()

    expired =
      :ets.select(table, [
        {{:"$1", {:in_flight, :_}, :"$2", :"$3"}, [{:<, :"$2", now}], [{{:"$1", :"$3"}}]}
      ])

    for {key, ref} <- expired do
      demonitor(ref)
      :ets.delete(table, key)
    end

    schedule_reap(interval)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # The owner is the sole writer, so lookup-then-insert is race-free.
  defp do_reserve(%{table: table, ttl: ttl}, key, fingerprint, pid) do
    case :ets.lookup(table, key) do
      [] ->
        insert_in_flight(table, key, fingerprint, pid, ttl)

      [{^key, {:sealed, entry}, _deadline, _ref}] ->
        {:sealed, entry}

      [{^key, {:in_flight, existing}, deadline, ref}] ->
        if now_ms() >= deadline do
          demonitor(ref)
          insert_in_flight(table, key, fingerprint, pid, ttl)
        else
          {:in_flight, existing}
        end
    end
  end

  defp insert_in_flight(table, key, fingerprint, pid, ttl) do
    ref = Process.monitor(pid)
    true = :ets.insert(table, {key, {:in_flight, fingerprint}, now_ms() + ttl, ref})
    :reserved
  end

  defp demonitor(nil), do: :ok
  defp demonitor(ref), do: Process.demonitor(ref, [:flush])

  defp schedule_reap(interval), do: Process.send_after(self(), :reap, interval)

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp call(server, msg) do
    GenServer.call(server, msg)
  catch
    :exit, _ -> {:error, :receipt_store_unavailable}
  end
end
