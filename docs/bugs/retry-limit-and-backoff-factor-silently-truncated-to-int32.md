# The retry limit and the backoff factor are truncated to 32 bits with no error

## Component

- `util/intstr/parametrizable.go:27-34`, `Int32`: `Int` parses the string form with `strconv.Atoi` (64 bits), then `Int32` converts it with `int32(*v)`. A value outside the `int32` range changes with no error.
- `workflow/controller/operator.go:1223-1230`: `retryStrategy.limit` goes through `intstr.Int32`. The node fails with "No more retries left" when `int32(len(childNodeIds)) > *limit`.
- `workflow/controller/operator.go:1195`: the backoff path compares with `int32(retryStrategy.Limit.IntValue())`, another 32-bit truncation.
- `workflow/common/retry.go:32`: `retryStrategy.backoff.factor` goes through `intstr.Int32`.

The integer form of `IntOrString` is `int32`, so JSON rejects these values. The string form (`limit: "4294967296"`, or a `{{inputs.parameters.…}}` value that resolves to it) is accepted. `workflow/validate/validate.go` does not examine `limit` or `factor`.

## Contract that fails

In `~/argo-fv/lean/retry/retry.go`:

```go
// ToInt32: the value the user wrote is the value the controller uses, or an error.
//lean:ensures ok ==> int64(result) == v

// RetriesLeft: with a limit of at least the number of attempts, the node can retry.
//lean:requires attempts >= 1 && attempts <= 1000 && limit >= int64(attempts)
//lean:ensures result
```

go2lean cannot prove them. These witnesses are proved (by hand, in `lean/Verify/Proofs/Retry.lean`):

```go
//lean:requires v == 4294967296
//lean:ensures  ok && result == 0          // Int32Witness

//lean:requires attempts == 1 && limit == 4294967296
//lean:ensures  !result                    // RetriesLeftWitness: "no more retries"
```

## Failing input

| Field | Input | Observed | Expected |
|---|---|---|---|
| `limit` | `"2147483648"` | `-2147483648`, no error; no retries | an error, or 2147483648 retries |
| `limit` | `"4294967296"` | `0`, no error; "No more retries left" after the first attempt | an error, or 4294967296 retries |
| `factor` | `"4294967298"` | `2`, no error; the third attempt waits 4s with `duration: "1"` | an error |

## How a user gets it

A user writes a very large retry limit as a string to mean "retry for ever", for example `retryStrategy: {limit: "9999999999"}`. That value becomes `1410065407`, so it still retries. But `"4294967296"` becomes 0, and `"2147483648"` becomes negative: the step fails after the first failure. The result depends on the low 32 bits of the number, so it is difficult for the user to understand.

## Impact

Low. The values are unusual. But there is no error. Retries that the user asked for do not occur, and the message "No more retries left" is incorrect.

## Why the tests do not find it

`util/intstr` tests use small values. No test uses a string value outside the `int32` range.

## How to reproduce

- go2lean model: `~/argo-fv/lean/retry/retry.go`.
  ```sh
  export PATH="$HOME/.elan/bin:$PATH"
  cd ~/argo-fv/lean && ~/argo-fv/bin/go2lean check -root Verify ./retry
  ```
  Result: `ToInt32` and `RetriesLeft` fail. `Int32Witness` and `RetriesLeftWitness` are proved.
- Go test on the real functions: `/tmp/argo-fv-confirm/retry_fv_test.go`, put into `workflow/common` with an overlay, so the repository does not change:
  ```sh
  cd ~/argo-workflows
  go test -overlay /tmp/argo-fv-confirm/overlay.json -run TestFVInt32Truncates -v ./workflow/common/
  ```
  Output:
  ```
  Int32("2147483648") = -2147483648
  Int32("4294967296") = 0
  Int32("4294967298") = 2
  retry limit "4294967296" -> 0; after 1 attempt, "No more retries left" = true
  factor "4294967298", 3rd attempt wait = 4s (factor used: 2)
  ```

## Confidence

High that the conversion is wrong (the real function returns the truncated values). Low on how often users write such values.
