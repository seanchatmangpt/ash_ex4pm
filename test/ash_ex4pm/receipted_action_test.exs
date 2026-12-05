defmodule AshEx4pm.Changes.ReceiptedActionTest do
  @moduledoc """
  Chicago-style: real Ash resource on the real ETS data layer, real
  `Ex4pm.Evidence.BRCE` / `Ex4pm.Evidence.Store`, real
  `AshEx4pm.ReceiptStore.Ets`. Assertions are on persisted state
  (record counts, re-read records), returned metadata and real receipt
  recomputation -- no interaction doubles.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshEx4pm.Changes.ReceiptedAction
  alias AshEx4pm.Errors.Refused
  alias AshEx4pm.Test.ReceiptedResource

  @capable %{capabilities: [:do]}

  defp label, do: "r-" <> Integer.to_string(System.unique_integer([:positive]))

  defp count(label) do
    ReceiptedResource
    |> Ash.Query.filter(label == ^label)
    |> Ash.read!(authorize?: false)
    |> length()
  end

  defp create(params, actor) do
    ReceiptedResource
    |> Ash.Changeset.for_create(:create, params, actor: actor)
    |> Ash.create()
  end

  defp refusal_reason({:error, error}) do
    error
    |> Ash.Error.to_error_class()
    |> Map.fetch!(:errors)
    |> Enum.find_value(fn
      %Refused{reason: reason} -> reason
      _ -> nil
    end)
  end

  test "unauthorized DO is refused and the record is NOT created" do
    l = label()
    result = create(%{label: l}, %{capabilities: []})

    assert {:authority_refused, :authority_denied} = refusal_reason(result)
    assert count(l) == 0

    # no actor => empty authority map => still refused, never ambient authority
    assert {:authority_refused, :authority_denied} = refusal_reason(create(%{label: l}, nil))

    assert count(l) == 0
  end

  test "authorized create persists and carries a receipt binding the real consequence" do
    l = label()
    assert {:ok, record} = create(%{label: l}, @capable)
    assert count(l) == 1

    meta = ReceiptedAction.receipt(record)
    assert meta.replay == :fresh
    assert meta.standing == :alive
    assert meta.operation == :receipted_create
    assert "sha256:" <> _ = meta.authority
    assert meta.subject == ReceiptedAction.subject_hash(ReceiptedResource, nil)

    # the consequence digest is recomputable from the real persisted record
    persisted = Ash.get!(ReceiptedResource, record.id, authorize?: false)
    assert meta.consequence_term.primary_key == %{id: persisted.id}
    assert meta.consequence_term.changed.label == persisted.label
    assert meta.consequence == Ex4pm.Core.Hash.digest(meta.consequence_term)
    assert meta.receipt.artifact_hash == meta.consequence

    # the outcome receipt is real, stored, and chained to its pending receipt
    assert {:ok, %{replay: :match}} = Ex4pm.Evidence.Replay.verify(meta.receipt)
    assert {:ok, stored} = Ex4pm.Evidence.Store.get(meta.receipt_hash)
    assert stored.parent_hash == meta.pending_hash
    assert {:ok, %{phase: :pending}} = Ex4pm.Evidence.Store.get(meta.pending_hash)
  end

  test "same idempotency key + same input replays without a second mutation" do
    l = label()
    key = "req-" <> l
    assert {:ok, first} = create(%{label: l, request_id: key}, @capable)
    assert count(l) == 1

    assert {:ok, second} = create(%{label: l, request_id: key}, @capable)
    assert count(l) == 1
    assert second.id == first.id

    meta = ReceiptedAction.receipt(second)
    assert meta.replay == :known_replay
    assert meta.replay_verification == :match
    assert meta.idempotency_key == key
    assert meta.receipt_hash == ReceiptedAction.receipt(first).receipt_hash
  end

  test "same idempotency key + different input is refused before mutation" do
    l = label()
    other = label()
    key = "req-" <> l
    assert {:ok, _} = create(%{label: l, request_id: key}, @capable)

    assert {:idempotency_conflict, ^key} =
             refusal_reason(create(%{label: other, request_id: key}, @capable))

    assert count(other) == 0
    assert count(l) == 1
  end

  test "unauthorized actor replaying an existing idempotency key is refused" do
    l = label()
    key = "req-" <> l
    assert {:ok, _first} = create(%{label: l, request_id: key}, @capable)
    assert count(l) == 1

    assert {:authority_refused, :authority_denied} =
             refusal_reason(create(%{label: l, request_id: key}, %{capabilities: []}))

    assert {:authority_refused, :authority_denied} =
             refusal_reason(create(%{label: l, request_id: key}, nil))

    assert count(l) == 1
  end

  test "idempotency keys are scoped by actor and authority" do
    l = label()
    key = "req-" <> l
    actor_a = %{id: :actor_a, capabilities: [:do]}
    actor_b = %{id: :actor_b, capabilities: [:do]}
    broader_authority = %{id: :actor_a, capabilities: [:do, :extra]}

    assert {:ok, first} = create(%{label: l, request_id: key}, actor_a)
    assert {:ok, second} = create(%{label: l, request_id: key}, actor_b)
    assert {:ok, third} = create(%{label: l, request_id: key}, broader_authority)

    assert count(l) == 3
    assert length(Enum.uniq([first.id, second.id, third.id])) == 3
    assert ReceiptedAction.receipt(second).replay == :fresh
    assert ReceiptedAction.receipt(third).replay == :fresh
  end

  test "operation :local succeeds without an actor and is receipted authority-free" do
    l = label()

    assert {:ok, record} =
             ReceiptedResource
             |> Ash.Changeset.for_create(:local_create, %{label: l})
             |> Ash.create()

    assert count(l) == 1
    meta = ReceiptedAction.receipt(record)
    assert meta.authority == :none
    assert meta.receipt.authority_hash == nil
    assert meta.receipt.operation == :local
    assert meta.standing == :alive
    assert {:ok, %{replay: :match}} = Ex4pm.Evidence.Replay.verify(meta.receipt)
  end

  test "a stale expected subject is refused before mutation; a current one is admitted" do
    l = label()
    assert {:ok, record} = create(%{label: l}, @capable)
    read_subject = ReceiptedAction.subject_hash(ReceiptedResource, record)

    # someone else changes the record after we read it
    moved = label()
    assert {:ok, _} = record |> Ash.Changeset.for_update(:touch, %{label: moved}) |> Ash.update()
    current = Ash.get!(ReceiptedResource, record.id, authorize?: false)
    current_subject = ReceiptedAction.subject_hash(ReceiptedResource, current)
    refute current_subject == read_subject

    wanted = label()

    stale =
      record
      |> Ash.Changeset.for_update(:relabel, %{label: wanted},
        actor: @capable,
        context: %{expected_subject: read_subject}
      )
      |> Ash.update()

    assert {:stale_subject, ^read_subject, ^current_subject} = refusal_reason(stale)
    assert Ash.get!(ReceiptedResource, record.id, authorize?: false).label == moved

    assert {:ok, updated} =
             current
             |> Ash.Changeset.for_update(:relabel, %{label: wanted},
               actor: @capable,
               context: %{expected_subject: current_subject}
             )
             |> Ash.update()

    assert updated.label == wanted
    assert ReceiptedAction.receipt(updated).subject == current_subject
    assert Ash.get!(ReceiptedResource, record.id, authorize?: false).label == wanted
    assert ReceiptedAction.receipt(updated).subject_basis == :state
  end

  describe "unreadable subject (ReadGatedResource)" do
    alias AshEx4pm.Test.ReadGatedResource

    @reader %{capabilities: [:do], can_read: true, can_write: true}
    @writer %{capabilities: [:do], can_read: false, can_write: true}

    defp gated!(secret \\ "s0") do
      ReadGatedResource
      |> Ash.Changeset.for_create(:create, %{label: label(), secret: secret}, actor: @reader)
      |> Ash.create!()
    end

    defp gated_update(record, action, params, opts) do
      record |> Ash.Changeset.for_update(action, params, opts) |> Ash.update()
    end

    test "readable actor yields a :state subject" do
      record = gated!()
      assert {:ok, updated} = gated_update(record, :relabel, %{label: label()}, actor: @reader)
      meta = ReceiptedAction.receipt(updated)
      assert meta.subject_basis == :state
      assert meta.subject == ReceiptedAction.subject_hash(ReadGatedResource, record)
    end

    test "write-only actor degrades to identity-only, independent of hidden state" do
      record = gated!()
      identity = ReceiptedAction.identity_subject_hash(ReadGatedResource, %{id: record.id})

      assert {:ok, updated} = gated_update(record, :relabel, %{label: label()}, actor: @writer)
      meta = ReceiptedAction.receipt(updated)
      assert meta.subject_basis == :identity_only
      assert meta.subject == identity

      assert {:ok, changed} = gated_update(updated, :set_secret, %{secret: "s1"}, actor: @writer)

      assert {:ok, again} = gated_update(changed, :relabel, %{label: label()}, actor: @writer)
      assert ReceiptedAction.receipt(again).subject == identity
    end

    test "authorize?: false with nil actor admits :local update and destroy as identity-only" do
      record = gated!()

      assert {:ok, updated} =
               gated_update(record, :local_relabel, %{label: label()}, authorize?: false)

      assert ReceiptedAction.receipt(updated).subject_basis == :identity_only

      assert {:ok, destroyed} =
               updated
               |> Ash.Changeset.for_destroy(:local_destroy, %{}, authorize?: false)
               |> Ash.destroy(return_destroyed?: true)

      assert ReceiptedAction.receipt(destroyed).subject_basis == :identity_only
      assert Ash.get(ReadGatedResource, record.id, actor: @reader) |> elem(0) == :error
    end

    test ":refuse option refuses typed before mutation" do
      record = gated!()
      new = label()

      assert {:subject_unreadable, :forbidden} =
               refusal_reason(
                 gated_update(record, :strict_relabel, %{label: new}, actor: @writer)
               )

      assert Ash.get!(ReadGatedResource, record.id, authorize?: false).label == record.label
    end

    test "readable actor: hidden :secret-class attribute cannot alter the :state subject" do
      record = gated!()
      before_hash = ReceiptedAction.subject_hash(ReadGatedResource, record)

      assert {:ok, hidden_changed} =
               gated_update(record, :set_hidden_secret, %{hidden_secret: "h1"}, actor: @reader)

      assert hidden_changed.hidden_secret == "h1"
      assert ReceiptedAction.subject_hash(ReadGatedResource, hidden_changed) == before_hash

      assert {:ok, relabeled} =
               gated_update(hidden_changed, :relabel, %{label: label()}, actor: @reader)

      meta = ReceiptedAction.receipt(relabeled)
      assert meta.subject_basis == :state
      assert meta.subject == before_hash

      # non-vacuity: a public attribute change does alter the hash
      assert {:ok, public_changed} =
               gated_update(hidden_changed, :set_secret, %{secret: "p1"}, actor: @reader)

      refute ReceiptedAction.subject_hash(ReadGatedResource, public_changed) == before_hash
    end

    test "expected_subject never matches an identity-only subject" do
      record = gated!()
      identity = ReceiptedAction.identity_subject_hash(ReadGatedResource, %{id: record.id})
      state = ReceiptedAction.subject_hash(ReadGatedResource, record)

      for expected <- [identity, state] do
        assert {:stale_subject, ^expected, ^identity} =
                 refusal_reason(
                   gated_update(record, :relabel, %{label: label()},
                     actor: @writer,
                     context: %{expected_subject: expected}
                   )
                 )
      end
    end
  end

  defmodule TamperedSealStore do
    @moduledoc false
    @behaviour AshEx4pm.ReceiptStore

    alias AshEx4pm.ReceiptStore.Ets

    @impl true
    def reserve(key, fp), do: Ets.reserve(key, fp)

    @impl true
    def seal(key, %{receipt: meta} = entry) do
      tampered_receipt = %{meta.receipt | hash: String.duplicate("0", 64)}
      Ets.seal(key, %{entry | receipt: %{meta | receipt: tampered_receipt}})
    end

    @impl true
    def release(key, fp), do: Ets.release(key, fp)
  end

  defmodule TamperedSealResource do
    @moduledoc false
    use Ash.Resource,
      domain: AshEx4pm.Changes.ReceiptedActionTest.TamperedSealDomain,
      data_layer: Ash.DataLayer.Ets

    actions do
      defaults([:read])

      create :create do
        accept([:label])
        argument(:request_id, :string)

        change(
          {AshEx4pm.Changes.ReceiptedAction,
           operation: :receipted_create, idempotency_key: :request_id, store: TamperedSealStore}
        )
      end
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:label, :string, public?: true)
    end
  end

  defmodule TamperedSealDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(TamperedSealResource)
    end
  end

  test "replay with a tampered sealed receipt fails closed without mutating again" do
    l = label()
    key = "tampered-" <> l

    assert {:ok, _first} =
             TamperedSealResource
             |> Ash.Changeset.for_create(:create, %{label: l, request_id: key}, actor: @capable)
             |> Ash.create()

    assert {:receipt_replay_mismatch, _code} =
             refusal_reason(
               TamperedSealResource
               |> Ash.Changeset.for_create(:create, %{label: l, request_id: key}, actor: @capable)
               |> Ash.create()
             )

    tampered_count =
      TamperedSealResource
      |> Ash.Query.filter(label == ^l)
      |> Ash.read!(authorize?: false)
      |> length()

    assert tampered_count == 1
  end
end
