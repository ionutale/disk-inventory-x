# 09: Lazy kind-statistic item storage

**What to build:** Stop retaining every scanned file in per-kind item sets. Kind statistics store counts and sizes eagerly, while item collections are materialized on demand for the Selection List and kind search and invalidated whenever the model mutates.

**Blocked by:** 06 — Fast directory traversal backend.

**Status:** ready-for-agent

- [ ] Initial scan/refresh does not retain a per-kind set containing every file; kind counts and sizes remain immediately available.
- [ ] Requesting items for one kind or all kinds returns an accurate snapshot collected on demand; repeated access reuses the snapshot until invalidation.
- [ ] Adding, removing, deleting, refreshing, or trashing items updates counts/sizes immediately and invalidates stale snapshots; the next lazy snapshot matches the current tree.
- [ ] Selection List and kind search still show correct items, counts, and sizes after lazy materialization and after mutations.
- [ ] Model tests assert lazy materialization, cache reuse/invalidation, and count/size consistency.
