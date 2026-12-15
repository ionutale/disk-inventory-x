# 08: Scan presets and exclusions

**What to build:** Add scan presets for Home, root disk, and mounted volumes, plus user-editable exclusion patterns with safe defaults. The scanner skips excluded subtrees, reports skipped items, and persists presets/exclusions in defaults.

**Blocked by:** 07 — Scan error reporting and inaccessible-folders summary.

**Status:** done

- [x] Presets open scans of Home, root disk, and currently mounted volumes through the same background scan flow; volume presets reflect mount changes.
- [x] Exclusion patterns are stored in user defaults and can be viewed, added, and removed through the UI.
- [x] The scanner skips matching directories/subtrees and reports skipped counts/paths in the scan summary alongside error/skipped reporting.
- [x] Default exclusions cover safe noisy locations (for example Time Machine snapshots or virtual-machine stores) without hiding ordinary user folders.
- [x] Matching handles unicode paths, trailing slashes, and nested paths correctly.
- [x] Model tests cover exclusion matching, skip counts, and persistence; UI smoke verifies presets and skipped reporting.

## Verification

- `ScanSettings` persists exclusions in user defaults (including explicit empty lists), provides safe defaults (`/System/Volumes/VM`, `/private/var/vm`, `.MobileBackups`, `Backups.backupdb`), and matches absolute, tilde, relative component, wildcard, nested, trailing-slash, and NFC/NFD Unicode paths.
- `testScannerExclusionsAndSummary` verifies excluded subtrees are not descended, skipped counts/paths are reported in result and progress snapshots, and the document exposes skipped summary state.
- Presets menu is installed in the File menu and rebuilt on mount/unmount/rename notifications through the same document-scan flow. Accessibility smoke of the running app verified `Scan Presets` lists Home Folder, Root Disk, a mounted volume (AirPort Disk), and Edit Exclusions....
- Exclusions can be viewed/edited/reset through the Preferences window and File > Scan Presets > Edit Exclusions... alert, with localized labels and accessibility help.
