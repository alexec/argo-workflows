//go:build fv

// Reproductions of the bugs that the go2lean model hack/fv/models/retry found.
// Each test fails while its bug is not fixed. Run: go test -tags fv -run TestFV ./workflow/common/
package common

import (
	"testing"

	"k8s.io/apimachinery/pkg/util/intstr"

	wfv1 "github.com/argoproj/argo-workflows/v4/pkg/apis/workflow/v1alpha1"
	argointstr "github.com/argoproj/argo-workflows/v4/util/intstr"
)

func TestFVParseStringToDurationWraps(t *testing.T) {
	for _, s := range []string{"9223372036", "9223372037", "10000000000", "10000000000s"} {
		d, err := wfv1.ParseStringToDuration(s)
		t.Logf("ParseStringToDuration(%q) = %v (%d ns), err=%v", s, d, int64(d), err)
		if err == nil && d < 0 {
			t.Errorf("ParseStringToDuration(%q) = %v: a positive number of seconds gave a negative duration", s, d)
		}
	}
}

func TestFVRetryBackoffWithWrappedCap(t *testing.T) {
	rs := &wfv1.RetryStrategy{Backoff: &wfv1.Backoff{Duration: "10", Cap: "10000000000"}}
	d, err := RetryBackoffWait(rs, 1)
	t.Logf("RetryBackoffWait(duration=10, cap=10000000000) = %v, err=%v", d, err)
	if err == nil && d < 0 {
		t.Errorf("backoff wait is negative: %v", d)
	}
}

func TestFVInt32Truncates(t *testing.T) {
	for _, s := range []string{"2147483647", "2147483648", "4294967296", "4294967298"} {
		v := intstr.FromString(s)
		i, err := argointstr.Int32(&v)
		if err != nil {
			t.Logf("Int32(%q) err=%v", s, err)
			continue
		}
		t.Logf("Int32(%q) = %d", s, *i)
		if s != "2147483647" {
			t.Errorf("Int32(%q) = %d with no error: the value was silently truncated", s, *i)
		}
	}
	// the retry-limit check of operator.go:1223-1230
	limit := intstr.FromString("4294967296")
	l, _ := argointstr.Int32(&limit)
	attempts := int32(1)
	t.Logf("retry limit %q -> %d; after 1 attempt, \"No more retries left\" = %v", limit.StrVal, *l, attempts > *l)
	// factor
	f := intstr.FromString("4294967298")
	rs := &wfv1.RetryStrategy{Backoff: &wfv1.Backoff{Duration: "1", Factor: &f}}
	d, _ := RetryBackoffWait(rs, 3)
	t.Logf("factor %q, 3rd attempt wait = %v (factor used: 2)", f.StrVal, d)
}
