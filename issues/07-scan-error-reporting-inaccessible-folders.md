# 07: Scan error reporting and inaccessible-folder summary

**What to build:** Surface unreadable folders and scan errors instead of silently showing them as zero-byte folders. The scan result exposes structured error entries and an inaccessible state per affected item, and the UI shows a summary/warning with details.

**Blocked by:** 06 — Fast directory traversal backend.

**Status:** done

- [x] An unreadable folder (permission denied) is recorded with its path and reason, and is distinguishable from a genuinely empty folder.
- [x] The document exposes an error summary (count, entries, skipped folders) and notifies observers when it changes.
- [x] The UI displays an accessible warning/banner or summary for inaccessible folders and scan errors, with a way to inspect affected paths.
- [x] Readable sibling folders still scan normally; the scan completes rather than failing the whole document.
- [x] Cancellation/failure cleanup remains correct and the old known bug of inaccessible folders silently showing zero size is resolved.
- [x] Model tests cover error collection and summary state using temporary unreadable folders.

## Verification

- `testUnreadableFolderErrorsAndSummary` verifies an unreadable directory is recorded with path and reason, marked inaccessible on its `FSItem`, does not abort sibling scanning, updates the document's error summary and `ScanErrorsChangedNotification`, and appears in progress error counts.
- `FilesOutlineViewController` labels inaccessible items; `MainWindowController` shows an accessible titlebar scan-issues button (`accessibilityLabel`/`accessibilityHelp`) that opens a sheet listing error paths/reasons and skipped paths.
- Cancellation cleanup remains covered by `testDirectoryScannerCancellation` and `testInitialScanCancellationLeavesDocumentEmpty`.
