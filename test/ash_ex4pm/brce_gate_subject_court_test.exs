defmodule AshEx4pm.BrceGateSubjectCourtTest do
  # V2611-142: BrceGate subject = digest(%{base, operation, intent}) with a
  # static, actor-independent protected-field set.
  use ExUnit.Case, async: false

  alias AshEx4pm.Changes.{BrceGate, ReceiptedAction}
  alias AshEx4pm.Test.{RestrictiveFieldPolicyResource, SensitiveGatedResource}

  @op :sensitive_create
  @capable %{capabilities: [:do]}

  defp create_cs(params, actor \\ nil) do
    Ash.Changeset.for_create(SensitiveGatedResource, :create, params, actor: actor)
  end

  defp persisted!(params) do
    SensitiveGatedResource
    |> Ash.Changeset.for_create(:create, params, actor: @capable)
    |> Ash.create!()
  end

  defp update_cs(record, params, actor \\ nil) do
    Ash.Changeset.for_update(record, :update, params, actor: actor)
  end

  test "field hidden by an explicit field policy does not change the subject hash" do
    a = create_cs(%{label: "x", internal_note: "note-one"})
    b = create_cs(%{label: "x", internal_note: "note-two"})

    assert a.attributes.internal_note == "note-one"
    assert :internal_note in BrceGate.protected_fields(SensitiveGatedResource)
    assert BrceGate.subject_hash(a, @op) == BrceGate.subject_hash(b, @op)

    refute BrceGate.subject_hash(a, @op) ==
             BrceGate.subject_hash(create_cs(%{label: "y", internal_note: "note-one"}), @op)
  end

  test "subject hash is independent of the actor" do
    params = %{label: "x", internal_note: "n"}
    seeing = create_cs(params, %{can_see: true})
    blind = create_cs(params, %{can_see: false})
    anonymous = create_cs(params)

    h = BrceGate.subject_hash(seeing, @op)
    assert h == BrceGate.subject_hash(blind, @op)
    assert h == BrceGate.subject_hash(anonymous, @op)
  end

  test "a restrictive :* field policy protects every non-primary-key attribute" do
    protected = BrceGate.protected_fields(RestrictiveFieldPolicyResource)
    assert MapSet.equal?(protected, MapSet.new([:label, :note]))

    cs = fn params ->
      Ash.Changeset.for_create(RestrictiveFieldPolicyResource, :create, params)
    end

    a = cs.(%{label: "a", note: "n1"})
    b = cs.(%{label: "b", note: "n2"})

    assert BrceGate.visible_intent(a) == %{}

    assert BrceGate.subject_hash(a, :restrictive_create) ==
             BrceGate.subject_hash(b, :restrictive_create)
  end

  test "operation and primary key separate subjects; create and update never collide" do
    r1 = persisted!(%{label: "one"})
    r2 = persisted!(%{label: "two"})

    u1 = BrceGate.subject_hash(update_cs(r1, %{label: "z"}), :sensitive_update)
    u2 = BrceGate.subject_hash(update_cs(r2, %{label: "z"}), :sensitive_update)
    refute u1 == u2

    assert u1 == BrceGate.subject_hash(update_cs(r1, %{label: "z"}), :sensitive_update)
    refute u1 == BrceGate.subject_hash(update_cs(r1, %{label: "z"}), :other_operation)
    refute u1 == BrceGate.subject_hash(create_cs(%{label: "z"}), :sensitive_update)
  end

  test "create hash is stable across generated ids and unsupplied defaults" do
    a = create_cs(%{label: "x"})
    b = create_cs(%{label: "x"})

    # Defaulted attribute (flag) not supplied: framework-generated, not intent.
    assert BrceGate.visible_intent(a) == %{label: "x"}
    assert BrceGate.subject_hash(a, @op) == BrceGate.subject_hash(b, @op)

    # Supplying the defaulted attribute IS intent, via atom or string key.
    supplied = create_cs(%{label: "x", flag: false})
    string_keyed = create_cs(%{"label" => "x", "flag" => false})

    refute BrceGate.subject_hash(supplied, @op) == BrceGate.subject_hash(a, @op)
    assert BrceGate.subject_hash(supplied, @op) == BrceGate.subject_hash(string_keyed, @op)
  end

  test "update base is the atom-keyed identity subject of the record" do
    record = persisted!(%{label: "one"})
    cs = update_cs(record, %{})

    expected =
      Ex4pm.Core.Hash.digest(%{
        base: ReceiptedAction.identity_subject_hash(SensitiveGatedResource, %{id: record.id}),
        operation: :sensitive_update,
        intent: %{}
      })

    assert BrceGate.subject_hash(cs, :sensitive_update) == expected
  end

  test "evidence integration: the stored outcome receipt carries the intent-derived subject" do
    hashes_before = Ex4pm.Evidence.Store.all(Ex4pm.Evidence.Store) |> MapSet.new(& &1.hash)
    params = %{label: "evidence-#{System.unique_integer([:positive])}", internal_note: "secret"}

    {:ok, _record} =
      SensitiveGatedResource
      |> Ash.Changeset.for_create(:create, params, actor: @capable)
      |> Ash.create()

    expected = BrceGate.subject_hash(create_cs(params), @op)

    subjects =
      Ex4pm.Evidence.Store.all(Ex4pm.Evidence.Store)
      |> Enum.reject(&MapSet.member?(hashes_before, &1.hash))
      |> Enum.filter(&match?(%{operation: @op}, &1))
      |> Enum.map(& &1.subject_hash)

    assert subjects != []
    assert Enum.all?(subjects, &(&1 == expected))
  end
end
