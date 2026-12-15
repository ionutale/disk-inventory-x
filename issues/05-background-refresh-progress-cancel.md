# 05: Background refresh with progress and cancel

**What to build:** Refresh the selected folder or root folder using the same background scan engine, with progress and cancellation. The existing tree, statistics, selection, and zoom state stay intact until a refresh succeeds, then swap atomically on the main thread.

**Blocked by:** 04 — Background initial scan with progress and cancel.

**Status:** done

- [x] Refresh runs off the main thread and shows the progress sheet with cancellation; the UI remains responsive.
- [x] Cancelling leaves the existing tree, kind statistics, selection, and zoom stack unchanged.
- [x] On success, only the target subtree (or root) is replaced on the main thread; parent sizes, kind statistics, files-changed notification, selection restoration (item or nearest ancestor), and zoom stack references remain valid.
- [x] Refresh failures/cancellation clean up progress state and present errors without destroying the current view.
- [x] Model tests cover successful refresh after file additions/removals/size changes and cancellation preserving old state.

## Verification

- `testRefreshSuccessUpdatesModelAndStats` verifies target subtree replacement, files-changed notifications, parent/kind statistics updates, and preserved siblings.
- `testRefreshUpdatesSizesAndRestoresSelection` verifies size changes update root and kind-statistic totals and restore selection to the replaced item.
- `testRefreshRestoresNearestAncestorSelectionWhenSelectedItemRemoved` verifies fallback to the nearest surviving ancestor.
- `testRefreshRemapsZoomStackAndRestoresSelection` verifies zoom-stack references are remapped into the refreshed tree and selection is restored.
- `testRefreshCancellationPreservesModel` verifies cancellation leaves the tree, kind statistics, zoom stack, zoomed item and selection unchanged.
