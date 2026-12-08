// Package retry models integer arithmetic in the retry path of argo-workflows
// (main, 2f3bc673f).
package retry

// SecondsToDuration is the unit-less branch of
// pkg/apis/workflow/v1alpha1/utils.go:12-13 ParseStringToDuration:
//
//	if val, err := strconv.Atoi(durationString); err == nil {
//		duration = time.Duration(val) * time.Second
//
// strconv.Atoi is replaced by its result val (any int64), and time.Duration is
// int64 nanoseconds. Contract: a duration of a non-negative number of seconds
// is not negative, and is that number of seconds.
//
//lean:requires val >= 0
//lean:ensures result >= 0 && result == val * 1000000000
func SecondsToDuration(val int64) int64 {
	return val * 1000000000
}

// ToInt32 is util/intstr/parametrizable.go:27-34 Int32 after Int: the string
// form is parsed by strconv.Atoi to an int (64 bits), then converted with
// int32(*v). Contract: the value the user wrote is the value the controller
// uses, or an error is returned (here: ok is false).
//
//lean:ensures ok ==> int64(result) == v
func ToInt32(v int64) (result int32, ok bool) {
	return int32(v), true
}

// RetriesLeft is the limit check in workflow/controller/operator.go:1223-1230:
// limit, err := intstr.Int32(retryStrategy.Limit); fail when
// int32(len(childNodeIds)) > *limit. Contract: with a limit of at least the
// number of attempts already made, the node can retry.
//
//lean:requires attempts >= 1 && attempts <= 1000 && limit >= int64(attempts)
//lean:ensures result
func RetriesLeft(attempts int32, limit int64) bool {
	l, _ := ToInt32(limit)
	return !(attempts > l)
}

// SecondsWitness is a counterexample to SecondsToDuration, proved: 10^10
// seconds (about 317 years) gives a negative duration.
//
//lean:requires val == 10000000000
//lean:ensures  result < 0
func SecondsWitness(val int64) int64 {
	return SecondsToDuration(val)
}

// Int32Witness is a counterexample to ToInt32, proved: 4294967296 becomes 0.
//
//lean:requires v == 4294967296
//lean:ensures  ok && result == 0
func Int32Witness(v int64) (result int32, ok bool) {
	// the body of ToInt32, inline: a call would use its (failed) contract
	return int32(v), true
}

// RetriesLeftWitness is a counterexample to RetriesLeft, proved: limit
// 4294967296 and 1 attempt gives "no more retries".
//
//lean:requires attempts == 1 && limit == 4294967296
//lean:ensures  !result
func RetriesLeftWitness(attempts int32, limit int64) bool {
	// the bodies of RetriesLeft and ToInt32, inline
	l := int32(limit)
	return !(attempts > l)
}
