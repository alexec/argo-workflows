# A duration with no unit of more than 9223372036 seconds becomes negative

## Component

`pkg/apis/workflow/v1alpha1/utils.go:12-13`, `ParseStringToDuration`:

```go
if val, err := strconv.Atoi(durationString); err == nil {
	duration = time.Duration(val) * time.Second
```

The multiplication by `time.Second` (10^9) overflows `int64` with no error when `val > 9223372036`. `time.ParseDuration` returns an error for the same value with a unit (`"10000000000s"`), but the branch with no unit does not.

Callers:

- `workflow/controller/operator.go:4013`: `suspend.duration`.
- `workflow/controller/operator.go:2690`: template `timeout` (`getTimeoutAsDeadline`).
- `workflow/controller/operator.go:1166`: `retryStrategy.backoff.maxDuration`.
- `workflow/common/retry.go:27` and `:48`: `retryStrategy.backoff.duration` and `retryStrategy.backoff.cap`.
- `pkg/apis/workflow/v1alpha1/workflow_types.go:1290`: `podGC.deleteDelayDuration`.

`workflow/validate/validate.go` does not examine these values, other than a format check of `timeout` (`:579-584`, `strconv.Atoi`, which accepts the value).

## Contract that fails

`SecondsToDuration` in `~/argo-fv/lean/retry/retry.go`, the branch with no unit:

```go
//lean:requires val >= 0
//lean:ensures result >= 0 && result == val * 1000000000
```

go2lean cannot prove it. This witness is proved:

```go
//lean:requires val == 10000000000
//lean:ensures  result < 0
```

## Failing input

| Input | Observed | Expected |
|---|---|---|
| `"9223372036"` | `2562047h47m16s` | the same (the largest value that is correct) |
| `"9223372037"` | `-2562047h47m16.709551616s`, no error | an error, or a value that is not negative |
| `"10000000000"` | `-2346317h47m53.709551616s`, no error | an error, or a value that is not negative |
| `"10000000000s"` | error `invalid duration` | (this is the correct behaviour) |

`RetryBackoffWait` with `duration: "10"` and `cap: "10000000000"` returns `-2346317h47m53.709551616s`.

## How a user gets it

A user writes a very large number to mean "no limit" or "wait a very long time". The result depends on the value modulo 2^64 nanoseconds: `"10000000000"` (10^10 seconds) becomes negative, but `"99999999999"` wraps to about 246 years and is positive. Examples with `"10000000000"`:

- `suspend: {duration: "10000000000"}`: the deadline is in the past, so the node resumes immediately (`operator.go:4019`), not after the long wait.
- `retryStrategy.backoff.maxDuration: "10000000000"`: the deadline is in the past, so the node fails with "Max duration limit exceeded" after the first failure (`operator.go:1177`). No retry occurs.
- `retryStrategy.backoff.cap: "10000000000"`: the wait is negative, so the retry starts immediately. No backoff occurs.
- `timeout: "10000000000"`: the deadline is in the past, so the template times out immediately.

## Impact

The behaviour is the opposite of what the user asked for. There is no error or warning. Medium to low: the values are very large (more than 292 years), but "a very large number" is a usual way to write "no limit".

## Why the tests do not find it

The tests of `ParseStringToDuration` use small values. No test uses a value near the `int64` limit.

## How to reproduce

- go2lean model: `~/argo-fv/lean/retry/retry.go`.
  ```sh
  export PATH="$HOME/.elan/bin:$PATH"
  cd ~/argo-fv/lean && ~/argo-fv/bin/go2lean check -root Verify ./retry
  ```
  Result: `retry.go:17: SecondsToDuration: the proof of its contract failed`. `SecondsWitness` is proved.
- Go test on the real functions: `/tmp/argo-fv-confirm/retry_fv_test.go`, put into `workflow/common` with an overlay, so the repository does not change:
  ```sh
  cd ~/argo-workflows
  go test -overlay /tmp/argo-fv-confirm/overlay.json -run 'TestFVParseStringToDurationWraps|TestFVRetryBackoffWithWrappedCap' -v ./workflow/common/
  ```
  The output has the values in the table above.

## Confidence

High that the parse is wrong (the real function returns negative durations). Medium on how often users write such values.
