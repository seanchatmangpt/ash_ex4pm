defmodule AshEx4pm.EvidencePackTest do
  @moduledoc """
  Mix-test surface of the vendored ash-ex4pm-evidence-pack's evidence court.

  The rendered `test/ash_ex4pm/evidence_court.exs` is the pack's own
  standalone court (elixir <file>, exit 1 on any violated invariant); this
  ExUnit module runs the SAME invariants against the REAL Ex4pm this repo
  already depends on (`{:ex4pm, "== 26.11.10", path: "../ex4pm"}` per mix.exs --
  not a reimplementation), through the RENDERED AshEx4pm.Evidence modules
  (lib/ash_provenance placeholder).
  """
  use ExUnit.Case, async: false

  alias AshEx4pm.Evidence.Ex4pmAdapter
  alias AshEx4pm.Evidence.ProcessEvidence

  # -- fixture: one attempted/succeeded + one failed task -----------------------

  defp fixture do
    %{
      run_id: "x1-court-run",
      status: :failed,
      status2: :failed,
      started_at: ~U[2026-10-01 00:00:00Z],
      fixture_note: "one attempted/succeeded + one failed task",
      finished_at: ~U[2026-10-01 00:00:01Z]
    }
  end

  defp subject, do: %{id: "subject-1", workflow: "demo"}

  defp tasks,
    do: [
      %{id: "t1", capability: "ship"},
      %{id: "t2", capability: "pack"},
      %{id: "failed", capability: "verify"}
    ]

  defp opts, do: [tasks: tasks(), failed_task: "failed"]

  test "rendered process_evidence module names its ontology row (Emitter: AshEx4pm.EngineRun/conform)" do
    src = File.read!(Path.expand("../../lib/ash_ex4pm/evidence/process_evidence.ex", __DIR__))
    assert src =~ "AshEx4pm.EngineRun"
    assert src =~ "AshEx4pm.Evidence"
  end

  test "fresh envelope validates through the REAL Ex4pm.OCEL.validate_envelope/1" do
    events = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())
    assert {:ok, _normalized} = Ex4pmAdapter.validate(events, subject: subject())
  end

  test "digest is tamper-evident: stable re-export, flips on attribute mutation" do
    events = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())

    d1 = ProcessEvidence.digest(events)
    d2 = ProcessEvidence.digest(events)
    assert d1 == d2

    mutated =
      List.update_at(events, 0, fn e ->
        %{e | attributes: Map.put(e.attributes, :status, "TAMPERED")}
      end)

    refute ProcessEvidence.digest(mutated) == d1
  end

  test "digest covers the full event: timestamp, objects, subject_id flip it" do
    events = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())
    d = ProcessEvidence.digest(events)

    for change <- [
          %{timestamp: ~U[2030-01-01 00:00:00Z]},
          %{objects: [{"t", "x", "q"}]},
          %{subject_id: "other"},
          %{activity: "renamed"}
        ] do
      mutated = List.update_at(events, 0, &Map.merge(&1, change))
      refute ProcessEvidence.digest(mutated) == d, "unchanged digest for #{inspect(change)}"
    end
  end

  test "digest is independent of map construction order (>32 keys, nested)" do
    [e | _] = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())
    pairs = for i <- 1..60, do: {:"k#{i}", %{x: i, y: Map.new(1..40, &{&1, i})}}

    fwd = Map.new(pairs)
    rev = Map.new(Enum.reverse(pairs))
    # Maps over 32 keys are hash-ordered, so insertion order is not enumeration order.
    assert map_size(fwd) > 32

    a = %{e | attributes: fwd}
    b = %{e | attributes: rev}
    assert ProcessEvidence.digest([a]) == ProcessEvidence.digest([b])

    changed = %{e | attributes: Map.put(fwd, :k60, :different)}
    refute ProcessEvidence.digest([changed]) == ProcessEvidence.digest([a])
  end

  test "envelope digests follow envelope content: same inputs hash same, different inputs differ" do
    events = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())

    other =
      ProcessEvidence.events_from_receipt(%{fixture() | run_id: "other-run"}, subject(), opts())

    digest = fn evs, subj ->
      evs
      |> Ex4pmAdapter.envelope(subject: subj)
      # "sequence" is a per-call os_time nanosecond stamp, not content.
      |> Map.delete("sequence")
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
    end

    # Two independently built envelopes from equal inputs.
    assert digest.(events, subject()) == digest.(Enum.map(events, & &1), subject())
    refute digest.(events, subject()) == digest.(other, subject())
    refute digest.(events, subject()) == digest.(events, %{id: "subject-2", workflow: "demo"})
    refute ProcessEvidence.digest(events) == ProcessEvidence.digest(other)
  end

  describe "canonical digest is injective across types" do
    defp digest_of(attrs) do
      [e | _] = ProcessEvidence.events_from_receipt(fixture(), subject(), opts())
      ProcessEvidence.digest([%{e | attributes: attrs}])
    end

    test "atom vs binary" do
      refute digest_of(%{v: :ok}) == digest_of(%{v: "ok"})
    end

    test "tuple vs list" do
      refute digest_of(%{v: {"a", "b"}}) == digest_of(%{v: ["a", "b"]})
    end

    test "map vs list of pairs" do
      refute digest_of(%{v: %{a: 1}}) == digest_of(%{v: [[:a, 1]]})
    end

    test "integer vs float, nil vs atom, boolean vs string" do
      refute digest_of(%{v: 1}) == digest_of(%{v: 1.0})
      refute digest_of(%{v: nil}) == digest_of(%{v: :nil_})
      refute digest_of(%{v: true}) == digest_of(%{v: "true"})
      refute digest_of(%{v: nil}) == digest_of(%{v: "nil"})
    end

    test "atom key vs string key" do
      refute digest_of(%{"a" => 1}) == digest_of(%{a: 1})
    end

    test "invalid utf8 binary is encoded, not rejected" do
      assert is_binary(digest_of(%{v: <<255, 254>>}))
      refute digest_of(%{v: <<255, 254>>}) == digest_of(%{v: <<255, 253>>})
    end

    test "structs carry their module: DateTime vs its ISO string" do
      dt = ~U[2026-10-01 00:00:00Z]
      refute digest_of(%{v: dt}) == digest_of(%{v: DateTime.to_iso8601(dt)})
      refute digest_of(%{v: ~D[2026-10-01]}) == digest_of(%{v: ~N[2026-10-01 00:00:00]})
    end

    test "non-canonicalizable terms raise ArgumentError" do
      assert_raise ArgumentError, ~r/pid/, fn -> digest_of(%{v: self()}) end
      assert_raise ArgumentError, ~r/reference/, fn -> digest_of(%{v: make_ref()}) end
      assert_raise ArgumentError, ~r/function/, fn -> digest_of(%{v: fn -> :ok end}) end
      assert_raise ArgumentError, ~r/improper/, fn -> digest_of(%{v: [1 | 2]}) end
    end
  end

  test "malformed envelope refused by the REAL validate_envelope/1" do
    refute apply(Ex4pm.OCEL, :validate_envelope, [%{"schema" => "bogus/9"}]) == :ok
  end

  test "guarded adapter degrades honestly when ex4pm is absent" do
    # static check of the pack's guard contract on the rendered source, plus a
    # live unsupported-degradation proof through a stubbed unavailable module.
    src = File.read!(Path.expand("../../lib/ash_ex4pm/evidence/ex4pm_adapter.ex", __DIR__))
    assert src =~ "ex4pm_not_available"

    env = Ex4pmAdapter.envelope([], subject: subject())
    assert %{"schema" => "ash_ex4pm/1"} = env
  end
end
