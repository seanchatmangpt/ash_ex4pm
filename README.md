# AshEx4pm

AshEx4pm (`:ash_ex4pm`, package version 26.11.10 per `mix.exs`) is an Ash extension for automatic
OCEL 2.0 event emission and an optional BRCE admission gate, built on ex4pm's real
`Ex4pm.Stream.Ingest.ingest_envelope/1` and `Ex4pm.Evidence.BRCE.execute/4`
(`mix.exs` `description/0`). Its main module `lib/ash_ex4pm.ex` describes it as the Ash projection
for ex4pm process evidence, admitted runtime capabilities, wasm4pm analysis, ferroplan planning,
and receipted Ash actions. It is a `Spark.Dsl.Extension` (section from `AshEx4pm.Dsl`, transformer
`AshEx4pm.Transformers.Persist`, verifier `AshEx4pm.Verifiers.Verify`).

The ownership boundary is deliberate:

~~~text
Ash resource/domain
        |
        v
    AshEx4pm
        |
        v
      ex4pm
       /  \
      v    v
 wasm4pm  ferroplan
~~~

wasm4pm and ferroplan own algorithms and planning semantics. ex4pm owns their
runtime integration, admission, evidence, replay, and provider boundaries.
AshEx4pm owns the Ash-facing projection. A capability being known or projected
does not mean it is ALIVE, authorized, or allowed to perform DO.

## Requirements

- Elixir `~> 1.17` and Ash `~> 3.0 and >= 3.38.0` (`mix.exs` `deps/0`). CI runs OTP 27.1 with
  Elixir 1.17.3 (`.github/workflows/ci.yml`); `.tool-versions` pins `elixir 1.20.4-otp-29` and
  `erlang 29.1.1`.
- ex4pm as a **sibling checkout** at `../ex4pm`, version exactly 26.11.10. `mix.exs` pins
  `{:ex4pm, "== 26.11.10", path: "../ex4pm", override: true}` (`SWAP_TO_HEX_ON_RELEASE`); Mix
  rejects any other `../ex4pm` version. CI clones tag `v26.11.10` of
  `https://github.com/seanchatmangpt/ex4pm` into the sibling path before fetching deps.

## Getting started

~~~sh
$ git clone --depth 1 --branch v26.11.10 https://github.com/seanchatmangpt/ex4pm.git ../ex4pm
$ mix deps.get
$ mix verify
~~~

`mix verify` is the only alias in `mix.exs`: `format --check-formatted`, then `compile
--warnings-as-errors`, then `test`. `test/ash_ex4pm/upgrade_contract_test.exs` pins a content
digest of `../ex4pm`, so the sibling checkout must be at a matching tree.

A dev-only `mix ash_ex4pm.ggen.sync` task (`lib/mix/tasks/ash_ex4pm.ggen.sync.ex`) runs the
ggen_igniter generation units in `priv/ggen/manifest.json`. The task resolves a
`{{ex4pm_ontology}}` placeholder to ex4pm's packaged `priv/ontology/ex4pm.ttl`, but the one
shipped unit (`ash-ex4pm-evidence-pack`, vendored from `ggen-marketplace` under
`priv/ggen/vendor/`) instead names the vendored
`priv/ggen/vendor/render/ash-ex4pm-evidence-pack/ontology.ttl`
(`git show HEAD:priv/ggen/manifest.json | rg -c ex4pm_ontology` => 0).

## Installation

~~~elixir
def deps do
  [
    {:ash_ex4pm, "~> 26.11"}
  ]
end
~~~

The patch component of ex4pm's CalVer is contract-bearing, so this project does
not widen or invent compatibility with an unverified upstream release.

## Documentation

The README is the entrypoint, not the full manual. Start with the
[Diátaxis index](docs/INDEX.md) and [docs/diataxis/index.md](docs/diataxis/index.md).

Canonical upstream documentation:

- [ex4pm Diátaxis reference](https://github.com/seanchatmangpt/ex4pm/blob/main/docs/diataxis/reference.md)
- [wasm4pm Diátaxis index](https://github.com/seanchatmangpt/wasm4pm/blob/main/docs/INDEX.md)
- [ferroplan planning types](https://github.com/seanchatmangpt/ferroplan/blob/main/docs/planning-types.md)
- [ferroplan FOND/HDDL semantics](https://github.com/seanchatmangpt/ferroplan/blob/main/docs/FOND-HTN.md)

## Minimal OCEL resource

Declare an ex4pm DSL block. `AshEx4pm.Transformers.Persist` registers `AshEx4pm.Notifier` into the
resource's persisted `:simple_notifiers` for every resource that declares `extensions: [AshEx4pm]`
(`lib/ash_ex4pm/transformers/persist.ex`, `lib/ash_ex4pm/notifier.ex` moduledoc), so no explicit
`notifiers:` entry is required; listing it anyway is harmless because the transformer de-duplicates.

~~~elixir
defmodule MyApp.Order do
  use Ash.Resource,
    domain: MyApp.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshEx4pm]

  ex4pm do
    activity(:order_created, on: :create)
  end

  actions do
    defaults([:read, :destroy])

    create :create do
      primary?(true)
      accept([:status])
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:status, :atom, default: :pending, public?: true)
  end
end
~~~

A matching post-commit notification builds an OCEL 2.0 envelope and delegates
to `Ex4pm.Stream.Ingest.ingest_envelope/1`. A refused ingest does not roll back the
already-committed Ash action. The step-by-step walkthrough is
[Tutorial: emit OCEL events from an Ash resource](docs/diataxis/tutorials/emit-ocel-events-from-an-ash-resource.md).

## Capability discovery

Since v26.10.2 (current package version 26.11.10), AshEx4pm ships a
machine-readable projection registry:

~~~elixir
AshEx4pm.capabilities()
AshEx4pm.capabilities(owner: :ferroplan)
AshEx4pm.capability(:ferroplan_plan)
AshEx4pm.capability_standing(:wasm_algorithms)
~~~

The important distinction is:

~~~text
upstream capability
    != projected capability
    != admitted runtime capability
    != authorized consequence
~~~

The registry records the canonical owner, Ash projection, function/arity,
boundary, authority semantics, DO authority, and documentation for each
projected capability (`lib/ash_ex4pm/capabilities.ex`). It holds 15 ids (`git show
HEAD:lib/ash_ex4pm/capabilities.ex | rg -c '^\s+id: :'`). See
[Capability reference](docs/diataxis/reference/api.md).

## wasm4pm through AshEx4pm.WasmRuntime

AshEx4pm.WasmRuntime delegates to ex4pm's canonical wasm runtime surface. It
owns no wasm4pm semantics. If the installed ex4pm lacks a required contract function, every call
returns a typed `:wasm_runtime_unavailable` refusal with standing `:partial_alive`.

Representative calls:

~~~elixir
AshEx4pm.WasmRuntime.available?()
AshEx4pm.WasmRuntime.standing()
AshEx4pm.WasmRuntime.algorithms()
AshEx4pm.WasmRuntime.statistics(:mean, [1, 2, 3])
AshEx4pm.WasmRuntime.forecast([1, 2, 3])
~~~

The wider wasm4pm substrate includes process mining, object-centric querying,
statistics, forecasting, deterministic cognition and planning. Upstream
existence does not imply that every capability is projected or ALIVE here; use
the registry and live standing surfaces rather than README inference.

## ferroplan through AshEx4pm

The stateless planning seam is AshEx4pm.FerroplanRuntime (over `Ex4pm.Engine.Ferroplan`):

~~~elixir
AshEx4pm.FerroplanRuntime.available?()
AshEx4pm.FerroplanRuntime.standing()
AshEx4pm.FerroplanRuntime.plan(domain, problem)
AshEx4pm.FerroplanRuntime.plan_production(domain, problem)
~~~

The stateful seam is AshEx4pm.FerroplanSessions (over `Ex4pm.Engine.Ferroplan.Sessions`):

~~~elixir
{:ok, session} = AshEx4pm.FerroplanSessions.new(domain, problem)
AshEx4pm.FerroplanSessions.observe(session.id, observation)
AshEx4pm.FerroplanSessions.think(session.id)
AshEx4pm.FerroplanSessions.replan_following(session.id)
AshEx4pm.FerroplanSessions.repair(session.id)
~~~

Planning and session results are CONSTRUCT-side candidates. They do not mutate
Ash business state and do not acquire DO authority by crossing the adapter.

## BRCE: admission-only and receipted DO are separate

AshEx4pm exposes two intentionally different changes. The trade-offs are tabulated in
[How-to: run a receipted Ash action](docs/diataxis/how-to/run-a-receipted-ash-action.md).

### Admission-only: AshEx4pm.Changes.BrceGate

~~~elixir
create :create do
  change({AshEx4pm.Changes.BrceGate, operation: :create_order})
end
~~~

BrceGate performs pre-action admission with a pure placeholder callback. Its
receipt proves admission, not the later Ash mutation. Use this when admission
alone is the required boundary.

### Receipted DO: AshEx4pm.Changes.ReceiptedAction

~~~elixir
create :create do
  change({AshEx4pm.Changes.ReceiptedAction, operation: :create_order})
end
~~~

ReceiptedAction installs an outermost around_action and runs the real Ash
mutation inside `Ex4pm.Evidence.BRCE.execute/5`. The outcome receipt binds the
real consequence digest, and the returned Ash record carries
`ash_ex4pm_receipt` metadata. It also supports subject checks and idempotency.

The remaining boundary is narrower: the receipt is sealed inside the
around_action transaction scope. A transactional commit failure after that hook
returns is not yet captured and remains unverified for transactional data
layers.

For update/destroy actions using ReceiptedAction, follow the module contract and
set `require_atomic? false`.

## Capability boundaries

The public capability graph currently includes:

- OCEL 2.0 event emission and object relationships;
- BRCE admission-only gating;
- BRCE-wrapped receipted Ash DO;
- wasm4pm algorithm discovery, statistics and forecasting through ex4pm;
- ferroplan stateless planning and production planning;
- stateful ferroplan sessions for think, repair, probe and replanning;
- Ex4pm.Engine.Result projection into Ash-friendly evidence (`AshEx4pm.EngineRun`);
- the canonical economic ISA adapter (`AshEx4pm.EconomicISA`);
- Reactor step/run lifecycle telemetry as OCEL-aligned events
  (`AshEx4pm.Reactor.OcelMiddleware`).

No alternate wasm or planner semantics are implemented in AshEx4pm.

## Non-goals

- Global notifier injection: only resources that declare `extensions: [AshEx4pm]` get
  `AshEx4pm.Notifier`; an explicit `notifiers:` entry is redundant, not required.
- Automatic Reactor middleware injection.
- Treating a plan, forecast, analysis result, or capability descriptor as
  execution authority.
- Claiming ALIVE solely because code or an upstream algorithm exists.
- Duplicating wasm4pm or ferroplan semantic registries.

## Verification

CI (`.github/workflows/ci.yml`, on push to `main` and on pull requests) runs `mix verify`:
formatting check, warnings-as-errors compilation, and the real test suite. The suite has 21
`*_test.exs` files (`git ls-files 'test/*_test.exs' 'test/*/*_test.exs' | wc -l`);
`test/ash_ex4pm/evidence_court.exs` is excluded from that count and ignored via
`test_ignore_filters` in `mix.exs`. Since v26.10.2 the suite also tests the capability registry
for unique IDs, real exported projection functions, documentation coverage, and the
planner/DO separation.

## License

MIT (`LICENSE`, `LICENSES/MIT.txt`). `CHANGELOG.md` follows Keep a Changelog.

## Repository status

| Item | Value (as of HEAD) |
|---|---|
| As-of commit | `b474dee` (`git -C /Users/sac/ash_ex4pm rev-parse HEAD`) |
| Branch | `main` (remote `seanchatmangpt/ash_ex4pm`) |
| Primary language | Elixir: `.ex` + `.exs` = 10272 lines; next `.md` 3854, `.tmpl` 1266, `.ttl` 432, `.yml` 82 (`git ls-files '*.<ext>' \| xargs wc -l`) |
| Active source lines | 10272 (`git ls-files '*.ex' '*.exs' \| xargs wc -l`): `lib/` 4777, `test/` 5331, `mix.exs`/config/formatter/docs example 164 |
| Last commit date | 2026-12-05 (`git log -1 --format=%cI`) |
| Status | active |
| Evidence | HEAD commit `b474dee` dated 2026-12-05, three days before the 2026-12-08 sweep; nine commits on 2026-12-05 alone (`git log --format='%h %cI' \| rg -c 2026-12-05`) |
