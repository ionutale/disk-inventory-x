# 04: Background initial scan with progress and cancel

**What to build:** Run the initial folder scan off the main thread in a cancellable scan engine that reports rich, throttled progress and adopts finished results atomically on the main thread. The loading sheet shows phase, current path, file/folder counts, bytes processed, elapsed time, and cancellation; cancelling discards partial work.

**Blocked by:** 01 — Model test seam and CI test gate.

**Status:** ready-for-agent

- [ ] Scanning a large folder keeps the main thread and UI responsive; the window does not freeze or manually pump the run loop for scan work.
- [ ] Progress reports include phase, current path, file count, folder count, bytes processed, elapsed time, skipped/error count, and a cancellation request hook; updates are throttled and counts are monotonic.
- [ ] Cancelling stops the scan promptly, leaves no document/tree adopted, dismisses/cleans up the progress sheet, and reports cancellation cleanly.
- [ ] The scanner builds the detached tree/statistics off-main and the document swaps to the completed result on the main thread without UI calls from background threads.
- [ ] Model tests cover progress event ordering/terminal completion and cancellation using temporary fixtures.
- [ ] The loading progress UI shows the new fields and a working Cancel button; failures clean up state and present an error.
