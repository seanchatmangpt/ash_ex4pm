defmodule AshEx4pm.R2rmlCutover.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(AshEx4pm.R2rmlCutover.Vault)
  end
end

defmodule AshEx4pm.R2rmlCutover.Vault do
  @moduledoc """
  Real ETS-backed resource with a field policy hiding `:secret` from every
  actor whose role is not `:admin`. Used to prove the receipted subject hash
  never absorbs a field the acting principal may not see.
  """
  use Ash.Resource,
    domain: AshEx4pm.R2rmlCutover.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer]

  actions do
    defaults([:read])

    create :create do
      accept([:id, :label, :secret])
    end

    update :set_secret do
      accept([:secret])
    end

    update :relabel do
      accept([:label])
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :cutover_relabel})
    end

    destroy :receipted_destroy do
      require_atomic?(false)
      change({AshEx4pm.Changes.ReceiptedAction, operation: :cutover_destroy})
    end
  end

  policies do
    policy always() do
      authorize_if(always())
    end
  end

  field_policies do
    field_policy :secret do
      authorize_if(actor_attribute_equals(:role, :admin))
    end

    field_policy :* do
      authorize_if(always())
    end
  end

  attributes do
    attribute :id, :uuid do
      primary_key?(true)
      allow_nil?(false)
      writable?(true)
      public?(true)
      default(&Ash.UUID.generate/0)
    end

    attribute(:label, :string, public?: true)
    attribute(:secret, :string, public?: true)
  end
end

defmodule AshEx4pm.R2rmlCutoverCourtTest do
  @moduledoc """
  R2RML cutover court. EXPECTED RED against the pre-cutover tree.

    1. policy-bypass closure: ReceiptedAction must not re-read the persisted
       subject with `authorize?: false`, so a field hidden from the actor never
       enters the subject hash.
    2. OCEL parity: `AshEx4pm.Evidence.ProcessEvidence.export/2` and
       `Ex4pm.OCEL.Writer.encode/1` (the engine-owned writer) agree on the same
       log.
    3. mix.exs dependency floor: ash >= 3.38.0, db_connection >= 2.10.3, no
       direct :rdf/:sparql dependency.

  Real Ash resource on the real ETS data layer, real BRCE and evidence store.
  """
  use ExUnit.Case, async: false

  alias AshEx4pm.Changes.ReceiptedAction
  alias AshEx4pm.Evidence.ProcessEvidence
  alias AshEx4pm.R2rmlCutover.Vault

  @moduletag :r2rml_cutover

  @root Path.expand("..", __DIR__)
  @user %{capabilities: [:do], role: :user}

  # -- 1. policy-bypass closure ----------------------------------------------

  defp make_vault(id, secret) do
    Vault
    |> Ash.Changeset.for_create(:create, %{id: id, label: "fixed", secret: secret},
      authorize?: false
    )
    |> Ash.create!()
  end

  defp set_secret(record, secret) do
    record
    |> Ash.Changeset.for_update(:set_secret, %{secret: secret}, authorize?: false)
    |> Ash.update!()
  end

  defp relabel_subject(record) do
    {:ok, updated} =
      record
      |> Ash.Changeset.for_update(:relabel, %{label: "fixed"}, actor: @user)
      |> Ash.update()

    ReceiptedAction.receipt(updated).subject
  end

  defp destroy_subject(record) do
    {:ok, destroyed} =
      record
      |> Ash.Changeset.for_destroy(:receipted_destroy, %{}, actor: @user)
      |> Ash.destroy(return_destroyed?: true)

    ReceiptedAction.receipt(destroyed).subject
  end

  test "update: hidden field value does not change the recorded subject hash" do
    id = Ash.UUID.generate()
    record = make_vault(id, "alpha")
    subject_a = relabel_subject(record)

    record = set_secret(Ash.get!(Vault, id, authorize?: false), "bravo")
    subject_b = relabel_subject(record)

    assert subject_a == subject_b,
           "hidden :secret leaked into the subject hash (policy bypass via authorize?: false)"
  end

  test "update with caller authorize?: false still keeps the hidden field out of the hash" do
    id = Ash.UUID.generate()

    unauthorized_subject = fn record ->
      {:ok, updated} =
        record
        |> Ash.Changeset.for_update(:relabel, %{label: "fixed"}, actor: @user, authorize?: false)
        |> Ash.update()

      ReceiptedAction.receipt(updated).subject
    end

    subject_a = id |> make_vault("alpha") |> unauthorized_subject.()

    subject_b =
      set_secret(Ash.get!(Vault, id, authorize?: false), "bravo") |> unauthorized_subject.()

    assert subject_a == subject_b,
           "caller authorize?: false widened the subject re-read: hidden :secret leaked into the hash"
  end

  test "overwriting the legacy context key cannot widen the subject re-read" do
    id = Ash.UUID.generate()

    tampered_subject = fn record ->
      {:ok, updated} =
        record
        |> Ash.Changeset.for_update(:relabel, %{label: "fixed"}, actor: @user)
        |> Ash.Changeset.set_context(%{ash_ex4pm_read_opts: [authorize?: false]})
        |> Ash.update()

      ReceiptedAction.receipt(updated).subject
    end

    subject_a = id |> make_vault("alpha") |> tampered_subject.()

    subject_b =
      set_secret(Ash.get!(Vault, id, authorize?: false), "bravo") |> tampered_subject.()

    assert subject_a == subject_b,
           "a context overwrite widened the subject re-read: hidden :secret leaked into the hash"
  end

  test "read_opts never forwards the caller's authorize? flag" do
    source = File.read!(Path.join(@root, "lib/ash_ex4pm/changes/receipted_action.ex"))
    [_, tail] = String.split(source, "defp read_opts(context) do", parts: 2)
    [body | _] = String.split(tail, "\n  end", parts: 2)

    assert body =~ "authorize?: true"
    refute body =~ "context.authorize?"
  end

  test "destroy: hidden field value does not change the recorded subject hash" do
    id = Ash.UUID.generate()
    subject_a = id |> make_vault("alpha") |> destroy_subject()
    subject_b = id |> make_vault("bravo") |> destroy_subject()

    assert subject_a == subject_b,
           "hidden :secret leaked into the destroy subject hash (policy bypass)"
  end

  test "receipted_action.ex persisted/1 carries no authorize?: false" do
    source = File.read!(Path.join(@root, "lib/ash_ex4pm/changes/receipted_action.ex"))

    [_, tail] = String.split(source, "defp persisted(changeset, opts) do", parts: 2)
    [body | _] = String.split(tail, "\n  defp ", parts: 2)

    refute body =~ "authorize?: false",
           "persisted/1 re-reads with authorize?: false:\n" <> body
  end

  # -- 2. OCEL parity ----------------------------------------------------------

  test "ProcessEvidence.export/2 equals Ex4pm.OCEL.Writer encoding of the same log" do
    unless Code.ensure_loaded?(Ex4pm.OCEL.Writer) do
      flunk(
        "SUBJECT_MISSING: Ex4pm.OCEL.Writer is not loadable from the pinned :ex4pm dependency"
      )
    end

    ts1 = "2026-11-25T10:00:00Z"
    ts2 = "2026-11-25T10:00:05Z"
    objs = [{"WorkflowRun", "run:1", "run"}, {"Capability", "cap:x", "capability"}]

    evidence_events = [
      %ProcessEvidence.Event{
        id: "run:1/t/attempted",
        activity: "task_attempted",
        timestamp: DateTime.from_iso8601(ts1) |> elem(1),
        objects: objs,
        attributes: %{task: "t", status: "succeeded"},
        subject_id: "subj-1"
      },
      %ProcessEvidence.Event{
        id: "run:1/t/succeeded",
        activity: "task_succeeded",
        timestamp: DateTime.from_iso8601(ts2) |> elem(1),
        objects: objs,
        attributes: %{task: "t", status: "succeeded"},
        subject_id: "subj-1"
      }
    ]

    {:ok, exported} = ProcessEvidence.export(evidence_events, :ocel2_json)

    events =
      Enum.zip(evidence_events, [ts1, ts2])
      |> Enum.map(fn {e, ts} ->
        %Ex4pm.Event{
          id: e.id,
          activity: e.activity,
          timestamp: ts,
          object_ids: Enum.map(e.objects, fn {_t, id, _q} -> id end),
          relationships:
            Enum.map(e.objects, fn {_t, id, q} ->
              %Ex4pm.EventRelationship{object_id: id, qualifier: q}
            end),
          attributes: Map.put(e.attributes, :subject_id, e.subject_id)
        }
      end)

    objects =
      Map.new(objs, fn {type, id, _q} -> {id, %Ex4pm.ObjectRef{id: id, type: type}} end)

    log = %Ex4pm.EventLog{
      events: events,
      objects: objects,
      subject: Ex4pm.Subject.new(:event_log, %{events: events, objects: objects}),
      source_format: :ocel_v2
    }

    assert {:ok, written} = Ex4pm.OCEL.Writer.encode(log)
    assert Jason.decode!(exported) == Jason.decode!(written)
  end

  # -- 3. mix.exs dependency floor ----------------------------------------------

  defp mix_source, do: File.read!(Path.join(@root, "mix.exs"))

  defp dep_requirement(name) do
    case Regex.run(~r/\{:#{name},\s*"([^"]+)"/, mix_source()) do
      [_, req] -> Version.parse_requirement!(req)
      nil -> nil
    end
  end

  test "mix.exs requires ash >= 3.38.0" do
    req = dep_requirement("ash")
    assert req, "no {:ash, \"...\"} dependency in mix.exs"
    assert Version.match?("3.38.0", req)
    refute Version.match?("3.37.9", req), "ash requirement admits versions below 3.38.0"
  end

  test "mix.exs requires db_connection >= 2.10.3" do
    req = dep_requirement("db_connection")
    assert req, "no {:db_connection, \"...\"} dependency in mix.exs"
    assert Version.match?("2.10.3", req)
    refute Version.match?("2.10.2", req), "db_connection requirement admits versions below 2.10.3"
  end

  test "mix.exs declares no direct :rdf or :sparql dependency" do
    refute mix_source() =~ ~r/\{:(rdf|sparql)\b/
  end
end
