# HALVETH · Project state

| Role | Input | Result |
| --- | --- | --- |
| OBSERVATION | Local Git checkout | Current branch, commit and paths with changes |
| CONTINUITY | Observation and previous state | Changes since the previous cycle and pending reviews |
| DECISION | Observation and review history | Required checks and review status |

Runtime R1_3 writes functional role keys. For earlier schemas, the importer reads the object with a head field and the object with a selected action. It rejects ambiguous records. Previous sample snapshots are available in the Git history. Runtime records stay local in .triad-runtime/.

## Core invariants

- UNKNOWN != FALSE
- SOURCE != TRUTH
- SIMILARITY != CAUSALITY
- ABBILD != PERSON
- PRESERVE > DESTROY
- VERIFY > ASSUME
- REVERSIBLE > IRREVERSIBLE

## GitHub

This repository acts as the shared public control-plane.

Repository metadata can be refreshed locally with GitHub CLI.

`REPOSITORIES.json` is the **current public-only** catalog. Refresh and check it
with `python scripts/update_public_repositories.py` and
`python scripts/update_public_repositories.py --check` from the repository root.
The script reads current GitHub visibility and omits private repositories. The
`capturedAt` timestamp describes this snapshot; it does not revise historical
commits or prove that a repository will stay public.

## Local runtime boundary

`scripts/Invoke-Triad.ps1` reads the Git repository that contains the engine,
even when invoked from another directory. It leaves the caller's working
directory unchanged. Native Git errors stop the run before a successful state
receipt is written. Both staged and unstaged diffs are checked; generated
`.triad-runtime/` files remain separate from source observations.

The engine rejects an environment containing `GIT_DIR`, `GIT_WORK_TREE`,
`GIT_INDEX_FILE`, `GIT_COMMON_DIR`, `GIT_OBJECT_DIRECTORY`,
`GIT_ALTERNATE_OBJECT_DIRECTORIES` or `GIT_NAMESPACE` before reading Git or
writing runtime records. These overrides can select a different repository,
index or object source even when the working directory matches. The diagnostic
lists variable names only; the engine leaves the caller's environment intact.
Normal Git configuration remains available.

Cycles are explicitly bounded to 1–100. This engine observes local Git metadata
and selects a local verification step; it does not run a trading service,
connect a wallet, or apply its declared action proposals automatically.

Each observed revision change opens a direct-parent question for that exact pair
of Git object IDs. Repeating an observation keeps the question open, even after
restart. To check pending pairs against locally available raw commit headers, run
`./scripts/Invoke-Triad.ps1 -Cycles 1 -VerifyHistory`. This uses Git's
`--no-replace-objects` and `--no-lazy-fetch` options.

`STATE.json` retains each pair, the checker version, its parent list and the time
of a completed check. `PASSED` means the previous revision is listed as a direct
parent. `FAILED` means it is absent from that list. A checker error leaves the
pair open as `CHECK_ERROR` for the next explicit verification. A pair without
a known source remains `UNKNOWN_BASELINE`. These verdicts concern Git ancestry
only. Source correctness and general historical review require separate evidence.
The local state is trusted checkout data. A legacy R1.1 state can recover the
open review it still names. Earlier requests absent from that snapshot have
unknown coverage.

Run the parser/registry check and the isolated runtime regression from PowerShell:

```powershell
./scripts/Test-Triad.ps1
./scripts/Test-TriadRuntime.ps1
```
