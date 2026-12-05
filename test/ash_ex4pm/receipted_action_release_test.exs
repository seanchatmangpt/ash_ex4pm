defmodule AshEx4pm.Test.SealFailStore do
  @moduledoc """
  Real `AshEx4pm.ReceiptStore` implementation over the real ETS store whose
  `seal/2` always fails, and whose first `release/2` is immediately followed by a
  same-fingerprint retry's `reserve/2` (the retry lands between two releases).
  """
  @behaviour AshEx4pm.ReceiptStore

  alias AshEx4pm.ReceiptStore.Ets

  @impl true
  def reserve(key, fp), do: Ets.reserve(key, fp)

  @impl true
  def seal(_key, _entry), do: {:error, :seal_boom}

  @impl true
  def release(key, fp) do
    result = Ets.release(key, fp)

    unless Process.get(:retry_landed) do
      Process.put(:retry_landed, true)
      :reserved = Ets.reserve(key, fp)
    end

    result
  end
end

defmodule AshEx4pm.Test.SealFailResource do
  @moduledoc false
  use Ash.Resource,
    domain: AshEx4pm.Test.SealFailDomain,
    data_layer: Ash.DataLayer.Ets

  actions do
    defaults([:read])

    create :create do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :receipted_create,
         idempotency_key: :request_id,
         store: AshEx4pm.Test.SealFailStore}
      )
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end
end

defmodule AshEx4pm.Test.SealFailDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshEx4pm.Test.SealFailResource)
  end
end

defmodule AshEx4pm.Test.SealRaiseStore do
  @moduledoc """
  Real ETS-backed `AshEx4pm.ReceiptStore` whose `seal/2` raises, to exercise
  the exception path of the claimed section.
  """
  @behaviour AshEx4pm.ReceiptStore

  alias AshEx4pm.ReceiptStore.Ets

  @impl true
  def reserve(key, fp), do: Ets.reserve(key, fp)

  @impl true
  def seal(_key, _entry), do: raise("seal exploded")

  @impl true
  def release(key, fp) do
    AshEx4pm.Test.ReleaseCounter.record(key)
    Ets.release(key, fp)
  end
end

defmodule AshEx4pm.Test.ReleaseCounter do
  @moduledoc """
  Real Agent recording every `release/2` call by store key. Started per test
  under `start_supervised!`; `record/1` is a no-op when it is not running.
  """
  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)

  def record(key) do
    if Process.whereis(__MODULE__), do: Agent.update(__MODULE__, &[key | &1])
    :ok
  end

  def count(key), do: Agent.get(__MODULE__, fn keys -> Enum.count(keys, &(&1 == key)) end)
end

defmodule AshEx4pm.Test.CountingStore do
  @moduledoc "Real ETS-backed receipt store that records `release/2` calls."
  @behaviour AshEx4pm.ReceiptStore

  alias AshEx4pm.ReceiptStore.Ets

  @impl true
  def reserve(key, fp), do: Ets.reserve(key, fp)

  @impl true
  def seal(key, entry), do: Ets.seal(key, entry)

  @impl true
  def release(key, fp) do
    AshEx4pm.Test.ReleaseCounter.record(key)
    Ets.release(key, fp)
  end
end

defmodule AshEx4pm.Test.PutFailEvidence do
  @moduledoc """
  Real `Ex4pm.Evidence.Store`-protocol server (answers `{:put, receipt}`) whose
  `put` fails for receipts of the configured phase and accepts the others.
  """
  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :fail_phase), name: opts[:name])

  @impl true
  def init(fail_phase), do: {:ok, fail_phase}

  @impl true
  def handle_call({:put, %{phase: phase}}, _from, phase),
    do: {:reply, {:error, :disk_full}, phase}

  def handle_call({:put, receipt}, _from, phase), do: {:reply, {:ok, receipt}, phase}
end

defmodule AshEx4pm.Test.PendingFailResource do
  @moduledoc false
  use Ash.Resource,
    domain: AshEx4pm.Test.PersistFailDomain,
    data_layer: Ash.DataLayer.Ets

  actions do
    defaults([:read])

    create :create do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :receipted_create,
         idempotency_key: :request_id,
         store: AshEx4pm.Test.CountingStore,
         evidence_store: AshEx4pm.Test.PendingFailEvidence}
      )
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end
end

defmodule AshEx4pm.Test.OutcomeFailResource do
  @moduledoc false
  use Ash.Resource,
    domain: AshEx4pm.Test.PersistFailDomain,
    data_layer: Ash.DataLayer.Ets

  actions do
    defaults([:read])

    create :create do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :receipted_create,
         idempotency_key: :request_id,
         store: AshEx4pm.Test.CountingStore,
         evidence_store: AshEx4pm.Test.OutcomeFailEvidence}
      )
    end

    create :create_local do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :local,
         idempotency_key: :request_id,
         store: AshEx4pm.Test.CountingStore,
         evidence_store: AshEx4pm.Test.OutcomeFailEvidence}
      )
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end
end

defmodule AshEx4pm.Test.PersistFailDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshEx4pm.Test.PendingFailResource)
    resource(AshEx4pm.Test.OutcomeFailResource)
  end
end

defmodule AshEx4pm.Test.SealRaiseResource do
  @moduledoc false
  use Ash.Resource,
    domain: AshEx4pm.Test.SealRaiseDomain,
    data_layer: Ash.DataLayer.Ets

  actions do
    defaults([:read])

    create :create do
      accept([:label])
      argument(:request_id, :string)

      change(
        {AshEx4pm.Changes.ReceiptedAction,
         operation: :receipted_create,
         idempotency_key: :request_id,
         store: AshEx4pm.Test.SealRaiseStore}
      )
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end
end

defmodule AshEx4pm.Test.SealRaiseDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshEx4pm.Test.SealRaiseResource)
  end
end

defmodule AshEx4pm.Changes.ReceiptedActionReleaseTest do
  use ExUnit.Case, async: false

  alias AshEx4pm.ReceiptStore.Ets

  alias AshEx4pm.Test.{
    OutcomeFailResource,
    PendingFailResource,
    ReleaseCounter,
    SealFailResource,
    SealRaiseResource
  }

  setup do
    Process.delete(:retry_landed)
    on_exit(fn -> Process.delete(:retry_landed) end)
    start_supervised!(ReleaseCounter)

    start_supervised!(
      Supervisor.child_spec(
        {AshEx4pm.Test.PutFailEvidence,
         name: AshEx4pm.Test.PendingFailEvidence, fail_phase: :pending},
        id: :pending_fail_evidence
      )
    )

    start_supervised!(
      Supervisor.child_spec(
        {AshEx4pm.Test.PutFailEvidence,
         name: AshEx4pm.Test.OutcomeFailEvidence, fail_phase: :outcome},
        id: :outcome_fail_evidence
      )
    )

    :ok
  end

  defp unique_key, do: "req-" <> Integer.to_string(System.unique_integer([:positive]))

  defp create(resource, action, key) do
    resource
    |> Ash.Changeset.for_create(action, %{label: key, request_id: key},
      actor: %{capabilities: [:do]}
    )
    |> Ash.create()
  end

  defp reasons({:error, error}) do
    error
    |> Ash.Error.to_error_class()
    |> Map.fetch!(:errors)
    |> Enum.map(fn e -> Map.get(e, :reason) end)
  end

  defp persisted?(resource, label),
    do: resource |> Ash.read!() |> Enum.any?(&(&1.label == label))

  defp drop_claim(store_key) do
    for {^store_key, {:in_flight, fp}, _, _} <- :ets.lookup(Ets, store_key),
        do: Ets.release(store_key, fp)
  end

  defp store_key_for(resource, action, key, authority \\ %{capabilities: [:do]}) do
    AshEx4pm.Changes.ReceiptedAction.idempotency_store_key(
      resource,
      action,
      key,
      %{actor: %{capabilities: [:do]}, tenant: nil, authority: authority}
    )
  end

  test "pending-receipt persistence failure: nothing ran, claim released" do
    key = unique_key()
    store_key = store_key_for(PendingFailResource, :create, key)
    on_exit(fn -> drop_claim(store_key) end)

    result = create(PendingFailResource, :create, key)

    assert {:receipt_persistence_failed, :pending_receipt_persistence_failed} in reasons(result)
    refute persisted?(PendingFailResource, key)
    assert :ets.lookup(Ets, store_key) == []
    assert ReleaseCounter.count(store_key) == 1
  end

  test "outcome-receipt persistence failure: mutation committed, claim retained, retry refused" do
    key = unique_key()
    store_key = store_key_for(OutcomeFailResource, :create, key)
    on_exit(fn -> drop_claim(store_key) end)

    result = create(OutcomeFailResource, :create, key)

    assert {:receipt_persistence_failed, :outcome_receipt_persistence_failed} in reasons(result)
    assert persisted?(OutcomeFailResource, key)
    assert [{^store_key, {:in_flight, _fp}, _, _}] = :ets.lookup(Ets, store_key)
    assert ReleaseCounter.count(store_key) == 0

    # A retry with the same key must not re-run the mutation.
    retry = create(OutcomeFailResource, :create, key)
    assert {:idempotency_in_flight, key} in reasons(retry)
    assert Enum.count(Ash.read!(OutcomeFailResource), &(&1.label == key)) == 1
  end

  test "local operation: outcome-persist failure is a typed refusal, claim retained" do
    key = unique_key()
    store_key = store_key_for(OutcomeFailResource, :create_local, key, nil)
    on_exit(fn -> drop_claim(store_key) end)

    result = create(OutcomeFailResource, :create_local, key)

    assert {:receipt_persistence_failed, :outcome_receipt_persistence_failed} in reasons(result)
    assert persisted?(OutcomeFailResource, key)
    assert [{^store_key, {:in_flight, _fp}, _, _}] = :ets.lookup(Ets, store_key)
    assert ReleaseCounter.count(store_key) == 0
  end

  test "a raise inside the claimed section releases the claim exactly once" do
    key = "req-" <> Integer.to_string(System.unique_integer([:positive]))
    store_key = store_key_for(SealRaiseResource, :create, key)
    on_exit(fn -> drop_claim(store_key) end)

    result =
      try do
        SealRaiseResource
        |> Ash.Changeset.for_create(:create, %{label: "x", request_id: key},
          actor: %{capabilities: [:do]}
        )
        |> Ash.create()
      rescue
        e -> {:raised, e}
      end

    # Ash may surface the raise as an error return or re-raise it; either way
    # the in-flight row must be gone afterwards.
    assert match?({:error, _}, result) or match?({:raised, _}, result)
    assert :ets.lookup(Ets, store_key) == []
    assert ReleaseCounter.count(store_key) == 1

    on_exit(fn -> Ets.release(store_key, "fp-after") end)
    assert :reserved = Ets.reserve(store_key, "fp-after")
  end

  test "seal failure releases the claim once: a retry's live claim survives" do
    key = "req-" <> Integer.to_string(System.unique_integer([:positive]))
    store_key = store_key_for(SealFailResource, :create, key)

    # The table is :protected (owner-only writes): cleanup goes through release/2
    # with whatever fingerprint is still in flight for this key.
    on_exit(fn ->
      for {^store_key, {:in_flight, fp}, _, _} <- :ets.lookup(Ets, store_key),
          do: Ets.release(store_key, fp)
    end)

    result =
      SealFailResource
      |> Ash.Changeset.for_create(:create, %{label: "x", request_id: key},
        actor: %{capabilities: [:do]}
      )
      |> Ash.create()

    assert {:error, error} = result

    reasons =
      error
      |> Ash.Error.to_error_class()
      |> Map.fetch!(:errors)
      |> Enum.map(fn e -> Map.get(e, :reason) end)

    assert {:receipt_seal_failed, :seal_boom} in reasons

    # The retry's reservation (made between the first release and any second one)
    # must still be live: a second release would have deleted it.
    assert [{^store_key, {:in_flight, fp}, _, _}] = :ets.lookup(Ets, store_key)
    assert {:in_flight, ^fp} = Ets.reserve(store_key, fp)

    Ets.release(store_key, fp)
  end
end
