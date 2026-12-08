# Formal verification models

These are the models, proofs and tests that found the bugs in `docs/bugs/` and in issue #17865.

| Folder | What it has |
|---|---|
| `sync/` | TLA+ models of `workflow/sync` (mutexes, semaphores, database locks), and Go tests that confirm them |
| `dispatch/` | TLA+ model of the hot worker pool protocol (`workflow/dispatch`) |
| `taskresult/` | TLA+ model of how the controller merges task results |
| `lean/` | Copies of Go functions with go2lean contracts, and the Lean proofs |
| `tests/` | Go tests that call the real argo-workflows code |

Each folder has a README with the properties it checks and the results.

The `go.mod` in this folder makes it a separate module. Thus `go build ./...` and `go test ./...` at the root of the repository do not compile the Go tests here. To run a test, copy it into the package that it names, or use `go test -overlay`. The paths in the `overlay.json` files point to `/tmp`. Change them before you use them.

TLC runs in a container. See the `run.sh` and `check.sh` scripts.
