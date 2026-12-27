# Persistent, AI-readable scan database — implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Disk Inventory X keeps scan SQLite databases at a stable path (`~/Library/Application Support/com.derlien.DiskInventoryX/scans/<id>/scan.sqlite` with a `latest.sqlite` link), never deletes them automatically, and asks once at startup whether to clean them.

**Architecture:** Replace the temporary per-document scan-root helpers in `DIXScanStore.{h,m}` with Application Support scan-root helpers (env-overridable for tests), add summary/clean/prompt-decision helpers, strip every automatic deletion from the scanner, store and document lifecycle, and wire a single `NSAlert` at the end of `applicationWillFinishLaunching`.

**Tech Stack:** Objective-C (manual MRR), AppKit, `libsqlite3`, XCTest via `xcodebuild` (scheme `Disk Inventory X`, test target `DiskInventoryXTests`).

**Spec:** `docs/superpowers/specs/2026-12-27-persistent-scan-db-design.md`

## Global Constraints

- Paths (verbatim from spec):
  - `DIX_SCAN_DATA_DIR` env override, else `NSApplicationSupportDirectory/com.derlien.DiskInventoryX`.
  - Scan directories: `<root>/scans/<yyyyMMdd-HHmmss>-<8 lowercase hex>/scan.sqlite`.
  - Latest link: `<root>/latest.sqlite`, relative symlink to `scans/<id>/scan.sqlite`, replaced atomically.
  - Staging scratch: `<live scan dir>/staging.sqlite` (+ `-wal`, `-shm`, `-journal`), reset only at the start of a refresh.
  - Legacy temp root: `DIX_LEGACY_TEMP_SCAN_ROOT` env override, else `NSTemporaryDirectory()/com.derlien.DiskInventoryX`.
- Never delete scan data outside the startup Clean action; never follow symlinks when cleaning.
- Startup prompt runs at the end of `applicationWillFinishLaunching` (after `DrivesPanelController` shows), is skipped when `DIXIsRunningUnderXCTest()` is true, defaults to Keep, and calls `DIXCleanScanDatabases()` only on Clean.
- No new source files (keep everything in existing files to avoid `project.pbxproj` edits); no new dependencies; no schema change.
- Tests must sandbox `DIX_SCAN_DATA_DIR` and `DIX_LEGACY_TEMP_SCAN_ROOT` in every XCTest class touching scans.
- Build/test commands:
  - `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -derivedDataPath build/DerivedData build`
  - `... -only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`
  - `... -only-testing:DiskInventoryXTests/DIXModelTests test`

## Review Focus

- Scan cancelled or failed before/after opening SQLite → its directory/partial files remain and `latest.sqlite` is untouched; test in Task 3.
- Two scans in a row / refresh in progress → `latest.sqlite` atomically switches to the newest successful scan and never dangles; test in Tasks 1 and 4.
- Clean with symlinks inside `scans/` or the legacy root → link removed, target outside root survives; test in Task 2.
- Test process with real user `~/Library/Application Support` and `$TMPDIR` → every test sets both env seams, nothing leaks outside the sandbox; test in Tasks 1 and 4.
- Refresh twice in a row → the first refresh's `staging.sqlite` is reset/recreated (no CREATE TABLE collision) and left after merge; test in Task 4.

---

### Task 1: Scan-data path helpers and `latest.sqlite` link

**Files:**
- Modify: `DIXScanStore.h`, `DIXScanStore.m`
- Modify: `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Produces (C functions in `DIXScanStore.h`):
  - `NSString *DIXScanDataRootPath(void)`; `NSString *DIXScanStoreRootPath(void)`; `NSString *DIXLegacyTempScanRootPath(void)`
  - `NSURL *DIXLatestScanDatabaseURL(void)`
  - `NSURL *DIXCreateScanDirectoryURL(NSError **error)`
  - `void DIXUpdateLatestScanDatabaseLink(NSURL *databaseURL)`
  - `NSURL *DIXStagingDatabaseURLForScanDatabaseURL(NSURL *liveDatabaseURL)`
  - `void DIXResetScratchDatabaseAtURL(NSURL *stagingURL)`
- Removes: `DIXTempScanRootPath`, `DIXCreateTemporaryScanDirectoryURL`, `DIXRemoveTempScanDirectory`, `DIXCleanupStaleTempScanDirectories`, plus file-static `DIXRemoveScanDatabaseFilesInTempRoot` / `DIXPathIsInsideTempScanRoot` / `DIXPathIsDedicatedTempScanDirectory`.
- Test seam: `DIXSQLiteModelTests` gains `_sandboxRoot`; `setUp` creates it and sets both env vars (`support`, `legacy` subdirs) with `setenv(..., 1)`; `tearDown` removes the sandbox and `unsetenv`s both. `newDatabaseURL` uses `DIXCreateScanDirectoryURL(&error)` + `scan.sqlite`; drop `_tempScanDirs` bookkeeping (sandbox removal replaces it).

- [ ] **Step 1: Add sandbox setUp/tearDown + failing helper tests to `DiskInventoryXTests/DIXSQLiteModelTests.m`**

```objc
- (void)testScanDataPathsHonorEnvOverrides
{
    XCTAssertEqualObjects(DIXScanDataRootPath(), _sandboxSupportPath);
    XCTAssertEqualObjects(DIXScanStoreRootPath(), [_sandboxSupportPath stringByAppendingPathComponent: @"scans"]);
    XCTAssertEqualObjects(DIXLegacyTempScanRootPath(), _sandboxLegacyPath);
    XCTAssertEqualObjects([[DIXLatestScanDatabaseURL() path] stringByStandardizingPath],
                          [[_sandboxSupportPath stringByAppendingPathComponent: @"latest.sqlite"] stringByStandardizingPath]);
}

- (void)testCreateScanDirectoryUsesReadableIDUnderScansRoot
{
    NSError *error = nil;
    NSURL *a = DIXCreateScanDirectoryURL(&error);
    NSURL *b = DIXCreateScanDirectoryURL(&error);
    XCTAssertNotNil(a); XCTAssertNil(error);
    XCTAssertEqualObjects([[a path] stringByDeletingLastPathComponent], DIXScanStoreRootPath());
    XCTAssertNotEqualObjects([a path], [b path]);
    NSString *name = [a lastPathComponent];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern: @"^[0-9]{8}-[0-9]{6}-[0-9a-f]{8}$" options: 0 error: NULL];
    XCTAssertEqual([re numberOfMatchesInString: name options: 0 range: NSMakeRange(0, [name length])], 1u);
    BOOL isDir = NO;
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [a path] isDirectory: &isDir] && isDir);
}

- (void)testUpdateLatestScanDatabaseLinkIsRelativeAndRepoints
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db1 path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db1);
    NSString *link = [DIXLatestScanDatabaseURL() path];
    NSDictionary *attrs = [fm attributesOfItemAtPath: link error: NULL];
    XCTAssertEqualObjects([attrs fileType], NSFileTypeSymbolicLink);
    XCTAssertEqualObjects([fm destinationOfSymbolicLinkAtPath: link error: NULL],
                          [NSString stringWithFormat: @"scans/%@/scan.sqlite", [d1 lastPathComponent]]);
    NSURL *d2 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db2 = [d2 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db2 path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db2);
    XCTAssertEqualObjects([fm destinationOfSymbolicLinkAtPath: link error: NULL],
                          [NSString stringWithFormat: @"scans/%@/scan.sqlite", [d2 lastPathComponent]]);
    NSArray *rootEntries = [[fm contentsOfDirectoryAtPath: DIXScanDataRootPath() error: NULL] sortedArrayUsingSelector: @selector(compare:)];
    XCTAssertEqualObjects(rootEntries, (@[ @"latest.sqlite", @"scans" ]));
}

- (void)testStagingScratchHelpersTouchOnlyStagingFiles
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir = DIXCreateScanDirectoryURL(NULL);
    NSURL *live = [dir URLByAppendingPathComponent: @"scan.sqlite"];
    NSURL *staging = DIXStagingDatabaseURLForScanDatabaseURL(live);
    XCTAssertEqualObjects([staging path], [[dir path] stringByAppendingPathComponent: @"staging.sqlite"]);
    for (NSString *suffix in @[ @"", @"-wal", @"-shm", @"-journal" ])
        XCTAssertTrue(DIXTestWriteFile([[staging path] stringByAppendingString: suffix], [@"s" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue(DIXTestWriteFile([live path], [@"l" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXResetScratchDatabaseAtURL(staging);
    XCTAssertTrue([fm fileExistsAtPath: [live path]]);
    for (NSString *suffix in @[ @"", @"-wal", @"-shm", @"-journal" ])
        XCTAssertFalse([fm fileExistsAtPath: [[staging path] stringByAppendingString: suffix]]);
    // Outside the scans root: no-op.
    NSString *outside = [_fixtureRoot stringByAppendingPathComponent: @"staging.sqlite"];
    XCTAssertTrue(DIXTestWriteFile(outside, [@"o" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXResetScratchDatabaseAtURL([NSURL fileURLWithPath: outside]);
    XCTAssertTrue([fm fileExistsAtPath: outside]);
}
```

- [ ] **Step 2: Run tests and see them fail**

Run: `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -derivedDataPath build/DerivedData -only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`
Expected: compile errors for missing helpers plus failures on the old temp-root tests.

- [ ] **Step 3: Implement the helpers in `DIXScanStore.{h,m}`**

- `DIXScanDataRootPath`: `getenv("DIX_SCAN_DATA_DIR")` if non-empty, else `[[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject] stringByAppendingPathComponent: @"com.derlien.DiskInventoryX"]`, standardized.
- `DIXScanStoreRootPath`: `<data root>/scans`.
- `DIXLegacyTempScanRootPath`: `getenv("DIX_LEGACY_TEMP_SCAN_ROOT")` if non-empty, else `NSTemporaryDirectory()/com.derlien.DiskInventoryX`, standardized.
- `DIXCreateScanDirectoryURL`: create data root + scans root with intermediate dirs; name = `yyyyMMdd-HHmmss` (local time, `en_US_POSIX`) + `-` + first 8 lowercase hex chars of a fresh `NSUUID`; create directory; return `[NSURL fileURLWithPath:... isDirectory:YES]`.
- `DIXUpdateLatestScanDatabaseLink`: require `databaseURL` inside `DIXScanStoreRootPath()` (`hasPrefix:` on standardized path + `/`); compute relative target `scans/<dir>/<file>` (use last two path components under root); `symlink([target fileSystemRepresentation], [tempLink fileSystemRepresentation])` to `<root>/.latest.<uuid>` then `rename()` over `<root>/latest.sqlite`; `unlink` temp link on failure.
- `DIXStagingDatabaseURLForScanDatabaseURL`: sibling `staging.sqlite`.
- `DIXResetScratchDatabaseAtURL`: only operate when parent directory is a direct child of `DIXScanStoreRootPath()`; remove `<path>` and `-wal`, `-shm`, `-journal` regular files if present; leave everything else.
- Delete the old temp-root helpers and update `DIXScanStore.h` comments.

- [ ] **Step 4: Re-run `DIXSQLiteModelTests`**

Expected: new helper tests pass; only tests still using removed temp helpers / delete-on-close fail (fixed in Task 3). Fix references so the target compiles: replace `DIXCreateTemporaryScanDirectoryURL` → `DIXCreateScanDirectoryURL`, `DIXTempScanRootPath()` → `DIXScanStoreRootPath()`, drop `DIXRemoveTempScanDirectory` calls (sandbox `tearDown` removes directories).

- [ ] **Step 5: Commit**

```bash
git add DIXScanStore.h DIXScanStore.m DiskInventoryXTests/DIXSQLiteModelTests.m
git commit -m "feat: store scan databases under Application Support with a latest.sqlite link"
```

---

### Task 2: Summary, Clean and startup-prompt decision helpers

**Files:**
- Modify: `DIXScanStore.h`, `DIXScanStore.m`
- Modify: `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Produces:
  - `typedef struct { NSUInteger scanCount; unsigned long long totalBytes; } DIXScanDataSummary;`
  - `DIXScanDataSummary DIXSummarizeScanData(void)`
  - `void DIXCleanScanDatabases(void)`
  - `BOOL DIXIsRunningUnderXCTest(void)`
  - `BOOL DIXHandleStartupCleanupPrompt(BOOL (^confirm)(DIXScanDataSummary summary, NSString *root), void (^clean)(void))` — returns YES when `confirm` was called; calls `confirm` only when `scanCount > 0 || totalBytes > 0`; calls `clean` only when `confirm` returns YES.
- Consumes: Task 1 helpers.

- [ ] **Step 1: Write failing tests**

```objc
- (void)testSummarizeScanDataCountsScanDirectoriesAndAllocatedBytes
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *d2 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    NSURL *staging2 = [d2 URLByAppendingPathComponent: @"staging.sqlite"];
    NSData *big = [NSMutableData dataWithLength: 200 * 1024];
    XCTAssertTrue([big writeToFile: [db1 path] atomically: NO]);
    XCTAssertTrue([big writeToFile: [staging2 path] atomically: NO]);
    NSString *uuid = [[NSUUID UUID] UUIDString];
    NSString *legacyDir = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: uuid];
    XCTAssertTrue([fm createDirectoryAtPath: legacyDir withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue([big writeToFile: [legacyDir stringByAppendingPathComponent: @"scan.sqlite"] atomically: NO]);
    NSString *stray = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: @"stray.txt"];
    XCTAssertTrue(DIXTestWriteFile(stray, [@"stray" dataUsingEncoding: NSUTF8StringEncoding]));
    // Symlink to a file outside the root must not contribute bytes.
    NSString *outsideBig = [_fixtureRoot stringByAppendingPathComponent: @"outside-big.bin"];
    XCTAssertTrue([big writeToFile: outsideBig atomically: NO]);
    XCTAssertTrue([fm createSymbolicLinkAtPath: [[d1 path] stringByAppendingPathComponent: @"link-out"]
                            withDestinationPath: outsideBig error: NULL]);

    DIXScanDataSummary s = DIXSummarizeScanData();
    XCTAssertEqual(s.scanCount, 2u);
    // 200 KB in each scan dir + 200 KB in legacy; allocated size on APFS may be
    // slightly larger; must include all three regular files and no symlink target.
    XCTAssertGreaterThanOrEqual(s.totalBytes, 3ULL * 200ULL * 1024ULL);
    XCTAssertLessThan(s.totalBytes, 4ULL * 1024ULL * 1024ULL);
}

- (void)testCleanScanDatabasesRemovesOnlyAppOwnedScanData
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *d1 = DIXCreateScanDirectoryURL(NULL);
    NSURL *db1 = [d1 URLByAppendingPathComponent: @"scan.sqlite"];
    XCTAssertTrue(DIXTestWriteFile([db1 path], [@"db" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXUpdateLatestScanDatabaseLink(db1);
    NSString *sentinel = [_fixtureRoot stringByAppendingPathComponent: @"sentinel.txt"];
    XCTAssertTrue(DIXTestWriteFile(sentinel, [@"keep" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue([fm createSymbolicLinkAtPath: [[d1 path] stringByAppendingPathComponent: @"link-out"]
                            withDestinationPath: sentinel error: NULL]);
    NSString *legacyUUID = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: [[NSUUID UUID] UUIDString]];
    XCTAssertTrue([fm createDirectoryAtPath: legacyUUID withIntermediateDirectories: YES attributes: nil error: NULL]);
    XCTAssertTrue(DIXTestWriteFile([legacyUUID stringByAppendingPathComponent: @"scan.sqlite"], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    NSString *legacyStray = [DIXLegacyTempScanRootPath() stringByAppendingPathComponent: @"stray.txt"];
    XCTAssertTrue(DIXTestWriteFile(legacyStray, [@"stray" dataUsingEncoding: NSUTF8StringEncoding]));

    DIXCleanScanDatabases();

    XCTAssertFalse([fm fileExistsAtPath: [DIXLatestScanDatabaseURL() path]]);
    NSArray *scanEntries = [fm contentsOfDirectoryAtPath: DIXScanStoreRootPath() error: NULL];
    XCTAssertEqual([scanEntries count], 0u);
    XCTAssertFalse([fm fileExistsAtPath: legacyUUID]);
    XCTAssertTrue([fm fileExistsAtPath: sentinel]);
    XCTAssertTrue([fm fileExistsAtPath: legacyStray]);
    DIXScanDataSummary s = DIXSummarizeScanData();
    XCTAssertEqual(s.scanCount, 0u);
    XCTAssertEqual(s.totalBytes, 0ULL);
}

- (void)testStartupPromptHelperHonorsConfirmation
{
    XCTAssertTrue(DIXIsRunningUnderXCTest());
    __block NSUInteger confirms = 0, cleans = 0;
    XCTAssertFalse(DIXHandleStartupCleanupPrompt(^BOOL(DIXScanDataSummary s, NSString *root) { confirms++; return YES; },
                                                 ^{ cleans++; }));
    XCTAssertEqual(confirms, 0u);
    XCTAssertEqual(cleans, 0u);

    NSURL *d = DIXCreateScanDirectoryURL(NULL);
    XCTAssertTrue(DIXTestWriteFile([[d URLByAppendingPathComponent: @"scan.sqlite"] path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    XCTAssertTrue(DIXHandleStartupCleanupPrompt(^BOOL(DIXScanDataSummary s, NSString *root) {
        XCTAssertEqual(s.scanCount, 1u);
        XCTAssertGreaterThan(s.totalBytes, 0ULL);
        XCTAssertEqualObjects(root, DIXScanDataRootPath());
        confirms++;
        return NO;
    }, ^{ cleans++; }));
    XCTAssertEqual(confirms, 1u);
    XCTAssertEqual(cleans, 0u);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath: [d path]]);

    __block NSUInteger cleans2 = 0;
    XCTAssertTrue(DIXHandleStartupCleanupPrompt(^BOOL(DIXScanDataSummary s, NSString *root) { return YES; },
                                                 ^{ cleans2++; DIXCleanScanDatabases(); }));
    XCTAssertEqual(cleans2, 1u);
    XCTAssertEqual(DIXSummarizeScanData().scanCount, 0u);
}
```

- [ ] **Step 2: Run tests, see missing symbols**

- [ ] **Step 3: Implement in `DIXScanStore.{h,m}`**

- `DIXIsRunningUnderXCTest`: `getenv("XCTestConfigurationFilePath") != NULL || NSClassFromString(@"XCTestCase") != nil`.
- Summary: enumerators must use `lstat` (`#include <sys/stat.h>`): `scanCount` counts immediate directory entries under `DIXScanStoreRootPath()` (use `lstat` `S_ISDIR`, not following symlinks); bytes = for every regular file (`S_ISREG`) recursively under the scans root and under the legacy root, add `st_blksize`-independent `st_blocks * 512` (fall back to `st_size` if 0); skip symlinks and non-regular files; missing roots count as zero.
- `DIXCleanScanDatabases`: remove every child of scans root via `NSFileManager removeItemAtPath:` (removes symlink itself), skip if scans root missing; remove `latest.sqlite` link/file if present; in legacy root remove only entries whose name parses via `[[NSUUID alloc] initWithUUIDString:]` (removeItemAtPath, no recursion into symlink targets), then `rmdir` legacy root when empty; leave all other legacy entries and anything outside these roots untouched.
- `DIXHandleStartupCleanupPrompt`: compute summary; if `scanCount == 0 && totalBytes == 0` return NO; call `confirm(summary, DIXScanDataRootPath())`; if YES call `clean()`; return YES.

- [ ] **Step 4: Re-run `DIXSQLiteModelTests`** (new tests pass; old cleanup tests still to be fixed in Task 3).

- [ ] **Step 5: Commit**

```bash
git add DIXScanStore.h DIXScanStore.m DiskInventoryXTests/DIXSQLiteModelTests.m
git commit -m "feat: add scan-data summary, clean and startup prompt decision helpers"
```

---

### Task 3: Scanner and store never delete scan files

**Files:**
- Modify: `DIXSQLiteScanner.m`, `DIXScanStore.h`, `DIXScanStore.m`
- Modify: `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Consumes: Task 1 helpers.
- Produces: `- (void)closeSynchronously` on `DIXScanStore` replacing `closeAndDeleteDatabaseSynchronously`; `closeWithCompletion:` becomes the only async close (remove `closeAndDeleteDatabaseWithCompletion:`); `DIXSQLiteScanner` leaves its database files on cancel/failure.

- [ ] **Step 1: Update tests first**

- Replace every `closeAndDeleteDatabaseWithCompletion:` with `closeWithCompletion:`; `DIXTestCloseAfterToken` calls `closeWithCompletion:`.
- `closeStore:deleteDatabase:` → `closeStore:` (always `closeWithCompletion:`); drop `deleteDatabase:` arguments from all call sites.
- Rewrite `testScannerDatabaseCleanupOnCancelAndFailure` → `testScannerLeavesDatabaseFilesOnCancelAndFailure`: after `requestCancel` + scan, assert `cancelResult.cancelled`, scan dir still exists; after the blocked-DB failure, assert `failResult.failed` and `failDir` + `blocked.sqlite` directory still exist.
- Rewrite `testStoreTempCleanupAndInterruptedQuery` → `testStoreCloseKeepsDatabaseAndClosedBehavior`: after `closeStore:`, assert `databaseURL` and its directory still exist; closed-query error `DIXScanStoreErrorClosed`; separate stores on outside paths keep files; remove shared-prefix cleanup cases (no longer applicable).
- `testStoreStagingMergeFailureRollsBackAndCleansStaging` → `...AndKeepsStagingFiles`: after failed merge, `badStagingURL` and `staging` dir still exist; live rows rolled back unchanged.
- In the pending-close test, replace the two `XCTAssertFalse(fileExistsAtPath: pendingURL/pendingDir)` / inflight assertions with `XCTAssertTrue(...)`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `xcodebuild ... -only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`
Expected: failures showing files were removed.

- [ ] **Step 3: Implement**

- `DIXSQLiteScanner.m`: delete `DIXRemoveScanDatabaseArtifacts` and its call in the failure/cancel branch (around line 1576). Leave DB/sidecars untouched.
- `DIXScanStore.m`:
  - Replace `closeAndDelete:completion:` with `closeWithCompletion:` that only cancels/finalizes/closes the connection and delivers the completion on main; add `closeSynchronously` with the same close-only body (no file removal); remove `DIXRemoveScanDatabaseFilesInTempRoot` usages in merges (around line 4039) and closes.
  - Delete `closeAndDeleteDatabaseWithCompletion:` / `closeAndDeleteDatabaseSynchronously` declarations and the temp-root deletion helper.
- `DIXScanStore.h`: update doc comments (close never deletes files).

- [ ] **Step 4: Re-run `DIXSQLiteModelTests`** — all green.

- [ ] **Step 5: Commit**

```bash
git add DIXSQLiteScanner.m DIXScanStore.h DIXScanStore.m DiskInventoryXTests/DIXSQLiteModelTests.m
git commit -m "fix: never delete scan databases from scanner or store close paths"
```

---

### Task 4: FileSystemDoc persistent scan dirs, staging scratch and latest link

**Files:**
- Modify: `FileSystemDoc.m`
- Modify: `DiskInventoryXTests/DIXModelTests.m`, `DiskInventoryXTests/DIXSQLiteModelTests.m` (only if shared helpers needed)

**Interfaces:**
- Consumes: `DIXCreateScanDirectoryURL`, `DIXUpdateLatestScanDatabaseLink`, `DIXStagingDatabaseURLForScanDatabaseURL`, `DIXResetScratchDatabaseAtURL`, `closeWithCompletion:`, `closeSynchronously`.
- Produces: documents keep their DB on close/cancel/failure/replacement; successful initial scans update `latest.sqlite`; refresh uses `<live scan dir>/staging.sqlite`.

- [ ] **Step 1: Add sandbox env to `DIXModelTests` and update helpers/tests**

- `setUp`: create sandbox root; `setenv` `DIX_SCAN_DATA_DIR`/`DIX_LEGACY_TEMP_SCAN_ROOT`; `tearDown`: remove sandbox, `unsetenv` both. `tempScanDirectoryNames` lists `DIXScanStoreRootPath()` entries (local helper only; remove temp-root naming from comments).
- Rewrite `testDocumentInitialScanCancellationLeavesEmptyAndCleansDB` → `...KeepsDB`: assert cancelled behavior unchanged and that the number of entries under `DIXScanStoreRootPath()` increased by 1 and the new directory contains files (scan artifacts) after cancel.
- Refresh-cancel assertions in both refresh tests (`tempScanDirectoryNames` equal before/after) stay valid (no new scan dir); add `XCTAssertTrue(fileExistsAtPath: <live scan dir>/staging.sqlite)` after cancel.
- Rewrite `testDocumentTempDBDeletedOnClose` → `testDocumentScanDBPersistsOnCloseAndDealloc`: after `[doc close]` and after second doc dealloc, both database files and directories still exist.
- New tests:
  - `testDocumentInitialScanUpdatesLatestLinkAndIsQueryable`: after `readFromFile:`, `[DIXLatestScanDatabaseURL() path]` resolves (destination) to `[[[doc scanStore] databaseURL] path]`; `DIXTestCount([DIXLatestScanDatabaseURL() path], @"SELECT COUNT(*) FROM nodes;", nil) > 0`.
  - `testDocumentRescanKeepsPreviousScanDatabase`: `readFromFile:` twice on one doc → first DB dir still exists, latest link points at the second.
  - `testDocumentRefreshUsesStagingInScanDirectoryAndKeepsIt`: after a successful `refreshItem:`, staging path == `DIXStagingDatabaseURLForScanDatabaseURL([[doc scanStore] databaseURL])`, file exists, scan store's `databaseURL` unchanged, `scans/` entry count unchanged; run a second refresh to prove the reset lets the scanner recreate staging without error.

- [ ] **Step 2: Run `DIXModelTests` to verify failures**

Run: `xcodebuild ... -only-testing:DiskInventoryXTests/DIXModelTests test`
Expected: new persistence assertions fail (files missing / no link).

- [ ] **Step 3: Implement in `FileSystemDoc.m`**

- `readFromFile:`: `DIXCreateScanDirectoryURL`; `databaseURL = <dir>/scan.sqlite`; delete both `DIXRemoveTempScanDirectory` calls; after adopting the new store and populating summaries, call `DIXUpdateLatestScanDatabaseLink(result.databaseURL)`; replace `[oldStore closeAndDeleteDatabaseWithCompletion: nil]` with `closeWithCompletion: nil`.
- `closeDocumentStoreWithCompletion:` → `closeWithCompletion: completion`; `close` → `closeSynchronously`; `dealloc` → `closeWithCompletion: nil`.
- Refresh path: replace `DIXCreateTemporaryScanDirectoryURL` with `DIXStagingDatabaseURLForScanDatabaseURL([[self scanStore] databaseURL])`; call `DIXResetScratchDatabaseAtURL(stagingDatabaseURL)` immediately before `runSQLiteScanOfURL:`; remove all four `DIXRemoveTempScanDirectory(stagingDirectoryURL)` calls (cancel/failure/merge completion). Keep refresh semantics/notification behavior otherwise unchanged.

- [ ] **Step 4: Run both test classes**

Expected: all `DIXModelTests` and `DIXSQLiteModelTests` pass.

- [ ] **Step 5: Commit**

```bash
git add FileSystemDoc.m DiskInventoryXTests/DIXModelTests.m DiskInventoryXTests/DIXSQLiteModelTests.m
git commit -m "feat: keep per-scan databases, publish latest.sqlite and stop auto-cleaning"
```

---

### Task 5: Startup Clean/Keep prompt

**Files:**
- Modify: `MyDocumentController.m`
- Modify: `DiskInventoryXTests/DIXSQLiteModelTests.m` (assert prompt skip seam)

**Interfaces:**
- Consumes: `DIXSummarizeScanData`, `DIXCleanScanDatabases`, `DIXHandleStartupCleanupPrompt`, `DIXIsRunningUnderXCTest`.
- Produces: `- (void)promptToCleanStoredScanDatabases` on `MyDocumentController` (called from `applicationWillFinishLaunching`).

- [ ] **Step 1: Add a failing test for the XCTest guard**

```objc
- (void)testStartupCleanupPromptIsSkippedInXCTest
{
    XCTAssertTrue(DIXIsRunningUnderXCTest());
    // Guard must be checked before any modal alert; helper still works when called directly.
    __block BOOL confirmCalled = NO;
    NSURL *d = DIXCreateScanDirectoryURL(NULL);
    XCTAssertTrue(DIXTestWriteFile([[d URLByAppendingPathComponent: @"scan.sqlite"] path], [@"x" dataUsingEncoding: NSUTF8StringEncoding]));
    DIXHandleStartupCleanupPrompt(^BOOL(DIXScanDataSummary s, NSString *root) { confirmCalled = YES; return NO; }, ^{});
    XCTAssertTrue(confirmCalled);
}
```

- [ ] **Step 2: Implement in `MyDocumentController.m`**

- In `applicationWillFinishLaunching:` remove `DIXCleanupStaleTempScanDirectories( 24 * 60 * 60 );` and, after `[[DrivesPanelController sharedController] showPanel];`, call `[self promptToCleanStoredScanDatabases];`.
- Implement:

```objc
- (void) promptToCleanStoredScanDatabases
{
    if ( DIXIsRunningUnderXCTest() )
        return;
    DIXHandleStartupCleanupPrompt( ^BOOL(DIXScanDataSummary summary, NSString *root) {
        NSByteCountFormatter *fmt = [[[NSByteCountFormatter alloc] init] autorelease];
        fmt.countStyle = NSByteCountFormatterCountStyleFile;
        NSString *size = [fmt stringFromByteCount: (long long)summary.totalBytes];
        NSString *info = [NSString stringWithFormat:
            NSLocalizedString(@"%@ of scan data (%lu scan folders) is stored in %@. Keep it so tools such as AI agents can query the latest scan at latest.sqlite, or clean it now.", @""),
            size, (unsigned long)summary.scanCount, root];
        NSAlert *alert = [[[NSAlert alloc] init] autorelease];
        alert.messageText = NSLocalizedString(@"Clean stored scan databases?", @"");
        alert.informativeText = info;
        [alert addButtonWithTitle: NSLocalizedString(@"Keep", @"")];
        [alert addButtonWithTitle: NSLocalizedString(@"Clean", @"")];
        return [alert runModal] == NSAlertSecondButtonReturn;
    }, ^{
        DIXCleanScanDatabases();
    }];
}
```

- [ ] **Step 3: Build and run both test classes** (the alert never appears during tests; `DIXIsRunningUnderXCTest()` is true).

- [ ] **Step 4: Manual smoke check** (optional if GUI available): launch the built app with a sandboxed `DIX_SCAN_DATA_DIR` containing a fake `scans/x/scan.sqlite`; confirm the dialog appears once at startup, Keep leaves files, Clean removes them.

- [ ] **Step 5: Commit**

```bash
git add MyDocumentController.m DiskInventoryXTests/DIXSQLiteModelTests.m
git commit -m "feat: ask at startup before cleaning stored scan databases"
```

---

### Task 6: README for AI/agents + full verification

**Files:**
- Modify: `README.md`

**Interfaces:**
- Consumes: Task 1–5 paths and behavior.

- [ ] **Step 1: Update `README.md`**

- Rewrite "Scan storage and memory" to describe persistent per-scan DBs at `~/Library/Application Support/com.derlien.DiskInventoryX/scans/<yyyyMMdd-HHmmss>-<8hex>/scan.sqlite`, the `latest.sqlite` relative symlink, refresh scratch `staging.sqlite`, the `DIX_SCAN_DATA_DIR` override, and that the app never deletes scans on its own (only offers Clean/Keep at startup).
- Add section "Scan database (for AI agents and scripts)": default absolute path for `latest.sqlite`, `sqlite3` examples (largest files: `SELECT path, physical_size, logical_size FROM nodes ORDER BY physical_size DESC LIMIT 20;`; top-level folder sizes: `SELECT name, physical_size FROM nodes WHERE parent_id = 1 ORDER BY physical_size DESC LIMIT 20;`; kind breakdown via `kinds`/`kind_stats`; `scan_errors`), schema summary of `meta`, `nodes`, `kinds`, `kind_stats`, `scan_errors`, `skipped_paths`, and flags bits (1 dir, 2 package, 4 symlink/alias, 8 inaccessible).
- Note that `latest.sqlite` follows the most recent completed scan; previous scans remain under `scans/` until the user cleans them.

- [ ] **Step 2: Full verification**

Run:
```bash
xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -derivedDataPath build/DerivedData test
```
Expected: `** TEST SUCCEEDED **` with both `DIXModelTests` and `DIXSQLiteModelTests` passing, and no new files under `~/Library/Application Support/com.derlien.DiskInventoryX` or `$TMPDIR/com.derlien.DiskInventoryX` created by the test run.

- [ ] **Step 3: Commit**

```bash
git add README.md
git commit -m "docs: document the persistent scan database path and schema for AI agents"
```
