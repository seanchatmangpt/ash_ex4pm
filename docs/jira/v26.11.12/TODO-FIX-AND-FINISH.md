# TODO-FIX-AND-FINISH (ash_ex4pm)

Standing: PARTIAL (reconciled against HEAD `16a3623`)

Source: PROJECT-REVIEWS.md R4; verified against `HEAD 16a3623`.

## Fix

- **FIXED (`16a3623`)** HIGH `lib/ash_ex4pm/changes/receipted_action.ex:141-145`:
  `check_authority/2` now runs before `idempotency/5` reservation/replay, and
  `idempotency_store_key/4` + `fingerprint/3` scope by `%{actor, tenant, authority}`
  (`test/ash_ex4pm/receipted_action_test.exs:113-143`).
- **FIXED (`4ea145f` / `mix.exs:86-89`)** HIGH `mix.exs`: `package()[:files]` lists
  `docs/INDEX.md`, `docs/PRD-ARD-v26.10.2.md`, and `docs/diataxis` explicitly —
  `docs/jira/` is not included in the Hex package file list.
- **FIXED (`e06600d`, `2064930`)** MED version drift: `mix.exs:4,59` aligns
  `ash_ex4pm` and `{:ex4pm, "== 26.11.10", path: "../ex4pm", override: true}`
  with `CHANGELOG.md:45-57` and `upgrade_contract_test.exs:35-51`.
- **OPEN (intentional standalone script)** MED `test/ash_ex4pm/evidence_court.exs`:
  remains a standalone script (`mix.exs:16` sets
  `test_ignore_filters: ["test/ash_ex4pm/evidence_court.exs"]`); the same
  invariants run under `mix test` via `test/ash_ex4pm/evidence_pack_test.exs`.
- **FIXED (`e06600d`, HEAD `16a3623` docs pass)** MED stale `== 26.10.1` / `26.10.x`
  pins and version headers updated across `README.md`, `docs/INDEX.md`, and all
  Diátaxis docs to `26.11.10` (preserving the sibling path-dep `SWAP_TO_HEX_ON_RELEASE`
  note).
- **MIXED** LOW items:
  - **OPEN (`receipted_action.ex:460-482`)**: mutation exceptions/throws in
    `local_execute/4` still write a `:blocked` outcome receipt (matching
    `Ex4pm.Evidence.BRCE.execute/5`). Outcome receipt *store persistence* failure
    (`:outcome_receipt_persistence_failed`) now retains the claim and refuses
    typed (`{:retain, Refused}` at `receipted_action.ex:420-430`, `ff6e91b`).
  - **FIXED (`ff6e91b`)**: `:in_flight` claim TTL (`:in_flight_ttl_ms`, default
    `300_000`), caller `:DOWN` monitor, periodic `:reap` timer, and takeover on
    expired `reserve` in `lib/ash_ex4pm/receipt_store/ets.ex:19-34,135-182`.
  - **OPEN (`receipted_action.ex:146-147,333-345`)**: `replayed/1` records
    `replay_verification: {:mismatch, refusal.code}` in metadata and still
    returns `{:ok, ...}` rather than refusing on mismatch.
  - **OPEN (`brce_gate.ex:102-112`)**: `Ex4pm.Evidence.BRCE.execute/4` `case`
    still handles 3 shapes with no catch-all fallback clause.
  - **PARTIALLY FIXED (`ff6e91b`, `2064930`)**: `upgrade_contract_test.exs`
    pins `@ex4pm_tree_sha256` and tests `Ex4pm.Stream.Ingest`; `evidence_pack_test.exs`
    adds canonical digest injectivity and `Ex4pm.OCEL.validate_envelope/1` tests
    (its `:ex4pm_not_available` test at `:174-182` still checks source string +
    `envelope/2`). `call_log_bridge_test.exs:38-41` uses a 5 ms `receive after`
    poll loop in `await/2` (no bare `Process.sleep`).

## Finish

- **FIXED (`16a3623`)** Actor/authority/tenant added to idempotency key + fingerprint,
  with regression tests (`test/ash_ex4pm/receipted_action_test.exs:113-143`).
- **FIXED (`ff6e91b`)** TTL + caller monitor + reaper for stuck `:in_flight` claims,
  with expiry tests (`test/ash_ex4pm/receipt_store_ets_test.exs`).
- **OPEN** Decide/fix replay verification `{:mismatch, code}` handling in
  `ReceiptedAction.replayed/1` and catch-all fallback in `BrceGate.change/3`.

## Commit hygiene

- Resolved at `HEAD 16a3623`: `git status --short -uall` clean prior to this doc
  update. (`docs/jira/v26.11.10/`, `CHANGELOG.md`, `mix.exs`, `mix.lock`,
  `priv/ggen/vendor/`, tests committed across `f5484db`..`16a3623`.)

## Decide

- **RESOLVED (`4ea145f` / `mix.exs:86-89`)** `docs/jira` is excluded from package
  `files:`.
- **RESOLVED (`e06600d`, `2064930`)** `mix.exs:59` pins
  `{:ex4pm, "== 26.11.10", path: "../ex4pm", override: true}` (`SWAP_TO_HEX_ON_RELEASE`).
- **OPEN** Whether to convert `test/ash_ex4pm/evidence_court.exs` to `*_test.exs`
  or keep it as a standalone `elixir` court alongside `evidence_pack_test.exs`.

## Reuse

- `lib/ash_ex4pm/capabilities.ex:224-279` projected/alive/authorized split.
- `lib/ash_ex4pm/capability_projection.ex:69` admission-from-evidence projection.
- `lib/ash_ex4pm/dsl.ex:158-299` Spark DSL + verifier + persist transformer template.
- `lib/ash_ex4pm/notifier.ex:~450-465` public-attributes-only floor; `info.ex:10-37` wrapper.

## See Also

`ex4pm/docs/jira/v26.11.12/TODO-FIX-AND-FINISH.md` · `PROJECT-REVIEWS.md`
