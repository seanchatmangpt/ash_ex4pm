defmodule AshEx4pm.Evidence.RealtimeBridgeTest do
  use ExUnit.Case, async: false

  alias AshEx4pm.Evidence.RealtimeBridge

  test "concurrent pushes are never lost and drain is oldest-first per producer" do
    start_supervised!({RealtimeBridge, capacity: 10_000})

    producers = 20
    per = 100

    tasks =
      for p <- 1..producers do
        Task.async(fn -> for i <- 1..per, do: :ok = RealtimeBridge.push({p, i}) end)
      end

    Task.await_many(tasks, 10_000)

    drained = RealtimeBridge.drain()
    assert length(drained) == producers * per
    assert RealtimeBridge.size() == 0

    for p <- 1..producers do
      assert for({^p, i} <- drained, do: i) == Enum.to_list(1..per)
    end
  end

  test "pushes racing a drain are either drained or retained, never dropped" do
    start_supervised!({RealtimeBridge, capacity: 10_000})
    total = 2_000

    done = :atomics.new(1, [])

    pusher =
      Task.async(fn ->
        for i <- 1..total, do: RealtimeBridge.push(i)
        :atomics.put(done, 1, 1)
      end)

    drainer =
      Task.async(fn ->
        Stream.repeatedly(fn -> RealtimeBridge.drain() end)
        |> Enum.reduce_while([], fn batch, acc ->
          acc = acc ++ batch
          if :atomics.get(done, 1) == 0, do: {:cont, acc}, else: {:halt, acc}
        end)
      end)

    Task.await(pusher, 10_000)
    seen = Task.await(drainer, 10_000) ++ RealtimeBridge.drain()
    assert Enum.sort(seen) == Enum.to_list(1..total)
  end

  test "capacity bounds the ring, evicting oldest" do
    start_supervised!({RealtimeBridge, capacity: 5})
    for i <- 1..12, do: RealtimeBridge.push(i)
    assert RealtimeBridge.size() == 5
    assert RealtimeBridge.drain() == Enum.to_list(8..12)
  end
end
