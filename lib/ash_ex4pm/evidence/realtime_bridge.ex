defmodule AshEx4pm.Evidence.RealtimeBridge do
  @moduledoc """
  Bounded ring buffer of evidence events in a `:protected` `:ordered_set` ETS
  table owned by this GenServer.

  Every write (`push/1`, `drain/0`) goes through the owner, so sequence
  numbers, insertion and eviction are one atomic step: after a push the ring
  holds exactly the integer keys in `(seq - capacity, seq]` that have not been
  drained. Reads (`size/0`, `capacity/0`) hit the table directly. Rows
  `:seq` and `:capacity` sit beside the event rows (atoms sort after integers,
  so event rows are exactly the integer keys).
  """
  use GenServer

  @table :ash_ex4pm_evidence_ring

  @doc "Opts: `:capacity` (default: app env :ash_ex4pm :bridge_capacity, else 10_000)."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    capacity =
      Keyword.get_lazy(opts, :capacity, fn ->
        Application.get_env(:ash_ex4pm, :bridge_capacity, 10_000)
      end)

    :ets.new(@table, [:ordered_set, :protected, :named_table, read_concurrency: true])
    :ets.insert(@table, [{:seq, 0}, {:capacity, capacity}])
    {:ok, %{capacity: capacity}}
  end

  @doc """
  Producer-side emit: atomically takes the next sequence number, inserts the
  item and evicts every row at or below `seq - capacity`. Returns
  `{:error, :bridge_not_running}` if the owner is not running.
  """
  @spec push(term()) :: :ok | {:error, :bridge_not_running}
  def push(item), do: call({:push, item})

  @doc """
  Drain the ring: returns events oldest-first and clears the buffer, or
  `{:error, :bridge_not_running}`.
  """
  @spec drain() :: [term()] | {:error, :bridge_not_running}
  def drain, do: call(:drain)

  @doc "Current ring occupancy; `0` when the bridge is not running."
  @spec size() :: non_neg_integer()
  def size do
    case :ets.whereis(@table) do
      :undefined -> 0
      _ref -> :ets.info(@table, :size) - 2
    end
  end

  @doc """
  Configured ring capacity: the running table's `:capacity` row, else (not
  running) app env :ash_ex4pm :bridge_capacity, else 10_000.
  """
  @spec capacity() :: pos_integer()
  def capacity do
    with ref when ref != :undefined <- :ets.whereis(@table),
         [{:capacity, cap}] <- :ets.lookup(@table, :capacity) do
      cap
    else
      _ -> Application.get_env(:ash_ex4pm, :bridge_capacity, 10_000)
    end
  end

  @impl true
  def handle_call({:push, item}, _from, %{capacity: capacity} = state) do
    seq = :ets.update_counter(@table, :seq, 1)
    :ets.insert(@table, {seq, item})

    :ets.select_delete(@table, [
      {{:"$1", :_}, [{:andalso, {:is_integer, :"$1"}, {:"=<", :"$1", seq - capacity}}], [true]}
    ])

    {:reply, :ok, state}
  end

  def handle_call(:drain, _from, state) do
    {:reply, drain_acc([]), state}
  end

  defp drain_acc(acc) do
    case :ets.first(@table) do
      key when is_integer(key) ->
        [{^key, item}] = :ets.take(@table, key)
        drain_acc([item | acc])

      _ ->
        Enum.reverse(acc)
    end
  end

  defp call(msg) do
    GenServer.call(__MODULE__, msg)
  catch
    :exit, _ -> {:error, :bridge_not_running}
  end
end
