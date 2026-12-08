# Formal verification (TLA+ and Lean 4)

This folder has the tools and models that find the causes of bugs in argo-workflows.
Use TLA+ for concurrency: reconciles, informers, API writes, and crashes.
Use Lean 4 with go2lean for arithmetic and other pure functions.

## Layout

| Path | Contents |
|---|---|
| `hack/fv/tlc.sh` | The one TLC runner. All TLA+ runs go through it. |
| `hack/fv/check.sh` | Runs each TLC config and compares the result with the expected result. |
| `hack/fv/lean.sh` | Runs `go2lean check` on Go packages, and keeps the Lake project at the go2lean version. |
| `hack/fv/go.mod` | A separate Go module. It pins go2lean as a Go tool. The main `go.mod` and `vendor/` do not change. |
| `hack/fv/tla/<area>/` | TLA+ specs (`*.tla`), configs (`*.cfg`) and a README with the properties and results. |
| `hack/fv/models/<pkg>/` | Go copies of argo functions, with `//lean:` contracts, for go2lean. |
| `hack/fv/lean/` | The Lake project. `Verify/Gen` is generated. `Verify/Proofs` has the proofs. |
| `docs/bugs/*.md` | Bugs that the models found. |
| `docs/bugs/causes/` | One file for each cause that an agent finds (see the template below). |
| `**/fv_*_test.go` | Reproduction tests on the real code, with the build tag `fv`. |

## Commands

| Command | What it does |
|---|---|
| `make fv-tlc SPEC=hack/fv/tla/sync/SyncLock.tla CFG=hack/fv/tla/sync/Mutex.cfg` | Runs TLC on one config. |
| `make fv-check` | Runs all configs. It fails if a config does not give its expected result. |
| `make fv-lean PKG=hack/fv/models/retry` | Translates the package and checks the proofs of the full Lean library. |
| `make fv-test` | Runs all reproduction tests. Each test fails while its bug is not fixed. |
| `go test -tags fv -run TestFVName ./path/` | Runs one reproduction test. |

## Setup

- TLC: `tlc.sh` downloads `tla2tools.jar` (the version and SHA-256 are at the top of the script) into `$HOME/.cache/argo-fv`.
  It uses `java` if `java -version` works.
  If not, it uses Docker with `eclipse-temurin:21-jre`.
  With Colima, Docker can mount only folders in `$HOME`, so keep the worktree in `$HOME`.
- TLC reads a config only from the folder of its spec. Keep each `.cfg` beside its `.tla`.
- Lean: install elan (`brew install elan-init`, or the script at <https://elan.lean-lang.org>).
  `lean.sh` adds `$HOME/.elan/bin` to `PATH`.
  The first build downloads the toolchain in `hack/fv/lean/lean-toolchain`.
- go2lean: `go tool go2lean` in `hack/fv`. To change the version, change one line:
  `cd hack/fv && go get -tool github.com/kitproj/go2lean/cmd/go2lean@<tag>`.
  The next `make fv-lean` sets the same tag in `lean/lakefile.toml`, runs `lake update`, and copies the `lean-toolchain` of that tag.
  Commit these changes.

## Low priority

All runs use low priority: `nice -n 19`, one TLC worker, and the TLC state files in a temporary folder.
Do not add more TLC workers. Do not remove `nice`.

Before a long run (TLC, Lean, or a Go test suite), lease the `build` resource and release it when the run ends.
A fork cannot wait for a lease.
Thus, if `build` is not free at once, a fork runs at low priority without the lease.
The scripts and Make targets are always at low priority, so this is safe.

## Method

Do these steps for each bug.

1. Read the bug and the Go code. Find the shared state: the Workflow status, informer caches, API objects, in-memory maps, and files.
2. Write the model. Make one model step for each Go statement that reads or writes shared state.
   A step that holds a lock (for example a `Manager` method under `sm.lock`) can be one step.
   One reconcile of one workflow can be one step if it reads and writes only its own copy, and then persists it.
3. In each action, write a comment with the Go function and `file:line`.
4. Add constants that turn real behavior on and off: crashes, lost writes, an informer that is behind, a controller restart, and the fix.
   Example: `MUTEX_WAITING_NEEDS_HOLDER = TRUE` is the Go behavior, and `FALSE` is the fix.
5. Write each property as an invariant or a temporal property. Give it a name that a person can read (`NoStaleQueueEntry`).
6. Make two configs: one with the Go behavior, and one with the fix (`<Name>Fixed.cfg`).
   Start each config with its spec and its expected result:

   ```text
   \* fv-spec: SyncLock.tla
   \* fv-expect: fail NoStaleQueueEntry
   ```

   Use `\* fv-expect: pass` for a config that must pass.
   Keep the state space small, so that a config runs in less than one minute.
7. Run `make fv-tlc`. For each counterexample, map each step of the trace to a Go `file:line`.
   If a step has no Go line, the model is wrong. Fix the model, not the claim.
8. Confirm the bug with a Go test on the real code (see the next section).
   If the Go test does not fail, the counterexample is not a bug. Write down why (as for `Race.cfg` in `tla/taskresult/README.md`).
9. Change the Go code for the fix. Make the constant of the fix in the model match the change.
   The fixed config must pass, and the Go test must pass.
10. Run `make fv-check`. Each config must give its expected result.

For go2lean, the steps are the same, but the model is a copy of the function in `hack/fv/models/<pkg>/`, with `//lean:requires` and `//lean:ensures` contracts.
A contract that fails shows a possible bug. A "witness" function (a copy of the body with fixed inputs) gives the failing input.
go2lean v0.4.0 cannot yet build a real argo package: `go2lean gen` translates all functions and imports of the package, and the generated Lean does not build.
Thus, copy the function. Write the differences from the real code in the package comment.

## Reproduction tests

- Put the test in the package of the real code, in a file named `fv_<area>_test.go`.
- Start the file with `//go:build fv`. Thus `go build`, `go vet` and `make test` do not see it.
- Name the test `TestFV<What>`.
- The test calls the real code. It uses the same steps as the counterexample.
- The test fails while the bug is there. Its message says what is wrong.
- When the fix is in the code, the test passes. Then move it to a normal test file without the tag, as a regression test.

## Cause file template

Write one file for each cause: `docs/bugs/causes/<issue>-<description>.md`.
`<issue>` is the issue number. `<description>` is a short kebab-case description.

````markdown
# <One sentence: what the bug does>

- Issue: https://github.com/argoproj/argo-workflows/issues/<number>
- Still possible on main: yes | no | unknown (main at <commit>)

## Property

<The property that fails, in words, and its name in the model (for example `NoStaleQueueEntry`).>

## Cause

<What the Go code does wrong, with file:line.>

## Trace

<For TLA+: each step of the counterexample, mapped to Go file:line.>
<For go2lean: the contract that fails, and the failing input.>

| Step | Model action | Go code |
|---|---|---|
| 1 | `Acquire("a")` | `workflow/sync/sync_manager.go:<line>` |

## Go test

<The test name, file and command, and its output on main. It must fail on main.>

## Proposed fix

<The change to the Go code, as a diff or as exact steps.>

## Evidence for the fix

- Model: <config with the fix> passes (<states>, <time>). The config with the Go behavior still fails.
- Go test: passes with the fix.
- `make fv-check`: all configs give their expected result.

## Confidence

high | medium | low. <Why the confidence is high, medium or low. What the model does not have.>
````
