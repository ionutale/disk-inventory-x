# 07: Scan error reporting and inaccessible-folder summary

**What to build:** Surface unreadable folders and scan errors instead of silently showing them as zero-byte folders. The scan result exposes structured error entries and an inaccessible state per affected item, and the UI shows a summary/warning with details.

**Blocked by:** 06 — Fast directory traversal backend.

**Status:** ready-for-agent

- [ ] An unreadable folder (permission denied) is recorded with its path and reason, and is distinguishable from a genuinely empty folder.
- [ ] The document exposes an error summary (count, entries, skipped folders) and notifies observers when it changes.
- [ ] The UI displays an accessible warning/banner or summary for inaccessible folders and scan errors, with a way to inspect affected paths.
- [ ] Readable sibling folders still scan normally; the scan completes rather than failing the whole document.
- [ ] Cancellation/failure cleanup remains correct and the old known bug of inaccessible folders silently showing zero size is resolved.
- [ ] Model tests cover error collection and summary state using temporary unreadable folders.
