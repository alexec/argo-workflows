# go2lean models of argo-workflows functions

Models of pure functions of argo-workflows (main, `2f3bc673f`), checked with go2lean v0.3.0 (`~/go2lean`, built to `~/argo-fv/bin/go2lean`). The Lean project in `lean/` uses the local Go2Lean library (`path = "/path/to/go2lean/lean"` in `lean/lakefile.toml`).

```sh
export PATH="$HOME/.elan/bin:$PATH"
cd ~/argo-fv/lean
~/argo-fv/bin/go2lean check -root Verify ./paging ./retry ./sequence
```

Each model is a copy of the logic, with these differences: SQL queries are row counts, `strconv.Atoi` and `IntOrString` are their results, and `time.Duration` is `int64`. go2lean does not translate `strings`, `strconv`, `fmt` or `time`.

## Results

| Package | Function | Model of | Contract | Result |
|---|---|---|---|---|
| `paging` | `window` | SQL `limit/offset` (`persist/sqldb/selector.go:131-140`) | `0 <= result <= n` | Proved |
| `paging` | `Page` | `ListWorkflows` page arithmetic (`server/workflow/workflow_server.go:238-286`) | `hasContinue == (offset + n < live + archived)` | **Fails: bug** |
| `paging` | `PageWitness` | the same, 7 live, archive off, limit 5 | 5 items, no `continue`, 2 remain | Proved |
| `paging` | `PageWitnessArchive` | the same, 3 live, 4 archived, limit 5 | 5 items, no `continue`, 2 remain | Proved |
| `retry` | `SecondsToDuration` | `ParseStringToDuration` with no unit (`pkg/apis/workflow/v1alpha1/utils.go:12-13`) | `val >= 0 ==> result >= 0 && result == val*10^9` | **Fails: bug** |
| `retry` | `SecondsWitness` | the same, `val = 10^10` | `result < 0` | Proved |
| `retry` | `ToInt32` | `util/intstr.Int32` (`parametrizable.go:27-34`) | `int64(result) == v` | **Fails: bug** |
| `retry` | `Int32Witness` | the same, `v = 4294967296` | `result == 0` | Proved (by hand) |
| `retry` | `RetriesLeft` | retry limit check (`workflow/controller/operator.go:1223-1230`) | `limit >= attempts ==> can retry` | **Fails: bug** |
| `retry` | `RetriesLeftWitness` | the same, limit 4294967296, 1 attempt | "no more retries" | Proved (by hand) |
| `sequence` | `Expand` | `withSequence` (`workflow/controller/dag/expansion.go:130-189`) | count only: `count` items `start, start+1, …`; end only: each item `start ± i` | Not proved: `go_verify` timed out on the loop invariant with `step = -1`. No counterexample; no bug is claimed. |

The witnesses copy the body of the function: a call in go2lean uses the contract of the callee, and that contract is false.

## Bugs

Each bug is confirmed with a Go test on the real function (`/tmp/argo-fv-confirm/*_fv_test.go`, put into the package with `go test -overlay /tmp/argo-fv-confirm/overlay.json`, so the repository does not change):

- `docs/bugs/workflow-list-pagination-sets-no-continue-when-live-workflows-remain.md` (related: #15639)
- `docs/bugs/unitless-duration-over-9223372036-seconds-becomes-negative.md`
- `docs/bugs/retry-limit-and-backoff-factor-silently-truncated-to-int32.md`

## Examined and not modelled

- `GeneratePodName` (`workflow/util/pod_name.go`): the prefix truncation cannot occur for valid names (workflow name at most 63 characters, template name at most `workflowFieldMaxLength`), and the hash budget holds for 64-bit node IDs.
- `RetryBackoffWait` saturation (`workflow/common/retry.go:39-45`): the float bound can be wrong only when the base duration is a power of two nanoseconds. Not a realistic input.
- `Progress.Add`: overflows only near `MaxInt64`, from user-reported progress. Not realistic.
