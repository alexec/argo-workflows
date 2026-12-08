// Package sequence models the arithmetic of withSequence expansion,
// workflow/controller/dag/expansion.go:130-189 expandSequence (int64 there, int here: both 64 bits) (argo-workflows
// main, 2f3bc673f). The IntOrString parsing is replaced by its results, and
// the item formatting by the int value of each item.
package sequence

func abs64(x int) int {
	if x < 0 {
		return -x
	}
	return x
}

// Expand returns the item values of a sequence. hasEnd and hasCount say which
// of end and count the user set (at least one).
//
// Contract: with count only, the sequence has count items that start at start
// and go up by 1; each item is between start and end.
//
//lean:requires hasEnd || hasCount
//lean:requires start >= -1000000000 && start <= 1000000000
//lean:requires end >= -1000000000 && end <= 1000000000
//lean:requires count >= 0 && count <= 1000000000
//lean:ensures  hasCount && !hasEnd ==> len(result) == count
//lean:ensures  forall i int :: 0 <= i && i < len(result) && hasEnd && !hasCount ==> (start <= end ==> result[i] == start + i) && (start > end ==> result[i] == start - i)
//lean:ensures  hasCount && !hasEnd ==> (forall i int :: 0 <= i && i < len(result) ==> result[i] == start + i)
func Expand(start, end, count int, hasEnd, hasCount bool) []int {
	if !hasEnd {
		end = start + count - 1
	}
	step := 1
	if start > end {
		step = -1
	}
	numElements := abs64(end-start) + 1
	if hasCount {
		numElements = min(numElements, count)
	}
	var items []int
	//lean:invariant len(items) == i && i >= 0 && (numElements >= 0 ==> i <= numElements) && (numElements < 0 ==> i == 0)
	//lean:invariant step == 1 || step == -1
	//lean:invariant forall j int :: 0 <= j && j < len(items) ==> items[j] == start + j*step
	//lean:decreases numElements - i
	for i := 0; i < numElements; i++ {
		items = append(items, start+i*step)
	}
	return items
}
