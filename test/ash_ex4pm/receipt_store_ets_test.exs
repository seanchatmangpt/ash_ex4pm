defmodule AshEx4pm.ReceiptStoreEtsTest do
  use ExUnit.Case, async: false

  alias AshEx4pm.ReceiptStore.Ets

  defp key, do: {:k, System.unique_integer([:positive])}

  defp entry(fp), do: %{fingerprint: fp, result: :r, receipt: %{}}

  defp now_ms, do: System.monotonic_time(:millisecond)

  # Deadline-checked poll on an observable; 1ms receive-yield between probes.
  defp eventually(fun, budget_ms \\ 3_000) do
    deadline = now_ms() + budget_ms
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      fun.() -> :ok
      now_ms() >= deadline -> flunk("condition not observed within budget")
      true -> yield_1ms(fun, deadline)
    end
  end

  defp yield_1ms(fun, deadline) do
    receive do
    after
      1 -> poll(fun, deadline)
    end
  end

  defp start_store(opts) do
    name = :"ets_store_#{System.unique_integer([:positive])}"
    start_supervised!({Ets, Keyword.put(opts, :name, name)})
    name
  end

  # A live process that reserves `k` and then blocks until told to stop.
  defp claimant(server, k, fp) do
    parent = self()

    pid =
      spawn(fn ->
        send(parent, {:claimed, self(), Ets.reserve(server, k, fp)})

        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:claimed, ^pid, :reserved}
    pid
  end

  defp stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  test "table is protected: non-owner writes raise, reads still work" do
    assert :ets.info(Ets, :protection) == :protected
    k = key()
    assert Ets.reserve(k, "fp") == :reserved

    assert_raise ArgumentError, fn ->
      :ets.insert(Ets, {k, {:sealed, entry("evil")}, :infinity, nil})
    end

    assert [{^k, {:in_flight, "fp"}, deadline, ref}] = :ets.lookup(Ets, k)
    assert is_integer(deadline) and is_reference(ref)
    Ets.release(k, "fp")
  end

  test "table name derives from the server name" do
    name = start_store([])
    assert :ets.info(name, :protection) == :protected
    k = key()
    assert Ets.reserve(name, k, "fp") == :reserved
    assert [{^k, {:in_flight, "fp"}, _, _}] = :ets.lookup(name, k)
    assert :ets.lookup(Ets, k) == []
  end

  test "child_spec ids follow the name so instances coexist" do
    assert Ets.child_spec(name: :a).id == :a
    assert Ets.child_spec([]).id == Ets
  end

  test "seal is compare-and-swap: needs own reservation, never overwrites a seal" do
    k = key()
    assert {:error, :seal_conflict} = Ets.seal(k, entry("fp"))

    assert Ets.reserve(k, "fp") == :reserved
    assert {:error, :seal_conflict} = Ets.seal(k, entry("other"))
    assert :ok = Ets.seal(k, entry("fp"))
    assert {:error, :seal_conflict} = Ets.seal(k, entry("fp"))
    assert {:sealed, %{fingerprint: "fp"}} = Ets.reserve(k, "fp")
  end

  test "release checks the fingerprint and never touches sealed rows" do
    k = key()
    assert Ets.reserve(k, "fp") == :reserved
    assert :ok = Ets.release(k, "other")
    assert {:in_flight, "fp"} = Ets.reserve(k, "fp")
    assert :ok = Ets.release(k, "fp")
    assert :reserved = Ets.reserve(k, "fp2")

    assert :ok = Ets.seal(k, entry("fp2"))
    assert :ok = Ets.release(k, "fp2")
    assert {:sealed, %{fingerprint: "fp2"}} = Ets.reserve(k, "fp2")
  end

  test "concurrent reserve yields exactly one :reserved" do
    k = key()
    parent = self()

    tasks =
      for _ <- 1..50 do
        Task.async(fn ->
          receive do
            :go -> :ok
          end

          res = Ets.reserve(k, "fp")
          send(parent, {:reserved_attempt, self(), res})

          receive do
            :done -> res
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))

    # Keep all claimants alive until every concurrent reserve attempt has
    # returned so a winning task exiting cannot fire {:DOWN} reap mid-race.
    results =
      for %{pid: pid} <- tasks do
        assert_receive {:reserved_attempt, ^pid, res}, 5_000
        res
      end

    Enum.each(tasks, &send(&1.pid, :done))
    assert Task.await_many(tasks, 5_000) == results

    assert Enum.count(results, &(&1 == :reserved)) == 1
    assert Enum.all?(results -- [:reserved], &(&1 == {:in_flight, "fp"}))
    Ets.release(k, "fp")
  end

  test "unavailable owner returns typed errors, not raises" do
    assert {:error, :receipt_store_unavailable} = Ets.reserve(:no_such_store, key(), "fp")
    assert {:error, :receipt_store_unavailable} = Ets.seal(:no_such_store, key(), entry("fp"))
    assert :ok = Ets.release(:no_such_store, key(), "fp")
  end

  describe "in-flight expiry" do
    test "crashed caller: monitor deletes its in-flight row (TTL far away)" do
      server = start_store(in_flight_ttl_ms: 600_000, reap_interval_ms: 600_000)
      k = key()
      pid = claimant(server, k, "fp")
      assert [{^k, {:in_flight, "fp"}, _, _}] = :ets.lookup(server, k)

      Process.exit(pid, :kill)
      eventually(fn -> :ets.lookup(server, k) == [] end)
      assert :reserved = Ets.reserve(server, k, "fp-new")
    end

    test "hung caller: reaper deletes the expired in-flight row (caller still alive)" do
      server = start_store(in_flight_ttl_ms: 20, reap_interval_ms: 5)
      k = key()
      pid = claimant(server, k, "fp")

      eventually(fn -> :ets.lookup(server, k) == [] end)
      assert Process.alive?(pid)
    end

    test "lazy expiry: reserve takes over an expired in-flight row" do
      server = start_store(in_flight_ttl_ms: 20, reap_interval_ms: 600_000)
      k = key()
      _pid = claimant(server, k, "fp-old")

      # The reaper never runs (interval 600s): only reserve-time expiry can free the row.
      eventually(fn -> Ets.reserve(server, k, "fp-new") == :reserved end)
      assert [{^k, {:in_flight, "fp-new"}, _, _}] = :ets.lookup(server, k)
    end

    test "sealed rows never expire" do
      # Long TTL: the seal can never be raced by lazy expiry of its own reservation.
      server = start_store(in_flight_ttl_ms: 600_000, reap_interval_ms: 1)
      witness_server = start_store(in_flight_ttl_ms: 5, reap_interval_ms: 1)
      k = key()
      witness = key()

      assert :reserved = Ets.reserve(server, k, "fp")
      assert :ok = Ets.seal(server, k, entry("fp"))

      # A short-TTL witness row being reaped proves the reaper sweeps run.
      assert :reserved = Ets.reserve(witness_server, witness, "w")
      eventually(fn -> :ets.lookup(witness_server, witness) == [] end)

      assert {:sealed, %{fingerprint: "fp"}} = Ets.reserve(server, k, "fp")
    end

    test "seal-then-death: the dead caller's sealed entry survives" do
      server = start_store(in_flight_ttl_ms: 600_000, reap_interval_ms: 600_000)
      parent = self()
      sealed_k = key()
      pending_k = key()

      pid =
        spawn(fn ->
          :reserved = Ets.reserve(server, sealed_k, "fp")
          :ok = Ets.seal(server, sealed_k, entry("fp"))
          :reserved = Ets.reserve(server, pending_k, "fp2")
          send(parent, :ready)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :ready
      stop(pid)

      eventually(fn -> :ets.lookup(server, pending_k) == [] end)
      assert {:sealed, %{fingerprint: "fp"}} = Ets.reserve(server, sealed_k, "fp")
    end

    test "seal with the matching fingerprint succeeds after expiry; a different one conflicts" do
      server = start_store(in_flight_ttl_ms: 1, reap_interval_ms: 600_000)
      k = key()
      witness = key()
      assert :reserved = Ets.reserve(server, k, "fp")
      assert :reserved = Ets.reserve(server, witness, "w")

      [{^k, _, deadline, _}] = :ets.lookup(server, k)
      [{^witness, _, witness_deadline, _}] = :ets.lookup(server, witness)
      eventually(fn -> now_ms() >= max(deadline, witness_deadline) end)

      # The deadline has passed and the reaper has not run: the rows are still
      # in flight, so a mismatched fingerprint conflicts and the owner's seal wins.
      assert [{^k, {:in_flight, "fp"}, _, _}] = :ets.lookup(server, k)
      assert [{^witness, {:in_flight, "w"}, _, _}] = :ets.lookup(server, witness)
      assert {:error, :seal_conflict} = Ets.seal(server, k, entry("other"))
      assert :ok = Ets.seal(server, k, entry("fp"))
      assert [{^k, {:sealed, %{fingerprint: "fp"}}, :infinity, nil}] = :ets.lookup(server, k)

      # A reaper sweep (forced; the call after it is ordered behind it in the
      # owner's mailbox) must not delete the sealed row even though its
      # original in-flight deadline is long past.
      send(Process.whereis(server), :reap)
      assert :reserved = Ets.reserve(server, key(), "sync")

      # Witness: the expired in-flight row was actually reaped by that sweep, so
      # a renamed :reap message cannot leave this assertion vacuous.
      assert :ets.lookup(server, witness) == []
      assert [{^k, {:sealed, %{fingerprint: "fp"}}, :infinity, nil}] = :ets.lookup(server, k)
      assert {:sealed, %{fingerprint: "fp"}} = Ets.reserve(server, k, "fp")
    end

    test "default TTL reads :ash_ex4pm :receipt_in_flight_ttl_ms" do
      Application.put_env(:ash_ex4pm, :receipt_in_flight_ttl_ms, 123_456)
      on_exit(fn -> Application.delete_env(:ash_ex4pm, :receipt_in_flight_ttl_ms) end)

      server = start_store([])
      k = key()
      before = now_ms()
      assert :reserved = Ets.reserve(server, k, "fp")
      [{^k, _, deadline, _}] = :ets.lookup(server, k)

      assert deadline - before >= 123_456
      assert deadline - now_ms() <= 123_456
    end
  end
end
