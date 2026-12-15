# 19: View-based outline and tables

**What to build:** Convert the Files outline, kinds table, and Selection List table to view-based reusable cells, preserving sorting, drag-and-drop, context menus, tooltips, icon/text/size rendering, multi-selection, and preferences while improving scrolling/update performance.

**Blocked by:** 11 — Async debounced search; 12 — Incremental UI updates for delete and refresh; 15 — Quick actions, recent locations, and cached Open With.

**Status:** ready-for-agent

- [ ] All three views use view-based reusable cells rather than cell-based drawing cells; images, text, sizes, and alignment render correctly including dark mode and Retina.
- [ ] Sorting, drag-and-drop, context menus, multi-selection, keyboard navigation, package toggling, and small-font preferences still work.
- [ ] Scrolling large selection lists and deeply expanded outlines stays smooth and avoids per-row retained allocations.
- [ ] Incremental model updates from ticket 12 still update rows correctly in the view-based outline.
- [ ] Manual smoke covers each view; build and model tests pass.
