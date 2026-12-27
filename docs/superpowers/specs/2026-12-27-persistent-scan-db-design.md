# Disk Inventory X — Persistent, AI-readable scan database

- **Date:** 2026-12-27
- **Status:** design — awaiting approval
- **Scope:** stop every automatic deletion of the scan SQLite database, store scan databases at a stable path an LLM/agent can query, and replace the launch-time auto-purge with a one-time startup prompt asking the user whether to clean stored scan databases.
- **Decision owner:** human partner selected **Approach A — per-scan databases in a stable folder + `latest.sqlite` link + startup prompt**.

## Intent and why

Today the scan database is scratch storage: a random per-document file at
`$TMPDIR/com.derlien.DiskInventoryX/<UUID>/scan.sqlite` (and `staging.sqlite` for refreshes) that
the app deletes on document close, scan cancel/failure, old-store replacement, refresh merge, and
24 hours after a crash (`DIXCleanupStaleTempScanDirectories` in `applicationWillFinishLaunching`).

The user wants two things:

1. The app must **never delete the scan database on its own**. It may only ask the user, once at
   app startup, whether to clean stored scan databases.
2. The scan database must live **somewhere easy for an AI agent to reach** so an LLM can run
   `sqlite3` queries against a disk scan (e.g. to explain what is filling the disk) without driving
   the GUI.

## Goals

- Scan databases (and refresh scratch) live under a stable, documented folder in Application
  Support, with a fixed `latest.sqlite` symlink that always names the most recent completed scan.
- Remove all automatic deletion paths: launch purge, document close/dealloc, scan
  cancel/failure, old-store replacement, refresh staging cleanup, scanner failure cleanup.
- At app launch, if stored scan data exists, show one dialog with the amount of data and path, and
  delete it **only** if the user clicks Clean. Default / Escape is Keep.
- Keep the existing async SQLite architecture, schema, memory bounds, and multi-document behavior
  intact; no schema change is required.
- Document the path, symlink, schema, flags and example `sqlite3` queries in `README.md` so an AI
  can use the database directly.
- Tests isolate every scan-data operation in a temporary `DIX_SCAN_DATA_DIR` so the suite never
  touches the user's real Application Support folder.

## Non-goals / anti-goals

- No in-app browser/reopen UI for past scans, no retention policy, no automatic pruning by age or
  count (explicitly forbidden).
- No MCP server, CLI wrapper or new query API — just a reachable SQLite file plus docs.
- No change to the scan schema (`DIXScanSchemaV1SQL`) or to SQLite memory behavior.
- The app must never delete anything outside its own scan-data root, and must never follow a
  symlink when cleaning.
- No new third-party dependencies.

## Constraints

- Objective-C / AppKit, macOS 12+, stock `libsqlite3`; existing XCTest suite (`DiskInventoryXTests`)
  runs headless in CI via `xcodebuild` and must keep passing.
- The app is often run from tests hosted in the app process: the startup prompt must not block or
  hang XCTest runs.
- `FileSystemDoc` can hold one live store per document; multiple documents/windows may be open at
  once, and refresh merges a staging database into the live database.
- Source files of interest: `DIXScanStore.{h,m}`, `DIXSQLiteScanner.m`, `FileSystemDoc.m`,
  `MyDocumentController.m`, `DiskInventoryXTests/*`.

## Approaches considered

1. **A — Per-scan databases in a stable folder + `latest.sqlite` link + startup prompt (chosen).**
   Each scan writes `~/Library/Application Support/com.derlien.DiskInventoryX/scans/<scan-id>/scan.sqlite`;
   after a successful scan a `latest.sqlite` symlink is atomically repointed at it. Nothing is
   deleted automatically; at startup one dialog offers Clean / Keep. Multi-window keeps working and
   no scan is ever discarded without consent.
2. **B — Single fixed `scan.sqlite` file + startup prompt.** Easiest path for an AI, but a second
   window or scan conflicts with the first and a new scan overwrites the previous DB, which is an
   implicit automatic clean. Rejected.
3. **C — Keep temp DB flow, publish a copy.** Least scanner churn, but leaves the real DB in a
   random temp directory, doubles disk usage, and creates two sources of truth. Rejected.

## Decisions

### Paths

- `DIXScanDataRootPath()` returns:
  - `$DIX_SCAN_DATA_DIR` when set and non-empty (test/automation seam), otherwise
  - `<NSApplicationSupportDirectory>/com.derlien.DiskInventoryX` (i.e.
    `~/Library/Application Support/com.derlien.DiskInventoryX`; no spaces in the folder name so
    shell/LLM use is easy).
- Scan stores live in `<root>/scans/<scan-id>/scan.sqlite`, where `<scan-id>` is
  `<yyyyMMdd-HHmmss>-<8 lowercase hex>` (local time + UUID prefix), e.g.
  `20261227-124500-a1b2c3d4`.
- `latest.sqlite` lives at `<root>/latest.sqlite` and is a **relative symlink** to
  `scans/<scan-id>/scan.sqlite` of the most recent completed scan. It is replaced atomically:
  create a temporary symlink in `<root>` and `rename()` it over `latest.sqlite`.
- `DIXCreateScanDirectoryURL(NSError **error)` creates the root and a fresh `<scan-id>` directory
  and returns its URL (replaces `DIXCreateTemporaryScanDirectoryURL`).

### Never delete automatically

Remove these automatic deletions and replace the store close calls with close-only variants:

- `MyDocumentController.m` launch call `DIXCleanupStaleTempScanDirectories(24 * 60 * 60)`.
- `FileSystemDoc.m`: cancel/failure cleanup in `readFromFile`, cleanup in refresh paths, close and
  dealloc paths, old-store replacement (`closeAndDelete...`), and refresh staging removal.
- `DIXScanStore.m`: `closeAndDeleteDatabaseWithCompletion:` /
  `closeAndDeleteDatabaseSynchronously` delete behaviour; `mergeStagingDatabaseAtURL...` trailing
  staging-file removal.
- `DIXSQLiteScanner.m`: `DIXRemoveScanDatabaseArtifacts` on cancel/failure. A cancelled/failed scan
  leaves its scan directory and partial `scan.sqlite` in place.
- `DIXScanStore` close methods become close-only (`closeWithCompletion:` /
  `closeSynchronously`, no file deletion). `latest.sqlite` is updated **only** after a successful
  initial scan (`FileSystemDoc readFromFile:`) — never on cancel/failure.

### Refresh staging scratch

Refresh still needs an empty staging database to build the new subtree before the atomic merge.
It is internal scratch, not a stored scan:

- Staging is written to `<live scan directory>/staging.sqlite` (same directory as the live
  `scan.sqlite`).
- At the start of each refresh the app removes/truncates only those staging files
  (`staging.sqlite`, `-wal`, `-shm`, `-journal`) in the live scan directory before scanning; they
  are recreated by the scanner. Nothing else is ever removed.
- After a successful merge, a failed merge, or a cancelled refresh the staging files stay on disk
  (no automatic deletion). The next refresh overwrites them; Clean at startup removes them.
- No new UUID staging directory is created per refresh.

### Startup prompt

- Called once from `MyDocumentController` at the end of `applicationWillFinishLaunching`, right
  after `DrivesPanelController` is shown and before returning. This guarantees the dialog is
  answered **before** AppKit delivers any launch-time open-document/open-file event, so Clean can
  never delete a scan directory that a freshly opened document is using. No in-use bookkeeping is
  needed.
- Only shown when stored scan data exists (`<root>/scans` has at least one entry, or legacy temp
  scan data exists). Nothing to clean → no dialog.
- `NSAlert` (app-modal) with: message "Clean stored scan databases?", informative text naming the
  path, the number of scan databases and their total size on disk, and that keeping them lets other
  tools (AI agents) read the data. Buttons: **Keep** (default, Escape/Return keeps) and **Clean**.
- Only the Clean response calls `DIXCleanScanDatabases()`.
- Skipped entirely when running under XCTest (`NSClassFromString(@"XCTestCase") != nil` or
  `XCTestConfigurationFilePath` set), so hosted tests never block on a modal alert.
- The decision logic is a small testable function with injectable confirm/clean callbacks, e.g.
  `DIXRunStartupCleanupPrompt(BOOL (^confirm)(NSUInteger count, unsigned long long bytes, NSString *root), void (^clean)(void))`,
  or equivalent; the prompt/summary helpers must be callable from tests without UI.

### Clean action and safety

`DIXCleanScanDatabases()` (called only after the user confirms Clean):

- Requires the scan-data root to exist; operates only inside it.
- Removes every entry under `<root>/scans` (directories and files; symlinks removed as links, never
  followed) and removes `<root>/latest.sqlite` if present.
- Legacy temp scan root: `DIXLegacyTempScanRootPath()` returns
  `$DIX_LEGACY_TEMP_SCAN_ROOT` when set and non-empty, otherwise
  `NSTemporaryDirectory()/com.derlien.DiskInventoryX` (old scratch from previous app versions).
  The clean action removes every per-scan UUID subdirectory inside it and the root itself if it is
  then empty; symlinks are unlinked, never followed; any non-UUID entry directly in the root is
  left alone. Tests set this env var to a sandbox so they never touch the user's real temp root.
- Returns/records a summary (removed count, bytes) for logging/tests; ignores individual remove
  errors but reports failure if the scan root itself cannot be enumerated.
- Helpers for the prompt (`DIXScanDataSummary`: count and total bytes) walk the tree stat-ing files
  only, no opening of DBs:
  - **count** = number of immediate directory entries under `<root>/scans` (each represents one
    scan, including cancelled/failed/partial ones; legacy directories are not counted);
  - **bytes** = allocated size on disk (`st_blocks * 512`, falling back to file size) of all
    regular files under `<root>/scans` (so `scan.sqlite`, `staging.sqlite` and `-wal`/`-shm`/
    `-journal` sidecars are included) plus all regular files under the legacy temp scan root;
    symlinks are not counted.

### AI usability

Add a README section "Scan database (for AI agents and scripts)":

- Absolute default path `~/Library/Application Support/com.derlien.DiskInventoryX/latest.sqlite`
  (symlink to the newest `scans/<id>/scan.sqlite`) and `DIX_SCAN_DATA_DIR` override.
- Note that scan databases persist until the user chooses Clean at startup or deletes them by
  hand.
- Schema summary: `meta` (root_path, total_files, total_folders, total_bytes, elapsed, ...),
  `nodes` (id, parent_id, name, path, kind_id, flags, logical_size, physical_size, child_count),
  `kinds`, `kind_stats`, `scan_errors`, `skipped_paths`.
- `flags` bit values: 1 = directory, 2 = package, 4 = symlink/alias, 8 = inaccessible.
- 3–4 real example queries (largest files, folder totals by top-level path, kind breakdown, scan
  errors) using `sqlite3 "$HOME/Library/Application Support/com.derlien.DiskInventoryX/latest.sqlite"`.

### Tests

- Update tests that relied on temp-root helpers and automatic cleanup
  (`DIXModelTests`, `DIXSQLiteModelTests`) to use `DIXCreateScanDirectoryURL`,
  `DIXScanStoreRootPath`, `DIXCheck...` equivalents.
- Every test sets `DIX_SCAN_DATA_DIR` and `DIX_LEGACY_TEMP_SCAN_ROOT` to fresh sandbox directories
  in `setUp` and restores/removes them in `tearDown`, so the suite never reads or writes the real
  Application Support folder or the real temp scan root.
- New/updated tests cover:
  - scan directory created under the scan root with readable `<scan-id>` name; DB path ends in
    `scans/<id>/scan.sqlite`;
  - after a successful scan, `latest.sqlite` is a symlink resolving to that scan's `scan.sqlite`
    (or latest successful scan), and it is readable with `sqlite3` through the link;
  - closing a document, cancelling a scan, a failing scan, replacing a document's store, refresh
    merge/cancel/failure all leave the scan database files in place (no deletion);
  - startup summary reports count and total bytes; prompt helper with confirm=NO leaves files,
    confirm=YES removes scans, `latest.sqlite` and legacy temp dir; nothing outside the root is
    touched (sentinel file/dir survives); symlinks inside `scans` are unlinked, not followed;
  - clean removes a pre-existing `latest.sqlite` symlink;
  - successful refresh keeps live `scan.sqlite` path, uses `<scan dir>/staging.sqlite`, and leaves
    staging files after completion;
  - `DIX_SCAN_DATA_DIR` override is honored.
- The startup prompt is not shown when no scan data exists and under XCTest.

## Left to the builder

- Exact helper names/return types, the testable split for the startup prompt, and localized alert
  wording.
- Whether the legacy `$TMPDIR/com.derlien.DiskInventoryX` cleanup lives in the same clean helper or
  a sibling function.

## Out of scope

- Browsing previous scans, reopen-from-disk UI, retention settings, MCP/CLI tooling, schema or
  scanner behavior changes beyond the path/deletion rules above.
