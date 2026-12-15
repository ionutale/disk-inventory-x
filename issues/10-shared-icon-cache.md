# 10: Shared icon cache

**What to build:** Share standard icons by content kind/UTI and icon size in a bounded cache, keeping per-item icon storage only for files whose custom icon differs. Browsing large trees no longer grows memory with per-item standard icon caches.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** ready-for-agent

- [ ] Files of the same content kind and requested icon size return the same shared icon instance; different sizes return correctly sized distinct icons.
- [ ] Browsing many standard files does not allocate per-item icon dictionaries/entries.
- [ ] Files with custom icons still display their individual custom icon correctly.
- [ ] The shared cache is bounded/evicts safely and refreshes correctly when icon sizes or view settings change.
- [ ] Model tests cover shared identity, size separation, and custom-icon fallback; UI smoke verifies outline, Selection List, and info-panel icons.
