# 05: Background refresh with progress and cancel

**What to build:** Refresh the selected folder or root folder using the same background scan engine, with progress and cancellation. The existing tree, statistics, selection, and zoom state stay intact until a refresh succeeds, then swap atomically on the main thread.

**Blocked by:** 04 — Background initial scan with progress and cancel.

**Status:** ready-for-agent

- [ ] Refresh runs off the main thread and shows the progress sheet with cancellation; the UI remains responsive.
- [ ] Cancelling leaves the existing tree, kind statistics, selection, and zoom stack unchanged.
- [ ] On success, only the target subtree (or root) is replaced on the main thread; parent sizes, kind statistics, files-changed notification, selection restoration (item or nearest ancestor), and zoom stack references remain valid.
- [ ] Refresh failures/cancellation clean up progress state and present errors without destroying the current view.
- [ ] Model tests cover successful refresh after file additions/removals/size changes and cancellation preserving old state.
