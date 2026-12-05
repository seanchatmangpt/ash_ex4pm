defmodule AshEx4pm.BrceGateSubjectTest do
  # V2611-108: hidden / sensitive attributes must not enter the subject hash.
  use ExUnit.Case, async: false

  alias AshEx4pm.Changes.BrceGate
  alias AshEx4pm.Test.HiddenAttrResource

  defp changeset(params, secret \\ nil) do
    HiddenAttrResource
    |> Ash.Changeset.for_create(:create, Map.put(params, :secret, secret))
  end

  test "hidden attribute value does not change the subject hash" do
    a = changeset(%{label: "x"}, "secret-one")
    b = changeset(%{label: "x"}, "secret-two")

    assert a.attributes.secret == "secret-one"
    assert BrceGate.subject_hash(a, :hidden_create) == BrceGate.subject_hash(b, :hidden_create)
  end

  test "sensitive public attribute does not change the subject hash" do
    a = changeset(%{label: "x"}) |> Ash.Changeset.force_change_attribute(:token, "t1")
    b = changeset(%{label: "x"}) |> Ash.Changeset.force_change_attribute(:token, "t2")

    assert BrceGate.subject_hash(a, :hidden_create) == BrceGate.subject_hash(b, :hidden_create)
  end

  test "visible attribute still distinguishes subjects" do
    a = changeset(%{label: "x"})
    b = changeset(%{label: "y"})

    refute BrceGate.subject_hash(a, :hidden_create) == BrceGate.subject_hash(b, :hidden_create)
  end
end
