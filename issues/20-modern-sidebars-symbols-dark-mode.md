# 20: Modern sidebars, SF Symbols, dark mode, and Retina assets

**What to build:** Modernize the main window chrome: replace drawers with a modern sidebar/split layout for kinds and Selection List, use SF Symbols/template toolbar icons, adopt semantic colors and proper dark-mode support, and update high-resolution assets.

**Blocked by:** 19 — View-based outline and tables.

**Status:** ready-for-agent

- [ ] Kinds and Selection List panels live in a modern collapsible sidebar/split layout with saved sizes/visibility; menu and toolbar toggles still work.
- [ ] Toolbar uses SF Symbols/template images (or updated Retina assets) with no blank/missing items; toolbar customization/validation still works.
- [ ] The interface adapts correctly to light and dark appearance using semantic colors; text, grids, cushions, legend, and selection highlights remain readable.
- [ ] App icon/panel assets render sharply on Retina displays; no stale bitmap-era assets are used where updated ones are expected.
- [ ] Manual smoke verifies both appearances, resizing, panel toggles, and toolbar behavior; build/tests pass.
