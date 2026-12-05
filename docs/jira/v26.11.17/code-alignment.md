# code-alignment — ash_ex4pm v26.11.17

Standing: PASS

## Identity
- Path: `/Users/sac/ash_ex4pm`
- Branch at generation: main
- HEAD: 2064930c2df58c5bc3bf02d5255156a3a8a8219e
- Tracked files: 168
- Tracked docs markdown: 66

## Build manifests (tracked at the commit above)
- `mix.exs`
- `.tool-versions`
- `README.md`

## Top-level layout (tracked file counts)
- `.`: 8
- `.ggen_igniter`: 4
- `.github`: 1
- `.sa2a`: 1
- `LICENSES`: 1
- `config`: 1
- `docs`: 68
- `lib`: 31
- `priv`: 26
- `receipts`: 1
- `test`: 26

## Prior doc waves
- `docs/jira/v26.11.10`
- `docs/jira/v26.11.12`
- `docs/jira/v26.11.16`

## Falsifiers
- Any tracked path above absent at HEAD, or a count differing from `git ls-files`.
- HEAD sha not equal to or an ancestor of the live HEAD.

## Acceptance
```bash
python3 ~/zcode-cli/scripts/docs_v261117.py validate /Users/sac/ash_ex4pm
```
Expected: exit 0 and `PASS`.

## See Also
- `~/zcode-cli/scripts/docs_v261117.py`
