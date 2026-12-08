// Package paging is a model of the page arithmetic in
// server/workflow/workflow_server.go ListWorkflows (argo-workflows main,
// 2f3bc673f), with ShowRemainingItemCount false (the default; the UI and CLI
// never set it). The SQL and k8s calls are replaced by counts:
//
//   - live: rows in the live (SQLite) store that match the filter,
//   - archived: rows in the archive that match the filter,
//
// so a store "returns" min(limit, rows-offset) rows, and
// HasMoreWorkflows(options) is "a row exists at archive index Offset+Limit"
// (persist/sqldb/workflow_archive.go:502, Limit(1).Offset(Offset+Limit)).
package paging

// window is the number of rows a SQL "limit lim offset off" returns from n
// rows (selector.go:131-140: limit 0 means all rows, and offset is ignored).
//
//lean:requires n >= 0 && off >= 0 && lim >= 0
//lean:ensures result >= 0 && result <= n
func window(n, off, lim int) int {
	if lim == 0 {
		return n
	}
	if off >= n {
		return 0
	}
	r := n - off
	if r > lim {
		r = lim
	}
	return r
}

// Page returns the number of items ListWorkflows returns, and whether it sets
// metadata.continue (the UI enables "next page" only when it is set).
//
// The contract is what a paginated list must do: with a limit, continue is
// set exactly when items remain after this page.
//
//lean:requires live >= 0 && archived >= 0 && offset >= 0 && limit > 0
//lean:requires live < 1000000 && archived < 1000000 && offset < 1000000 && limit < 1000000
//lean:ensures  hasContinue == (offset + n < live + archived)
func Page(live, archived, offset, limit int) (n int, hasContinue bool) {
	liveItems := 0
	// workflow_server.go:238
	if live > 0 && (limit == 0 || offset < live) {
		liveItems = window(live, offset, limit)
	}
	n = liveItems
	// workflow_server.go:247-259
	if limit == 0 || offset+limit > live {
		archivedOffset := offset - live
		archivedLimit := limit
		if archivedOffset < 0 {
			archivedOffset = 0
			archivedLimit = limit - liveItems
		}
		n = n + window(archived, archivedOffset, archivedLimit)
	}
	// workflow_server.go:270-282: HasMoreWorkflows on the archive only, at
	// the combined offset Offset+Limit.
	hasMore := archived > offset+limit
	hasContinue = hasMore
	return n, hasContinue
}

// PageWitness is a counterexample to the contract of Page, proved: 7 live
// workflows, no archive (archive off), limit 5. The first page has 5 items,
// 2 items remain, and continue is not set.
//
//lean:requires live == 7 && archived == 0 && offset == 0 && limit == 5
//lean:ensures  n == 5 && !hasContinue && offset + n < live + archived
func PageWitness(live, archived, offset, limit int) (n int, hasContinue bool) {
	// the body of Page with window inline: a call would use its (failed) contract
	liveItems := 0
	if live > 0 && (limit == 0 || offset < live) {
		liveItems = live - offset
		if liveItems > limit {
			liveItems = limit
		}
	}
	n = liveItems
	if limit == 0 || offset+limit > live {
		archivedOffset := offset - live
		archivedLimit := limit
		if archivedOffset < 0 {
			archivedOffset = 0
			archivedLimit = limit - liveItems
		}
		a := 0
		if archivedOffset < archived {
			a = archived - archivedOffset
			if a > archivedLimit {
				a = archivedLimit
			}
		}
		n = n + a
	}
	hasContinue = archived > offset+limit
	return n, hasContinue
}

// PageWitnessArchive is a counterexample with the archive on: 3 live, 4
// archived, limit 5. The first page has 5 items, 2 remain, continue is not set.
//
//lean:requires live == 3 && archived == 4 && offset == 0 && limit == 5
//lean:ensures  n == 5 && !hasContinue && offset + n < live + archived
func PageWitnessArchive(live, archived, offset, limit int) (n int, hasContinue bool) {
	// the body of Page with window inline: a call would use its (failed) contract
	liveItems := 0
	if live > 0 && (limit == 0 || offset < live) {
		liveItems = live - offset
		if liveItems > limit {
			liveItems = limit
		}
	}
	n = liveItems
	if limit == 0 || offset+limit > live {
		archivedOffset := offset - live
		archivedLimit := limit
		if archivedOffset < 0 {
			archivedOffset = 0
			archivedLimit = limit - liveItems
		}
		a := 0
		if archivedOffset < archived {
			a = archived - archivedOffset
			if a > archivedLimit {
				a = archivedLimit
			}
		}
		n = n + a
	}
	hasContinue = archived > offset+limit
	return n, hasContinue
}
