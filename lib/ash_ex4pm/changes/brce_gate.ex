defmodule AshEx4pm.Changes.BrceGate do
  @moduledoc """
  Real Ash.Resource.Change gating a state-changing action behind
  `Ex4pm.Evidence.BRCE.execute/4` -- resolves the PRD's previously
  UNVERIFIED FR8 (`~/ex4pm/docs/explanation/ash-ex4pm-prd-ard.md` §3.8):
  `Ex4pm.Evidence.BRCE.execute/4,5` and `.admit/2` are real, confirmed
  public functions (`~/ex4pm/lib/ex4pm/evidence.ex:222-344`) with no
  Ash-specific glue of their own -- this module is that glue.

  ## Usage

      create :create do
        change {AshEx4pm.Changes.BrceGate, operation: :create_order}
      end

  The `authority` map BRCE requires (`%{capabilities: [...]} |
  %{allow: [...]}`, `evidence.ex:240-254`) is built from the changeset's
  real Ash actor/context -- never invented ambient authority. By
  default, an actor's own `:capabilities` field (if present) is used
  directly; pass `authority_from: fun` (arity 1, changeset -> map) to
  override.

  A BRCE refusal (`{:error, %Ex4pm.Refusal{}}`) becomes a real Ash
  changeset error via `Ash.Changeset.add_error/2` -- the action is
  refused before the underlying Ash mutation ever runs, matching BRCE's
  own real short-circuit (`execute/4` never calls `fun` on refusal,
  `evidence.ex:229`).

  ## Ordering guarantee relative to other `before_action` hooks

  `Ash.Changeset.before_action/3` appends to `changeset.before_action` by
  default, and `run_before_actions/1` runs that list strictly in
  declaration order. If two changes on the same action both register a
  `before_action` hook, whichever change appears first in the resource's
  `changes:`/action DSL list runs first -- Ash gives no change
  first-class priority based on its purpose. To guarantee the admission
  gate always runs before any other `before_action` side effect
  (an audit-log write, an external call, another field-mutating hook)
  regardless of where `change {AshEx4pm.Changes.BrceGate, ...}` is
  declared relative to those other changes, this module registers its
  hook with `prepend?: true`, which inserts it at the head of
  `changeset.before_action` instead of appending. Declaration order
  among *other* `before_action` hooks (relative to each other) is
  unaffected -- only BRCE's own hook is pinned to run first.

  ## Subject hash

  `subject_hash/2` = `Ex4pm.Core.Hash.digest(%{base, operation, intent})`:

    * `base` -- `AshEx4pm.Changes.ReceiptedAction.subject_hash(resource, nil)`
      for create; `ReceiptedAction.identity_subject_hash(resource, pk)` for
      update/destroy (resource + primary key, no persisted state);
    * `operation` -- the BRCE operation name;
    * `intent` -- `visible_intent/1`: the changeset's attribute writes minus
      the protected set, minus primary keys on create, minus defaulted
      attributes the caller did not supply.

  The protected set (`protected_fields/1`) is computed statically from the
  resource, never from the actor, so the hash is actor-independent: a
  non-public attribute, a `sensitive?` attribute, or any attribute whose
  compiled field-policy expression is not statically `true` (so an explicit
  gating `field_policy` or a restrictive `field_policy :*` protects its
  fields, while an unconditional `field_policy :* do authorize_if always() end`
  catch-all leaves unconstrained fields visible) never influences the hash.
  Concurrent changesets of the same resource+operation with different
  visible intent, or against different records, still get distinguishable
  subjects in `Ex4pm.Evidence.Store`.

  The hash values differ from releases before this change
  (`ReceiptedAction` hashes are unchanged).

  ## Scope limitation -- and the receipted path that closes it

  `BRCE.execute/4`'s `fun` argument here is a pure admission placeholder
  (`fn -> :admitted end`), not the real database write -- Ash's own
  action pipeline performs the actual mutation separately, after this
  `before_action` hook returns. This gate's outcome receipt therefore
  reflects ADMISSION success/failure only; a DB error after admission is
  not captured in its receipt chain.

  When the receipt must bind the real consequence, use
  `AshEx4pm.Changes.ReceiptedAction` instead: it wraps the real mutation
  (before_action hooks, data-layer write, after_action hooks) inside
  `BRCE.execute/5`'s `fun` via an outermost `around_action`, so the
  outcome receipt's `artifact_hash` is the digest of the real resulting
  record, a failed write yields a `:blocked` outcome receipt, and it adds
  idempotent replay, stale-subject refusal and authority-free `:local`
  receipting. `BrceGate` stays as the lighter admission-only gate.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, context) do
    operation = Keyword.fetch!(opts, :operation)
    authority = authority_for(changeset, opts, context)

    Ash.Changeset.before_action(
      changeset,
      fn changeset ->
        subject_hash = subject_hash(changeset, operation)

        case Ex4pm.Evidence.BRCE.execute(subject_hash, operation, authority, fn -> :admitted end) do
          {:ok, %{receipt: receipt}} ->
            Ash.Changeset.put_context(changeset, :ash_ex4pm_brce_receipt, receipt)

          {:error, %Ex4pm.Refusal{} = refusal} ->
            Ash.Changeset.add_error(changeset, field: :base, message: refusal.message)

          {:error, %{error: _error, receipt: receipt}} ->
            Ash.Changeset.put_context(changeset, :ash_ex4pm_brce_receipt, receipt)
            |> Ash.Changeset.add_error(field: :base, message: "BRCE-gated operation failed")

          other ->
            Ash.Changeset.add_error(changeset,
              field: :base,
              message: "BRCE gate refused: #{inspect(other)}"
            )
        end
      end,
      prepend?: true
    )
  end

  # Subject = digest(%{base, operation, intent}); see the moduledoc "Subject
  # hash" section. The protected set is computed statically from the resource
  # (never from the actor), so the hash is actor-independent.
  @doc false
  def subject_hash(changeset, operation) do
    resource = changeset.resource

    base =
      case changeset.action_type do
        :create ->
          AshEx4pm.Changes.ReceiptedAction.subject_hash(resource, nil)

        _ ->
          primary_key = Ash.Resource.Info.primary_key(resource)
          pk_values = Map.new(primary_key, fn key -> {key, Map.get(changeset.data, key)} end)
          AshEx4pm.Changes.ReceiptedAction.identity_subject_hash(resource, pk_values)
      end

    Ex4pm.Core.Hash.digest(%{
      base: base,
      operation: operation,
      intent: visible_intent(changeset)
    })
  end

  @doc """
  Attributes the changeset is about to write that may enter the subject hash:
  `changeset.attributes` minus the protected set, minus primary-key attributes
  on create, minus attributes that carry a `default`/`update_default` and were
  not supplied by the caller (atom or string key in `changeset.params`, or an
  argument of that name) -- i.e. values the framework generated, not intent.
  """
  @spec visible_intent(Ash.Changeset.t()) :: map()
  def visible_intent(changeset) do
    resource = changeset.resource
    protected = protected_fields(resource)
    pk = Ash.Resource.Info.primary_key(resource)

    attrs_by_name =
      resource |> Ash.Resource.Info.attributes() |> Map.new(&{&1.name, &1})

    Map.filter(changeset.attributes, fn {name, _value} ->
      attr = Map.get(attrs_by_name, name)

      not MapSet.member?(protected, name) and
        not (changeset.action_type == :create and name in pk) and
        not (defaulted?(attr) and not supplied?(changeset, name))
    end)
  end

  @doc """
  Static protected attribute set: non-public, `sensitive?`, or gated by a
  field policy whose simplified policy expression is not unconditionally
  `true`. Fail closed: a protected attribute never influences the hash.
  """
  @spec protected_fields(module()) :: MapSet.t(atom())
  def protected_fields(resource) do
    attributes = Ash.Resource.Info.attributes(resource)
    expressions = Ash.Policy.Info.field_policy_expressions(resource)

    attributes
    |> Enum.filter(fn attr ->
      attr.public? != true or attr.sensitive? == true or
        field_policy_protected?(resource, attr.name, expressions)
    end)
    |> MapSet.new(& &1.name)
  end

  defp field_policy_protected?(resource, field, expressions) do
    case Ash.Policy.Info.field_policies_for_field(resource, field) do
      nil ->
        false

      [] ->
        false

      policies ->
        expr =
          Map.get_lazy(expressions, policies, fn ->
            Ash.Policy.Policy.expression(policies, %{resource: resource})
          end)

        expr != true
    end
  end

  defp defaulted?(nil), do: false
  defp defaulted?(attr), do: attr.default != nil or Map.get(attr, :update_default) != nil

  defp supplied?(changeset, name) do
    string = Atom.to_string(name)
    params = changeset.params || %{}

    Map.has_key?(params, name) or Map.has_key?(params, string) or
      Map.has_key?(changeset.arguments || %{}, name)
  end

  @doc false
  # Shared with `AshEx4pm.Changes.ReceiptedAction` so both seams derive
  # authority from the real actor identically.
  def authority_for(changeset, opts, context) do
    case Keyword.get(opts, :authority_from) do
      fun when is_function(fun, 1) ->
        fun.(changeset)

      nil ->
        actor = context.actor

        cond do
          is_map(actor) and Map.has_key?(actor, :capabilities) ->
            %{capabilities: normalize_capabilities(actor.capabilities)}

          is_map(actor) and Map.has_key?(actor, "capabilities") ->
            %{capabilities: normalize_capabilities(actor["capabilities"])}

          true ->
            %{}
        end
    end
  end

  # `Ex4pm.Evidence.BRCE.admit/2` evaluates `:do in capabilities` directly
  # (`ex4pm/lib/ex4pm/evidence.ex:245`), which raises for any non-list right-hand
  # side (Protocol.UndefinedError / BadMapError). A malformed or attacker-controlled
  # actor (e.g. a JSON-decoded actor whose `capabilities` came through as a bare
  # string) must never crash this `before_action` hook with an unhandled exception
  # -- it must always resolve to a controlled BRCE refusal instead. Normalize any
  # non-list value to `[]` here, before the authority map is ever built.
  defp normalize_capabilities(capabilities) when is_list(capabilities), do: capabilities
  defp normalize_capabilities(_capabilities), do: []
end
