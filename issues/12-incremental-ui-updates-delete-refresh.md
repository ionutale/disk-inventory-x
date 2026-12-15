# 12: Incremental UI updates for delete and refresh

**What to build:** Publish structured change descriptions for model mutations (delete, trash, insert, replace, refresh, batch changes) and update the Files outline and treemap incrementally instead of always reloading everything, preserving expansion, scroll, selection, and zoom state.

**Blocked by:** 05 — Background refresh with progress and cancel.

**Status:** ready-for-agent

- [ ] Model notifications include structured change descriptions (removed/inserted/replaced items, parent/root changes) while keeping existing notification contracts compatible.
- [ ] The Files outline updates affected rows/items without collapsing expanded nodes or resetting scroll/selection unnecessarily.
- [ ] The treemap updates correctly for affected model changes and avoids unnecessary full relayout when the visible structure is unchanged.
- [ ] Selection, zoom stack, status/title, kind statistics, and tree sizes remain consistent after single delete and refresh.
- [ ] Model tests verify change descriptions and final model state; manual smoke on a large expanded directory shows no full view reset.
