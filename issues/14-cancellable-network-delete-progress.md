# 14: Cancellable network-delete progress

**What to build:** Provide a progress-capable, cancellable recursive delete engine for destructive deletes on slow or network volumes. Local-volume Move to Trash remains the atomic system trash operation. Cancellation and partial failures report exactly what was removed and keep the model synchronized.

**Blocked by:** 13 — Multi-select bulk Move to Trash and completion UX.

**Status:** ready-for-agent

- [ ] Destructive deletion of a large directory reports progress (items/bytes/current path) and supports cancellation.
- [ ] Cancelling stops further deletion and produces a completion summary distinguishing removed, remaining, and failed items.
- [ ] The model stays synchronized for every successfully deleted item after cancellation or partial failure; remaining items stay represented and errors are reported.
- [ ] Local-volume Move to Trash still uses system trash and completion offers Reveal in Trash.
- [ ] Model tests use temporary directories to verify progress, cancellation, partial sync, and failure reporting without touching user data.
