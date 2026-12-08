# The workflow list does not set `continue` when live workflows remain after the page

## Component

Argo Server, `ListWorkflows` (the Workflows page of the UI, and `argo list --chunk-size` through the server).

- `server/workflow/workflow_server.go:273`: when `showRemainingItemCount` is false (the default; the UI and the CLI do not set it), the server calls `s.wfArchive.HasMoreWorkflows(ctx, options)` to decide if more items exist.
- `persist/sqldb/workflow_archive.go:502`: `HasMoreWorkflows` looks for one archive row at index `Offset + Limit`. It examines only the archive. It uses the combined offset (live list plus archive) as an offset in the archive.
- `persist/sqldb/null_workflow_archive.go:34`: with the archive off, `HasMoreWorkflows` always returns false.
- `server/workflow/workflow_server.go:285`: `metadata.continue` is set only when `remainCount > 0`.
- `ui/src/workflows/components/workflows-list/workflows-list.tsx:196` and `ui/src/shared/components/pagination-panel.tsx:13`: the UI disables "Next page" when `metadata.continue` is empty.

## Contract that fails

`Page` in `~/argo-fv/lean/paging/paging.go`, a model of the page arithmetic of `ListWorkflows`:

```go
//lean:requires live >= 0 && archived >= 0 && offset >= 0 && limit > 0
//lean:ensures  hasContinue == (offset + n < live + archived)
```

With a limit, `continue` must be set when, and only when, items remain after this page. go2lean cannot prove it. These two witnesses, with the same body, are proved:

```go
//lean:requires live == 7 && archived == 0 && offset == 0 && limit == 5
//lean:ensures  n == 5 && !hasContinue && offset + n < live + archived

//lean:requires live == 3 && archived == 4 && offset == 0 && limit == 5
//lean:ensures  n == 5 && !hasContinue && offset + n < live + archived
```

## Failing input

| Live | Archived | Limit | Observed | Expected |
|---|---|---|---|---|
| 7 | 0 (archive off) | 5 | page 1: 5 items, `continue=""` | `continue="5"` |
| 3 | 4 | 5 | page 1: 5 items, `continue=""` | `continue="5"` |
| 12 | 3 | 5 | page 1: 5 items, `continue=""` | `continue="5"` |

The general condition: `continue` is missing when `archived <= offset + limit < live + archived`.

## How a user gets it

1. Open the Workflows page. Set "results per page" to a number that is less than the number of workflows.
2. The archive is off, or the archive has fewer workflows than `offset + limit`.
3. "Next page" is disabled. The user cannot see the remaining workflows.

`argo list --chunk-size N` through Argo Server stops after the first chunk for the same reason (`cmd/argo/commands/list.go:175`).

## Impact

Users cannot get to the workflows after the first page. The archive-off case is reported in #15639. This analysis shows that the bug is wider: it also occurs with the archive on, when the archive has fewer rows than `offset + limit`. #15639 says that the bug "disappears" with the archive on. That is true only when the archive has more than `offset + limit` rows.

## Why the tests do not find it

`server/workflow/workflow_server_test.go:636` and `:639` mock `HasMoreWorkflows` to return false, and no test sets a limit that is less than the number of live workflows. The mocks do not have the SQL meaning of the offset.

## How to reproduce

- go2lean model: `~/argo-fv/lean/paging/paging.go`.
  ```sh
  export PATH="$HOME/.elan/bin:$PATH"
  cd ~/argo-fv/lean && ~/argo-fv/bin/go2lean check -root Verify ./paging
  ```
  Result: `paging.go:42: Page: the proof of its contract failed`. `PageWitness` and `PageWitnessArchive` are proved.
- Go test on the real server code: `/tmp/argo-fv-confirm/paging_fv_test.go`. It uses the real `NewServer`, the real SQLite live store, and an archive with the SQL semantics of `workflow_archive.go` over a slice. Go puts it into the package with an overlay, so the repository does not change:
  ```sh
  cd ~/argo-workflows
  go test -overlay /tmp/argo-fv-confirm/overlay.json -run TestFVPaging -v ./server/workflow/
  ```
  Output:
  ```
  live=7 archived=0 page 1: 5 items, continue=""
  live=7 archived=0: paging with limit 5 reached 5 of 7 workflows
  live=3 archived=4 page 1: 5 items, continue=""
  live=3 archived=4: paging with limit 5 reached 5 of 7 workflows
  live=12 archived=3 page 1: 5 items, continue=""
  live=12 archived=3: paging with limit 5 reached 5 of 15 workflows
  ```

## Confidence

High. The real code fails in the Go test. The archive-off case agrees with the user report in #15639.
