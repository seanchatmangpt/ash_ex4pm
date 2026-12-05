defmodule AshEx4pm.Changes.ReceiptedAction do
  @moduledoc """
  Receipted DO seam: an `Ash.Resource.Change` that runs the real Ash
  mutation *inside* `Ex4pm.Evidence.BRCE.execute/5` and binds the real
  consequence to the outcome receipt.

  Unlike `AshEx4pm.Changes.BrceGate` (admission-only, `fn -> :admitted end`),
  this change registers an outermost `around_action` (`prepend?: true`).
  Ash runs `around_action` hooks around the whole in-transaction pipeline
  -- `before_action` hooks, the data-layer write and `after_action` hooks
  (`Ash.Changeset.run_around_actions/2`) -- so every refusal below happens
  before any other hook's side effect and before the write, and the BRCE
  outcome receipt covers the real write:

    1. subject = `subject_hash(resource, persisted_record | nil)` (the
       record's current persisted state, re-read from the data layer for
       update/destroy). A caller-supplied expected subject
       (`context: %{expected_subject: hash}` or the `:expected_subject`
       option) that differs is refused `{:stale_subject, expected, actual}`.
    2. idempotency (`idempotency_key: attribute_or_argument | fun/1`):
       fingerprint = sha256 of `%{resource, action, operation, subject
       identity (resource + primary key), input (params + arguments)}`.
       Same key + same fingerprint of a sealed entry returns the sealed
       result with metadata `replay: :known_replay` WITHOUT re-running the
       mutation; same key + different fingerprint is refused
       `{:idempotency_conflict, key}` before mutation.
    3. authority: `BRCE.execute/5` admits against the actor-derived
       authority (`BrceGate.authority_for/3`); refusal is
       `{:authority_refused, code}`. `operation: :local` is
       non-consequential: admission is skipped and the pending/outcome
       receipts are written with `authority: :none` (nil authority hash).
    4. the real mutation runs as BRCE's `fun`; `fun` returns the
       consequence term `%{resource, action, primary_key, changed}` so the
       outcome receipt's `artifact_hash` IS the consequence digest. A
       failed write becomes a `:blocked` outcome receipt and the original
       Ash error is returned.

  The result carries `Ash.Resource.put_metadata(record, :ash_ex4pm_receipt,
  map)` with keys `subject`, `subject_basis` (`:create | :state |
  :identity_only`), `operation`, `authority` (authority hash or
  `:none`), `consequence` (sha256 digest), `consequence_term`, `replay`
  (`:fresh | :known_replay`), `standing`, `receipt` (the
  `%Ex4pm.Evidence.Receipt{phase: :outcome}`), `receipt_hash`,
  `pending_hash`, `idempotency_key`, `fingerprint`, and on replay
  `replay_verification: :match` (`Ex4pm.Evidence.Replay.verify/1` failure
  is refused `{:receipt_replay_mismatch, code}`).

  Refusals are `AshEx4pm.Errors.Refused` (class `:forbidden`) with a typed
  `reason`.

  ## Options

    * `:operation` (required) -- BRCE operation name; `:local` = authority-free
    * `:idempotency_key` -- attribute/argument name, or `fun(changeset) -> key | nil`
    * `:expected_subject` -- static expected subject (context wins)
    * `:subject_unreadable` -- when the subject re-read is forbidden or
      not found: `:identity_only` (default; subject = `identity_subject_hash/2`,
      basis `:identity_only`, never matches an `expected_subject`) or
      `:refuse` (refused `{:subject_unreadable, :forbidden | :not_found}`).
      Other read errors always refuse `{:subject_unreadable, error_module}`.
    * `:authority_from` -- as in `BrceGate`
    * `:store` -- `AshEx4pm.ReceiptStore` module (default `AshEx4pm.ReceiptStore.Ets`)
    * `:evidence_store` -- `Ex4pm.Evidence.Store` server (default its registered name)

  Update/destroy actions using this change need `require_atomic? false`.

  ## Remaining boundary

  The receipt is sealed inside the transaction (around_action); a commit
  failure after the around_action returns is not captured. The ETS data
  layer has no transactions, so this is UNVERIFIED for transactional data
  layers.
  """
  use Ash.Resource.Change

  require Logger

  alias AshEx4pm.Errors.Refused
  alias Ex4pm.Core.Hash
  alias Ex4pm.Evidence.{BRCE, Receipt, Replay, Store}

  @metadata_key :ash_ex4pm_receipt

  @impl true
  def change(changeset, opts, context) do
    operation = Keyword.fetch!(opts, :operation)

    authority =
      if operation == :local,
        do: nil,
        else: AshEx4pm.Changes.BrceGate.authority_for(changeset, opts, context)

    # Closed over (not stored in changeset.context): a caller cannot overwrite
    # the subject re-read options between for_action and the action.
    run_opts = Keyword.put(opts, :read_opts, read_opts(context))

    Ash.Changeset.around_action(
      changeset,
      fn changeset, callback -> run(changeset, callback, operation, authority, run_opts) end,
      prepend?: true
    )
  end

  @doc "Subject hash of `record`'s persisted state (`nil` = not yet persisted)."
  def subject_hash(resource, record) do
    primary_key = Ash.Resource.Info.primary_key(resource)

    state =
      case record do
        nil -> nil
        record -> record |> Map.take(attribute_names(resource)) |> visible_only()
      end

    Hash.digest(%{
      resource: resource,
      primary_key: record && Map.new(primary_key, &{&1, Map.get(record, &1)}),
      state: state
    })
  end

  @doc """
  Identity-only subject hash: resource + primary key, no state. Used when the
  persisted state is unreadable to the actor. Never equals a `subject_hash/2`
  of a readable record.
  """
  def identity_subject_hash(resource, primary_key) do
    Hash.digest(%{resource: resource, primary_key: primary_key, state: :identity_only})
  end

  @doc "The receipt metadata attached to a result, or nil."
  def receipt(record), do: Map.get(record.__metadata__ || %{}, @metadata_key)

  @doc false
  def idempotency_store_key(resource, action_name, key, scope) do
    {resource, action_name, Hash.digest(scope), key}
  end

  defp run(changeset, callback, operation, authority, opts) do
    store = Keyword.get(opts, :store, AshEx4pm.ReceiptStore.Ets)

    with {:ok, subject, basis} <- persisted(changeset, opts),
         :ok <- check_subject(changeset, opts, subject, basis),
         :ok <- check_authority(operation, authority),
         {:ok, idem} <- idempotency(changeset, opts, operation, authority, store) do
      case idem do
        {:replay, entry} ->
          with {:ok, result} <- replayed(entry) do
            {:ok, result, changeset, %{notifications: []}}
          end

        claim ->
          # Exactly-once release: the try wraps only execute/7, so a raise
          # releases in the handler and re-raises (the case below is never
          # reached); a normal :error return releases in the case below.
          outcome =
            try do
              execute(changeset, callback, operation, authority, {subject, basis}, claim, opts)
            rescue
              exception ->
                release(claim, store)
                reraise exception, __STACKTRACE__
            catch
              kind, reason ->
                release(claim, store)
                :erlang.raise(kind, reason, __STACKTRACE__)
            end

          case outcome do
            {:ok, _result, _changeset, _instructions} = ok ->
              ok

            {:error, _} = error ->
              release(claim, store)
              error

            # Mutation committed but its outcome receipt did not persist: the
            # claim stays so a retry is refused in-flight, never double-written.
            {:retain, error} ->
              {:error, error}
          end
      end
    end
  end

  # -- subject ---------------------------------------------------------------

  # Re-read under the caller's actor/tenant (never bypassing policies; options closed over in change/3).
  # Forbidden / not-found degrade to an identity-only subject unless the
  # :subject_unreadable option is :refuse. Returns {:ok, subject, basis}.
  defp persisted(%{action_type: :create} = changeset, _opts),
    do: {:ok, subject_hash(changeset.resource, nil), :create}

  defp persisted(changeset, opts) do
    read_opts = Keyword.fetch!(opts, :read_opts)
    pk = identity_pk(changeset)
    mode = Keyword.get(opts, :subject_unreadable, :identity_only)

    case Ash.get(changeset.resource, pk, [domain: changeset.domain] ++ read_opts) do
      {:ok, %{} = record} ->
        {:ok, subject_hash(changeset.resource, record), :state}

      {:ok, nil} ->
        unreadable(changeset, mode, :not_found)

      {:error, error} ->
        case classify(error) do
          nil -> refuse({:subject_unreadable, error.__struct__})
          kind -> unreadable(changeset, mode, kind)
        end
    end
  end

  defp unreadable(_changeset, :refuse, kind), do: refuse({:subject_unreadable, kind})

  defp unreadable(changeset, _mode, _kind),
    do: {:ok, identity_subject_hash(changeset.resource, identity_pk(changeset)), :identity_only}

  defp identity_pk(changeset) do
    primary_key = Ash.Resource.Info.primary_key(changeset.resource)
    Map.new(primary_key, &{&1, Map.get(changeset.data, &1)})
  end

  defp classify(%Ash.Error.Forbidden{}), do: :forbidden
  defp classify(%Ash.Error.Query.NotFound{}), do: :not_found
  defp classify(%Ash.Error.Forbidden.Policy{}), do: :forbidden

  defp classify(%{errors: errors}) when is_list(errors) do
    errors |> Enum.map(&classify/1) |> Enum.find(& &1)
  end

  defp classify(_), do: nil

  # The subject re-read ALWAYS authorizes: a caller-supplied bypass flag
  # on the action must never widen what enters the subject hash, so hidden
  # (field-policy forbidden) attributes stay out of it. An unreadable subject
  # degrades to identity-only (or refuses) in persisted/2.
  defp read_opts(context) do
    [actor: context.actor, tenant: context.tenant, authorize?: true]
  end

  defp check_subject(changeset, opts, actual, basis) do
    case changeset.context[:expected_subject] || Keyword.get(opts, :expected_subject) do
      nil -> :ok
      expected when basis == :identity_only -> refuse({:stale_subject, expected, actual})
      ^actual -> :ok
      expected -> refuse({:stale_subject, expected, actual})
    end
  end

  defp check_authority(:local, _authority), do: :ok

  defp check_authority(operation, authority) do
    case BRCE.admit(authority, operation) do
      :ok ->
        :ok

      {:error, %Ex4pm.Refusal{} = refusal} ->
        {:error, Refused.exception(reason: {:authority_refused, refusal.code}, refusal: refusal)}
    end
  end

  # -- idempotency -----------------------------------------------------------

  defp idempotency(changeset, opts, operation, authority, store) do
    case idempotency_key(changeset, Keyword.get(opts, :idempotency_key)) do
      nil ->
        {:ok, :no_key}

      key ->
        read_opts = Keyword.fetch!(opts, :read_opts)
        scope = %{actor: read_opts[:actor], tenant: read_opts[:tenant], authority: authority}
        fingerprint = fingerprint(changeset, operation, scope)
        store_key = idempotency_store_key(changeset.resource, changeset.action.name, key, scope)

        case store.reserve(store_key, fingerprint) do
          :reserved ->
            {:ok, {:claimed, key, store_key, fingerprint}}

          {:sealed, %{fingerprint: ^fingerprint} = entry} ->
            {:ok, {:replay, entry}}

          {:sealed, _other} ->
            refuse({:idempotency_conflict, key})

          {:in_flight, ^fingerprint} ->
            refuse({:idempotency_in_flight, key})

          {:in_flight, _other} ->
            refuse({:idempotency_conflict, key})

          {:error, :receipt_store_unavailable} ->
            refuse({:receipt_store_unavailable, store})

          {:error, reason} ->
            refuse({:receipt_store_error, store, reason})
        end
    end
  end

  defp idempotency_key(_changeset, nil), do: nil
  defp idempotency_key(changeset, fun) when is_function(fun, 1), do: fun.(changeset)

  defp idempotency_key(changeset, name) when is_atom(name),
    do: Ash.Changeset.get_argument_or_attribute(changeset, name)

  defp fingerprint(changeset, operation, scope) do
    primary_key = Ash.Resource.Info.primary_key(changeset.resource)

    identity =
      case changeset.action_type do
        :create -> nil
        _ -> Map.new(primary_key, &{&1, Map.get(changeset.data, &1)})
      end

    Hash.digest(%{
      resource: changeset.resource,
      action: changeset.action.name,
      operation: operation,
      actor: scope.actor,
      tenant: scope.tenant,
      authority: scope.authority,
      subject: %{resource: changeset.resource, primary_key: identity},
      input: %{
        params: stringify(changeset.params || %{}),
        arguments: stringify(changeset.arguments || %{})
      }
    })
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp release({:claimed, _key, store_key, fp}, store), do: store.release(store_key, fp)
  defp release(_claim, _store), do: :ok

  defp replayed(%{result: result, receipt: meta}) do
    case Replay.verify(meta.receipt) do
      {:ok, %{replay: :match}} ->
        replayed_result =
          Ash.Resource.put_metadata(
            result,
            @metadata_key,
            Map.merge(meta, %{replay: :known_replay, replay_verification: :match})
          )

        {:ok, replayed_result}

      {:error, %Ex4pm.Refusal{} = refusal} ->
        {:error,
         Refused.exception(reason: {:receipt_replay_mismatch, refusal.code}, refusal: refusal)}

      other ->
        refuse({:receipt_replay_mismatch, other})
    end
  end

  # -- DO --------------------------------------------------------------------

  defp execute(changeset, callback, operation, authority, {subject, basis}, claim, opts) do
    slot = {__MODULE__, make_ref()}
    evidence_store = Keyword.get(opts, :evidence_store, Store)

    fun = fn ->
      case callback.(changeset) do
        {:ok, result, new_changeset, instructions} ->
          Process.put(slot, {result, new_changeset, instructions})
          consequence_term(new_changeset, result)

        {:error, error} ->
          throw({__MODULE__, :mutation_failed, error})
      end
    end

    metadata = %{resource: inspect(changeset.resource), action: changeset.action.name}

    # The slot is deleted in `after`, so a raise/throw out of the BRCE or local
    # path never leaks the stashed result into the process dictionary.
    {outcome, stashed} =
      try do
        outcome =
          if operation == :local do
            local_execute(subject, fun, evidence_store, metadata)
          else
            BRCE.execute(subject, operation, authority, fun,
              store: evidence_store,
              metadata: metadata
            )
          end

        {outcome, Process.get(slot)}
      after
        Process.delete(slot)
      end

    case outcome do
      {:ok, %{result: consequence, pending: pending, receipt: receipt}} ->
        {result, new_changeset, instructions} = stashed
        meta = receipt_metadata(operation, {subject, basis}, consequence, pending, receipt, claim)
        store = Keyword.get(opts, :store, AshEx4pm.ReceiptStore.Ets)

        case seal(claim, result, meta, store) do
          :ok ->
            {:ok, Ash.Resource.put_metadata(result, @metadata_key, meta), new_changeset,
             instructions}

          {:error, reason} ->
            # The mutation already ran; a replay of this key can no longer be
            # answered from the ledger. Release the claim and surface a typed
            # refusal instead of reporting an unsealed success.
            Logger.error(
              "ReceiptedAction seal failed (#{inspect(reason)}) for #{inspect(claim_key(claim))}; " <>
                "claim released by caller, mutation had already executed"
            )

            # The claim is released exactly once, by run/5 on this error return.
            refuse({:receipt_seal_failed, reason})
        end

      # Pending receipt could not be persisted: BRCE refused before `fun` ran,
      # nothing was committed, so the claim is released by run/5.
      {:error, %Ex4pm.Refusal{code: :pending_receipt_persistence_failed} = refusal} ->
        {:error,
         Refused.exception(
           reason: {:receipt_persistence_failed, refusal.code},
           refusal: refusal
         )}

      # Outcome receipt could not be persisted AFTER `fun` committed: keep the
      # claim so a retry cannot double-write (run/5 skips release for :retain).
      {:error, %Ex4pm.Refusal{code: :outcome_receipt_persistence_failed} = refusal} ->
        Logger.error(
          "ReceiptedAction outcome receipt persistence failed for #{inspect(claim_key(claim))}; " <>
            "mutation already executed, idempotency claim retained"
        )

        {:retain,
         Refused.exception(
           reason: {:receipt_persistence_failed, refusal.code},
           refusal: refusal
         )}

      {:error, %Ex4pm.Refusal{} = refusal} ->
        {:error, Refused.exception(reason: {:authority_refused, refusal.code}, refusal: refusal)}

      {:error, %{error: {:throw, {__MODULE__, :mutation_failed, error}}}} ->
        {:error, error}

      {:error, %{error: %{__exception__: true} = exception}} ->
        {:error, exception}

      {:error, %{error: other}} ->
        {:error, Refused.exception(reason: {:mutation_failed, other})}
    end
  end

  # Authority-free receipting for `operation: :local`: the same pending ->
  # outcome chain `BRCE.execute/5` writes, with a nil authority (no
  # admission is consulted; nothing consequential is being authorized).
  defp local_execute(subject, fun, store, metadata) do
    pending = Receipt.pending(subject, :local, nil, metadata)

    with :ok <- persist_local(pending, store, :pending_receipt_persistence_failed) do
      try do
        result = fun.()
        outcome = Receipt.outcome(pending, result, :alive, Map.put(metadata, :result, :ok))

        with :ok <- persist_local(outcome, store, :outcome_receipt_persistence_failed) do
          {:ok, %{result: result, pending: pending, receipt: outcome}}
        end
      rescue
        exception ->
          failure = %{exception: Exception.message(exception), module: exception.__struct__}

          outcome =
            Receipt.outcome(pending, failure, :blocked, Map.put(metadata, :result, :exception))

          with :ok <- persist_local(outcome, store, :outcome_receipt_persistence_failed) do
            {:error, %{error: exception, pending: pending, receipt: outcome}}
          end
      catch
        kind, reason ->
          outcome =
            Receipt.outcome(
              pending,
              %{kind: kind, reason: inspect(reason)},
              :blocked,
              Map.put(metadata, :result, :caught)
            )

          with :ok <- persist_local(outcome, store, :outcome_receipt_persistence_failed) do
            {:error, %{error: {kind, reason}, pending: pending, receipt: outcome}}
          end
      end
    end
  end

  # Mirrors BRCE's persist/3: a failing store yields a typed refusal, never a
  # MatchError (which the surrounding rescue would misattribute to `fun`).
  defp persist_local(receipt, store, code) do
    result =
      try do
        Store.put(receipt, store)
      rescue
        exception -> {:error, {:exception, exception.__struct__, Exception.message(exception)}}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    case result do
      {:ok, _} ->
        :ok

      other ->
        {:error,
         Ex4pm.Refusal.new(code, "receipt persistence failed; standing cannot advance",
           details: %{
             phase: receipt.phase,
             receipt_hash: receipt.hash,
             subject_hash: receipt.subject_hash,
             operation: receipt.operation,
             do_attempted: receipt.phase == :outcome,
             reason: inspect(other)
           }
         )}
    end
  end

  defp consequence_term(changeset, result) do
    resource = changeset.resource
    primary_key = Ash.Resource.Info.primary_key(resource)

    %{
      resource: resource,
      action: changeset.action.name,
      primary_key: Map.new(primary_key, &{&1, Map.get(result, &1)}),
      changed: Map.take(result, Map.keys(changeset.attributes))
    }
  end

  defp receipt_metadata(operation, {subject, basis}, consequence, pending, receipt, claim) do
    {key, fingerprint} =
      case claim do
        {:claimed, key, _store_key, fingerprint} -> {key, fingerprint}
        _ -> {nil, nil}
      end

    %{
      subject: subject,
      subject_basis: basis,
      operation: operation,
      authority: receipt.authority_hash || :none,
      consequence: receipt.artifact_hash,
      consequence_term: consequence,
      replay: :fresh,
      standing: receipt.standing,
      receipt: receipt,
      receipt_hash: receipt.hash,
      pending_hash: pending.hash,
      idempotency_key: key,
      fingerprint: fingerprint
    }
  end

  defp seal({:claimed, _key, store_key, fingerprint}, result, meta, store) do
    store.seal(store_key, %{fingerprint: fingerprint, result: result, receipt: meta})
  end

  defp seal(_claim, _result, _meta, _store), do: :ok

  defp claim_key({:claimed, key, _store_key, _fp}), do: key
  defp claim_key(_), do: nil

  defp refuse(reason), do: {:error, Refused.exception(reason: reason)}

  # Fields hidden from the actor (or not loaded) must not influence the hash.
  defp visible_only(state) do
    state
    |> Enum.reject(fn {_k, v} ->
      match?(%Ash.ForbiddenField{}, v) or match?(%Ash.NotLoaded{}, v)
    end)
    |> Map.new()
  end

  # Non-public and sensitive attributes never enter the hash, even when the
  # actor can read them (consistent with BrceGate.protected_fields/1).
  defp attribute_names(resource) do
    resource
    |> Ash.Resource.Info.attributes()
    |> Enum.filter(&(&1.public? == true and &1.sensitive? != true))
    |> Enum.map(& &1.name)
  end
end
