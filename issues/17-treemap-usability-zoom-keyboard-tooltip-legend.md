# 17: Treemap usability: zoom, keyboard, tooltip, legend

**What to build:** Improve treemap navigation and interpretation in the app layer: double-click to zoom into folders, keyboard shortcuts for zoom in/out/back, hover tooltips with full path and formatted size, a color legend tied to file kinds, and kind highlighting from the legend/kinds table.

**Blocked by:** 12 — Incremental UI updates for delete and refresh.

**Status:** ready-for-agent

- [ ] Double-clicking a folder zooms into it; single-click selects; double-clicking a file/package respects package-content behavior and zoom-in-progress guards.
- [ ] Keyboard shortcuts and menu commands keep zoom stack, status/title, and toolbar validation synchronized.
- [ ] Hovering a treemap item shows a tooltip with its full display path and formatted size; tooltip clears properly when leaving the item.
- [ ] A visible legend maps kind colors consistently with the kinds table and treemap; choosing a kind highlights matching treemap blocks and can be cleared.
- [ ] New labels/controls are accessible and keyboard reachable.
- [ ] Any new controller helper logic is covered by model tests where practical; manual smoke verifies interactions.
