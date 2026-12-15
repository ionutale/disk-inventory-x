# 11: Async debounced search

**What to build:** Make Selection List search responsive: debounce input, build the required index and run filtering off the main thread, cancel superseded work, show a busy/progress state, and deliver only the latest query's results on the main thread.

**Blocked by:** 09 — Lazy kind-statistic item storage.

**Status:** ready-for-agent

- [ ] Typing in the search field stays smooth; input is debounced and search/index work runs off the main thread.
- [ ] Only the newest query's results are applied; stale results from earlier keystrokes are discarded.
- [ ] Name, path, kind, and all-scope searches preserve existing case-insensitive substring semantics and return correct results.
- [ ] A busy/progress state is shown for long index builds/searches; clearing or cancelling returns to the default list and stops pending work.
- [ ] Search works correctly after lazy kind-stat snapshots are materialized/invalidated and after model mutations.
- [ ] Model/index tests cover query results and cancellation/superseded-query semantics; manual smoke verifies responsive typing.
