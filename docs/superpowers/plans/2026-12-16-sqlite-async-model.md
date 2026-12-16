# SQLite Async Model Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the live in-memory `FSItem` tree with a temporary per-document SQLite scan store and asynchronous, paged AppKit data sources so scanner/UI memory stays bounded on multi-million-file disks.

**Architecture:** `DIXSQLiteScanner` streams FTS rows into a temporary SQLite database using a dedicated writer connection and prepared statements. After the scan, `FileSystemDoc` owns a `DIXScanStore` serial queue/connection that serves immutable `DIXNodeSnapshot` pages, search/kind-stat queries, bounded tree-map snapshots, refresh staging merges, and trash/delete mutations. UI controllers stop calling synchronous `FSItem` trees and instead hold only visible/loaded `DIXNodeSnapshot` values, page caches, and bounded tree-map snapshot nodes; all SQLite work is off-main with generation/cancellation tokens.

**Tech Stack:** Objective-C (manual MRR), AppKit/NSDocument/NSOutlineView/NSTableView, system `libsqlite3` C API (`<sqlite3.h>`), Xcode XCTest, existing vendored TreeMapView framework, existing `xcodebuild` test/Release workflow.

**Spec:** `docs/superpowers/specs/2026-12-16-sqlite-async-model-design.md`

## Global Constraints

- Deployment target macOS 12.0+, universal Release builds (`ARCHS="arm64 x86_64"`), existing CI test gate and packaging/signing behavior unchanged.
- Use system `libsqlite3` only (no third-party database wrapper); link both app and `DiskInventoryXTests` targets.
- Manual MRR Objective-C; do not introduce ARC/GC. Match surrounding cocoated/ivory style.
- No SQLite calls on the main thread for live document queries/mutations; only `DIXScanStore`'s private serial queue owns its connection.
- Temporary per-document database only; delete database files/directories on cancel, failure, close, and stale-launch cleanup. Never open/modify real user files outside scan fixtures except in explicit filesystem action flows.
- All SQLite values use bound parameters prepared by the store/writer; never interpolate filenames/paths/search strings into SQL. Handle `'`, `%`, `_`, Unicode, and newlines.
- Preserve user-visible behavior and strings listed in the design doc, including partial/cancelled trash batches, trash-destination-inside-scanned-tree moves, partial deletion refresh, package visibility, physical/logical size toggling, zoomed-kind-stat scope, errors/skips, accessibility, dark mode, and localization parity (`en/de/es/fr`).
- Keep nib class/outlet/binding names compatible where practical to avoid binary nib rewrites.
- UI memory must stay bounded: page size default 256; tree-map direct-child cap 4,096; tree-map snapshot node cap 50,000; SQLite connection `cache_size` ~8 MiB; no full-result arrays for large queries.
- Tests must use isolated temp fixtures and never touch the user's Trash or files outside their fixture directory.
- Keep changes consistent with existing Xcode manual `project.pbxproj` file references/build phases; add new test files to the test target.

## Review Focus

1. **Names/paths containing SQL-special and Unicode characters** — quotes, `%`, `_`, backslashes, NFD/NFC, newline, and non-ASCII names must round-trip through scan rows, paging, search, path lookup, and mutations without injection or broken searches. Test in Tasks 1, 2, 3.
2. **Huge single directories / flat trees** — paging, `hasMore`, loading placeholders, top-K treemap aggregation, and snapshot caps must not materialize millions of direct children or UI objects. Test limits/aggregate behavior in Task 2 and controller placeholder logic in Task 4.
3. **Rapid asynchronous state changes** — search typing, zoom in/out, refresh, option toggles, and close can deliver stale callbacks; generation/token cancellation must discard stale results and all UI updates must happen on main. Test token cancellation/staleness in Tasks 2 and 3.
4. **Trash move inside scanned tree, partial deletes, and batch cancel** — moving an item into a scanned Trash folder must rewrite parent/path/package ancestry/selection/zoom; a cancelled/failed network delete that removed descendants must refresh those items asynchronously without corrupting successful items. Test in Task 3 (and wire/verify in Task 4).
5. **Temporary database lifecycle** — cancelled/failed scans leave no DB or document state; document close deallocates store/queue/DB files; stale temp directories are cleaned safely without deleting active scans. Test in Tasks 1, 2, 3, and 5.

---

## File Structure

### New files
- `DIXNodeSnapshot.h/.m` — immutable row/special/placeholder value object, flags/IDs/special types, display/fileURL/icon/pasteboard helpers.
- `DIXSQLiteScanner.h/.m` — FTS scan pipeline, `DIXScanProgress`, `DIXScanResult`, SQLite writer/schema setup, batching, cancellation, kind-stat/error/skip accumulation.
- `DIXScanStore.h/.m` — schema SQL constant, `DIXNodeID`/flags/search scope/view options, `DIXQueryToken`, `DIXNodePage`, temp DB directory/lifecycle, async serial-queue store with node/page/search/kind/tree-map/mutation/staging methods.
- `DIXTreeMapSnapshot.h/.m` — immutable bounded treemap descriptor/node/snapshot objects, synthetic aggregate descriptors, and builder helper used by store.
- `DIXModelChange.h/.m` — ID/snapshot-based change records replacing `FSItemChange` payloads (`remove/insert/replace/move/reload/batch`).
- `DiskInventoryXTests/DIXSQLiteModelTests.m` — new SQLite scanner/store/document/model regression tests.

### Modified files (major)
- `DirectoryScanner.h/.m` — keep temporary compatibility while migration finishes; later removed with legacy model. New scanner lives in `DIXSQLiteScanner`.
- `FileSystemDoc.h/.m` — complete async SQLite document model, query/mutation facade, generation tokens, refresh/trash/delete, selection/zoom/kind stats/errors/skips, notification/KVO contracts.
- `FileKindStatistic.h/.m` — value statistics constructor from kinds + counts/sizes; keep temporary legacy methods until cleanup.
- `FileTypeColors.h/.m`, `MainWindowController.h/.m`, `InfoPanelController.h/.m`, `FilesOutlineViewController.h/.m`, `TreeMapViewController.h/.m`, `SelectionListController.h/.m`, `SelectionListTableController.h/.m`, `FileKindsTableController.h/.m`, `FileKindsPopupController.m`, `MyDocumentController.m`, test stubs — adapt to `DIXNodeSnapshot`/async document APIs.
- `Frameworks/TreeMapViewSource/TreeMapView.h/.m` (+ rebuild framework) — tree-map data-source/delegate support for snapshot descriptors and non-selectable aggregate blocks; rebuild via `./Frameworks/TreeMapViewSource/build.sh`.
- `DiskInventoryXTests/DIXModelTests.m`, `DiskInventoryXTests/DIXTestStubs.m` — migrate tests and stubs.
- `Disk Inventory X.xcodeproj/project.pbxproj` — new source/test file refs/build phases, `libsqlite3` linkage (`OTHER_LDFLAGS = "-lsqlite3"`) for app and test targets, remove legacy files during cleanup.
- `README.md`, `en/de/es/fr.lproj/Localizable.strings` — scratch-disk note and new treemap/placeholder strings with parity.

---

### Task 1: SQLite schema, snapshot values, streaming scanner/writer, and memory gate

**Files:**
- Create: `DIXNodeSnapshot.h`, `DIXNodeSnapshot.m`
- Create: `DIXScanStore.h` (initial schema/typedef/helpers header), `DIXScanStore.m` (schema SQL/temp URL helpers for this task)
- Create: `DIXSQLiteScanner.h`, `DIXSQLiteScanner.m`
- Create: `DiskInventoryXTests/DIXSQLiteModelTests.m`
- Modify: `Disk Inventory X.xcodeproj/project.pbxproj`
- Test: `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Consumes: nothing from previous tasks; existing scanner kind/UTI/package/exclusion helper logic in `DirectoryScanner.m`/`NSURL-Extensions`/`ScanSettings`.
- Produces:
  - `typedef int64_t DIXNodeID;` with `DIXInvalidNodeID=0`, `DIXRootNodeID=1`, `DIXFreeSpaceNodeID=-1`, `DIXOtherSpaceNodeID=-2`.
  - `DIXNodeFlags`: directory=1<<0, package=1<<1, alias=1<<2, inaccessible=1<<3.
  - `DIXNodeType`: file/folder, freeSpace, otherSpace, placeholder, aggregate.
  - `DIXNodeSnapshot` readonly properties: `nodeID, parentID, name, path, kindName, flags, logicalSize, physicalSize, sizeValue, childCount, packageAncestorID, insidePackage, type`; helpers `isFolder/isPackage/isAlias/isSpecialItem/isInaccessible/isPlaceholder/displayName/path/displayPath/displayFolderName/fileURL/size/iconWithSize:/writeToPasteboard:` and copying/equality by `nodeID`+type (special/placeholder treat identity by type).
  - `DIXScanProgress` copyable with phase/path/files/folders/bytes/skipped/error/elapsed; `DIXScanErrorEntry` with path/reason; `DIXScanResult` with `databaseURL`, `rootSnapshot`, totals, skipped/error counts, elapsed, cancelled, failed, failureReason.
  - `DIXSQLiteScanner`: `-initWithRootURL:usePhysicalSize:showPackageContents:databaseURL:`, `excludedPatterns`, `requestCancel`, `isCancelled`, `latestProgress`, `- (DIXScanResult *)scanWithProgressHandler:(void (^)(DIXScanProgress*))handler;`.
  - `DIXScanStore.h` exports `DIXScanSchemaV1SQL`, `DIXScanSchemaVersion=1`, `DIXViewOptions` struct (`BOOL usePhysicalSize; BOOL showPackageContents;`), `DIXCreateTemporaryScanDirectoryURL(NSError **error)` / `DIXRemoveTempScanDirectory(NSURL *url)`.
- Test helper in test file uses raw sqlite3 prepared queries to inspect rows for this task (store query API arrives in Task 2).

- [ ] **Step 1: Add project linkage/build refs and write failing scanner tests.**
  - Add `libsqlite3` linkage to both targets (`OTHER_LDFLAGS = "-lsqlite3";` in Debug/Release target configs; verify with `sqlite3_open` link test).
  - Add the new files to app and test targets in `project.pbxproj` following existing `PBXFileReference`/`PBXBuildFile`/group/Sources patterns. Create minimal stubs so the test target compiles only after the implementation step (or write tests first and verify undefined-symbol/compile failure as RED).
  - Tests in `DIXSQLiteModelTests.m`:
    - `testScannerMetadataRowsAndTotals`: fixture with subdirs, hidden, package `My.app/Contents/info.plist`, symlink `link.txt`→`top.txt`, extensionless `plainfile`, `café.txt`, unknown extensions `a.zzzzunknown`, `b.zzzzunknown`; assert rows include names/paths/kinds/flags (`directory/package/alias`), file logical/physical sizes match `lstat` (`st_size`, `st_blocks*512`), folder totals equal sums, root id=1/parent NULL/path full, totals/meta match, `meta.next_id` > max id.
    - `testScannerUnknownUTIKindNameSharedAndRowParity`: unknown extension rows have non-empty same kind_id/kind name, no per-item resources retained (scanner uses cache).
    - `testScannerExclusionsErrorsAndSkipCounts`: excluded subtree not inserted and `skipped_paths` contains path/count; unreadable `locked/` folder row has inaccessible flag and `scan_errors` row with path/reason; readable sibling rows present.
    - `testScannerProgressPhasesAndCancellation`: phases Preparing→Enumerating→Classifying→Finished or Cancelled; files/folders/bytes monotonic; elapsed non-negative; pre-cancelled and mid-scan cancel results have cancelled=YES, rootSnapshot=nil, DB directory cleaned up.
    - `testScannerSQLSpecialCharactersAndUnicode`: fixture filenames containing `'`, `%`, `_`, `"`, newline, NFC/NFD accents insert/read exactly; path unique index holds.
    - `testScannerMemoryBudget` (gated by `DIX_RUN_MEMORY_BENCHMARK`; optional `DIX_BENCHMARK_FILES` default 50,000): generate mixed extension tree with C `open/write`, measure `malloc_statistics_t`/physical footprint before/after scan to DB; assert live malloc delta per item remains below budget (starting threshold 180 B/item, tighten only with measured data) and log items/live bytes/elapsed; use `DIXScanStore` cleanup.
    - `testScannerDatabaseCleanupOnCancelAndFailure`: cancel/failure removes temp DB directory and returns no usable root snapshot.

- [ ] **Step 2: Run new tests to verify RED.**
  - Run: `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`
  - Expected: fails because new scanner/snapshot/store implementation is missing (undefined symbols/compile errors).

- [ ] **Step 3: Implement snapshot, schema helpers, and streaming scanner.**
  - `DIXNodeSnapshot`: implement immutable properties, flags/type, special/placeholder factories, helpers using transient path/URL (no tree parent/children pointers), shared standard icon cache keyed kind+size with lazy custom-icon check, pasteboard helpers. `init`/`copyWithZone` manual retain/release; `isEqual/hash` by `nodeID`+type (special/placeholder by type).
  - `DIXScanSchemaV1SQL`: exact DDL from design doc (`meta`, `kinds`, `nodes`, `kind_stats`, `scan_errors`, `skipped_paths`, indexes; flags comments). Add schema-version constant and temp directory helpers (`NSTemporaryDirectory()/com.derlien.DiskInventoryX/<UUID>/`, create directory; remove recursively; safe stale cleanup helper signature for Task 2/3).
  - `DIXSQLiteScanner`:
    - Open a new DB at `databaseURL`, execute schema SQL, `PRAGMA foreign_keys=ON`, `journal_mode=OFF`, `synchronous=OFF`, `temp_store=FILE`, `cache_size=-8192` (writer).
    - Traverse with FTS exactly as current scanner does (mount/firmlink/volume/package/symlink/exclusion/inaccessible handling; `DIXMountedVolumePaths`), but push/pop a C/stack folder record (`nodeID`, logical/physical sums, childCount, insidePackage, package ancestor) and insert prepared rows via bound parameters in batched transactions (`BEGIN`/`COMMIT` every 4096 rows or ~100 ms; rollback on error/cancel).
    - Insert kinds lazily (`INSERT OR IGNORE` + cached `kindIDByName`), root meta/options, root `parent_id NULL`, child paths/names/std sizes; on `FTS_D` insert folder row child_count 0; on `FTS_DP` update folder totals/child_count; root total/meta written at end. Maintain `package_ancestor_id`/`inside_package` on stack; update `meta.next_id`.
    - Accumulate whole-root `kind_stats` rows in a small dictionary per kind for both all-files and hidden-package modes (logical+physical sums/counts), inserting final rows before commit; insert scan errors/skipped paths rows; mark inaccessible folder flags; root special package semantics as design.
    - Progress snapshots throttled ~10 Hz with copyable immutable `DIXScanProgress`, latestProgress lock; cancellation checks between entries and before commit; on cancel/failure rollback/close/delete DB dir, return result cancelled/failed with rootSnapshot nil.
    - On success close writer, build root snapshot from root values/kind name/totals/childCount, return `DIXScanResult`.
    - `DIXScanResult`/progress classes manual MRR/copy.

- [ ] **Step 4: Run scanner tests to verify GREEN.**
  - Run same `-only-testing:DiskInventoryXTests/DIXSQLiteModelTests test` command.
  - Expected: all new scanner tests pass; existing suite still builds/passes (old files untouched except project refs).
  - Run gated memory benchmark once and record output for tuning threshold:
    `DIX_RUN_MEMORY_BENCHMARK=1 TEST_RUNNER_DIX_RUN_MEMORY_BENCHMARK=1 DIX_BENCHMARK_FILES=50000 TEST_RUNNER_DIX_BENCHMARK_FILES=50000 xcodebuild ... -only-testing:DiskInventoryXTests/DIXSQLiteModelTests/testScannerMemoryBudget test`

- [ ] **Step 5: Commit.**
  ```bash
  git add DIXNodeSnapshot.h DIXNodeSnapshot.m DIXSQLiteScanner.h DIXSQLiteScanner.m DIXScanStore.h DIXScanStore.m DiskInventoryXTests/DIXSQLiteModelTests.m "Disk Inventory X.xcodeproj/project.pbxproj"
  git commit -m "feat: add SQLite streaming scan store foundation"
  ```

---

### Task 2: Async store queries, search, scoped kind stats, and bounded tree-map snapshots

**Files:**
- Modify: `DIXScanStore.h`, `DIXScanStore.m`
- Modify: `FileKindStatistic.h`, `FileKindStatistic.m` (add async value constructor used by store kind-stat queries)
- Create: `DIXTreeMapSnapshot.h`, `DIXTreeMapSnapshot.m`
- Modify: `DiskInventoryXTests/DIXSQLiteModelTests.m`
- Modify: `Disk Inventory X.xcodeproj/project.pbxproj` (new tree-map snapshot files to app+test targets)
- Test: `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Consumes: Task 1 schema/scanner/snapshot/progress/types.
- Produces:
  - `DIXQueryToken`: atomic cancelable token with `-cancel`, `@property(readonly) BOOL isCancelled`, `@property(assign) NSUInteger generation`; checked by store progress handler/callbacks.
  - `DIXNodePage`: `NSArray<DIXNodeSnapshot*> *rows; NSUInteger offset; BOOL hasMore;` immutable.
  - `DIXSearchScope` options: name=1, kind=2, path=4, all=0xffff.
  - `DIXScanStore` methods (all async, completions on main queue, internal serial queue owns connection; connection opened lazily on first operation; methods tolerate closed/cancelled tokens by returning empty/error):
    - `- (instancetype)initWithDatabaseURL:(NSURL *)url;`
    - `- (DIXQueryToken *)newQueryToken;`
    - `- (void)fetchNodeWithID:(DIXNodeID)nodeID options:(DIXViewOptions)options token:(DIXQueryToken *)token completion:(void (^)(DIXNodeSnapshot *snapshot, NSError *error))completion;`
    - `- (void)fetchChildrenOfNodeID:(DIXNodeID)parentID zoomedNodeID:(DIXNodeID)zoomedID offset:(NSUInteger)offset limit:(NSUInteger)limit options:(DIXViewOptions)options token:(DIXQueryToken *)token completion:(void (^)(DIXNodePage *page, NSError *error))completion;`
    - `- (void)fetchPathNodeIDForPath:(NSString *)path nearestAncestor:(BOOL)nearestAncestor token:(DIXQueryToken *)token completion:(void (^)(DIXNodeSnapshot *snapshot, NSError *error))completion;`
    - `- (void)fetchKindStatisticsForZoomedNodeID:(DIXNodeID)zoomedID options:(DIXViewOptions)options token:(DIXQueryToken *)token completion:(void (^)(NSArray<FileKindStatistic *> *stats, NSError *error))completion;`
    - `- (void)fetchSelectionPageForKindName:(NSString *)kindName zoomedNodeID:(DIXNodeID)zoomedID searchText:(NSString *)searchText scopes:(DIXSearchScope)scopes sortDescriptors:(NSArray *)sortDescriptors offset:(NSUInteger)offset limit:(NSUInteger)limit options:(DIXViewOptions)options token:(DIXQueryToken *)token completion:(void (^)(DIXNodePage *page, NSError *error))completion;`
    - `- (void)buildTreeMapSnapshotForRootID:(DIXNodeID)rootID boundsSize:(NSSize)size options:(DIXTreeMapOptions)options token:(DIXQueryToken *)token completion:(void (^)(DIXTreeMapSnapshot *snapshot, NSError *error))completion;`
    - `- (void)closeWithCompletion:(void (^)(void))completion;` and `- (void)closeAndDeleteDatabaseWithCompletion:(void (^)(void))completion;` (serial queue drains, closes connection, removes temp directory when delete requested).
  - `FileKindStatistic`: add `- (instancetype)initWithKindName:(NSString *)kindName fileCount:(NSUInteger)fileCount size:(unsigned long long)size;` while keeping legacy methods temporarily until Task 5 cleanup.
  - `DIXTreeMapOptions`: view options + `showFreeSpace/showOtherSpace`; `DIXTreeMapNode`: `DIXNodeSnapshot *snapshot`, `unsigned long long weight`, `NSArray<DIXTreeMapNode*> *children`; synthetic aggregate/placeholder snapshot factories with type aggregate/placeholder; parent/rootID references as needed for path lookup; `DIXTreeMapSnapshot`: `rootNode`, `rootID`, `boundsSize`, `nodesByID` helper.
  - Store uses `DIXScanStore` connection cache settings `cache_size=-8192`, `foreign_keys=ON`, prepared statements/reused SQL; custom casefold SQL function for Unicode case-insensitive substring search; all SQL bound params; progress handler checks token cancellation.
  - Tree-map builder constants: child limit 4096, max rendered nodes 50,000, point-area threshold `area >= 1.0` to fetch descendants, aggregate remainder synthetic child when `childCount > limit`; root special free/other snapshots computed from volume capacity for root path.

- [ ] **Step 1: Write failing store/query/tree-map tests.**
  - Add tests to `DIXSQLiteModelTests.m`:
    - `testStoreFetchNodeAndChildrenPaging`: scan fixture; fetch root/child snapshots; page size 1/2 over root/sub returns exact order (size desc then filesystem name), offsets, `hasMore`, no duplicates; view options physical/logical toggle changes `sizeValue`; package node has zero effective children when showPackageContents=NO unless it is zoomed root; chunked pages cover all rows; closed store returns error/empty without crash.
    - `testStorePathLookupAndNearestAncestor`: exact path node; missing child returns nil; nearest ancestor returns deepest existing parent; SQL-special/unicode paths safe.
    - `testStoreKindStatisticsScopedAndOptions`: root stats all/hidden-package modes match fixture, package-as-file hidden mode; zoomed subfolder stats exclude siblings; zoomed package root includes children when showPackageContents=NO; physical vs logical sums differ with generated size fixture; special SQL chars kind names safe.
    - `testStoreSelectionSearchPagingScopesSortAndCancel`: selection rows for kind/all, zoomed scope filtering, name/kind/path/all searches, case-insensitive Unicode and SQL wildcard `%`/`_` literal matching, sort descriptors (name/size/path/kind), limit+1 `hasMore`, no exact count API used; cancelling token aborts query and completion carries cancelled/empty not stale rows.
    - `testStoreTreeMapSnapshotTopKAggregateAndBounds`: flat folder with >4096 children (or lower customizable test `maxChildren`? use 4097 small files or optional init setting; exact constant path) returns top 4096 sorted by selected size + one synthetic aggregate child with correct omitted count/weight, aggregate excluded from nodesByID; grandchildren only loaded for nodes whose point area >=1; max node cap enforced; free/other special nodes included/excluded per options with volume capacities; package node leaf behavior; synthetic descriptor semantics.
    - `testStoreTempCleanupAndInterruptedQuery`: `closeAndDeleteDatabase` removes DB directory; long query cancellation calls progress handler/interrupt promptly; store queue completions on main.
  - Run focused test command; expect compile/test failures RED.

- [ ] **Step 2: Implement async `DIXScanStore` and tree-map snapshot builder.**
  - Serial `dispatch_queue_t` (`com.derlien.DiskInventoryX.scan-store`) with connection opened on first block; helper dispatch methods wrapping completion to main; `NSLock`/atomic token cancelled check; `sqlite3_progress_handler` per query with token/generation checks; bind text with `sqlite3_bind_text(..., SQLITE_TRANSIENT)` and convert UTF-8 bytes safely (fallback fileSystemRepresentation), prepare/finalize statements in all paths; error objects domain `DIXScanStoreErrorDomain`.
  - Implement node row mapper -> immutable `DIXNodeSnapshot` selecting kind name join; options determine `sizeValue`, effective `childCount` for package visibility, snapshot flags; `fetchChildren` order `size_selected DESC, name COLLATE DIXFilesystemName ASC` with page limit+1 and offset; register custom filesystem-name collation using `compareAsFilesystemName:` logic (or equivalent numeric/case-insensitive comparator) and Unicode casefold SQL function.
  - Path lookup uses exact `idx_nodes_path` query and parent-by-parent/nearest path fallback with bound parameters; escaped prefix helper for subtree predicates.
  - Scoped kind stats: root fast path from `kind_stats` table choosing package/size mode; zoomed subtree SQL aggregate over subtree path/range with package visibility rules matching `itemIsNode` (zoomed node always node; package descendants hidden unless showPackageContents; package-as-file hidden mode; `inside_package`/`package_ancestor_id` compatibility); build `FileKindStatistic` value objects via new Task 3 initializer or temporary local init; cache per zoomed/options/generation in document later.
  - Selection/search query: build WHERE for zoomed subtree, kind filter, package visibility, search scope (`dix_casefold(column) LIKE '%'||?||'%'` / `instr`), whitelist sort descriptor columns/keys into ORDER BY; limit+1 hasMore; bindings all parameters; cancellation token; order/paging consistent.
  - Tree-map builder in `DIXTreeMapSnapshot.m`/store: run on store queue with synchronous DB queries; fetch top-K children ordered by selected size for rendered nodes, compute effective child counts, inject aggregate remainder child when needed, recurse only when node is an effective node and its proportional area `>=1.0` point² and under node cap; include free/other synthetic children under root; descendants package rules; immutable `DIXTreeMapNode` tree with weak/assign parent and `DIXTreeMapSnapshot` nodesByID dictionary; handle bounds zero/negative gracefully.
  - `close`/delete: queue barrier close connection with `sqlite3_close_v2`, delete directory/files; cleanup helper safe against active path; add stale temp directory purge helper (age-based, only own temp root) for Task 5 app launch.
  - Keep Task 1 scanner/store helpers passing.

- [ ] **Step 3: Run tests to verify GREEN.**
  - Run `-only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`.
  - Expected: all Task 1/2 tests pass; run memory benchmark still reports bounded scanner memory.

- [ ] **Step 4: Commit.**
  ```bash
  git add DIXScanStore.h DIXScanStore.m DIXTreeMapSnapshot.h DIXTreeMapSnapshot.m DiskInventoryXTests/DIXSQLiteModelTests.m "Disk Inventory X.xcodeproj/project.pbxproj"
  git commit -m "feat: add async SQLite queries, search, scoped stats, and treemap snapshots"
  ```

---

### Task 3: Async document model, mutations, refresh staging merge, and model tests

**Files:**
- Create: `DIXModelChange.h`, `DIXModelChange.m`
- Modify: `FileSystemDoc.h`, `FileSystemDoc.m`
- Modify: `DIXScanStore.h`, `DIXScanStore.m` (staging merge, trash move/remove transaction helpers used by document)
- Modify: `DiskInventoryXTests/DIXModelTests.m` (replace obsolete FSItem-tree tests with document/SQLite tests; keep unrelated fixture tests adapted)
- Modify: `DiskInventoryXTests/DIXTestStubs.m`
- Modify: `Disk Inventory X.xcodeproj/project.pbxproj` (add `DIXModelChange` to app+test targets)
- Test: `DiskInventoryXTests/DIXModelTests.m`, `DiskInventoryXTests/DIXSQLiteModelTests.m`

**Interfaces:**
- Consumes: Tasks 1–2 scanner/store/snapshot/tree-map APIs, DirectoryDeleter, LoadingPanel test stub, ScanSettings, RecentLocations.
- Produces:
  - `DIXModelChange` properties: type (`DIXModelChangeRemove/Insert/Replace/Move/Reload/Batch`), `DIXNodeID parentID, itemID, oldItemID, newItemID, oldParentID, newParentID`, retain snapshots `parent,item,oldItem,newItem,oldParent,newParent`, `NSUInteger index,newIndex`, `NSArray<DIXModelChange*> *changes`; factories mirroring old `FSItemChange` semantics. `extern NSString * const DIXModelChangeKey = @"DIXModelChange";` notifications remain `FSItemsChangedNotification`, `GlobalSelectionChangedNotification`, `ZoomedItemChangedNotification`, `ViewOptionChangedNotification`, `ScanErrorsChangedNotification`, observer keys `NewItem`/`OldItem` now snapshots.
  - Note: Task 3’s gate is the test target (model tests + stubs); app target controllers are migrated in Task 4 immediately afterward. No new feature is shipped from Task 3 alone. All Task 3 document APIs above include optional `token:` parameters; `nil` token is allowed and still gated by document generation.
  - `FileSystemDoc` async facade/compat methods (exact signatures Task 4 controllers use):
    - `- (DIXScanStore *)scanStore;`
    - `- (DIXQueryToken *)newQueryToken;` (registers a token with the document; bumping the document generation cancels all issued tokens; `doc generation` bumps on zoom/view-option/refresh/delete/close)
    - `- (DIXNodeSnapshot *)rootItem; - (DIXNodeSnapshot *)zoomedItem; - (DIXNodeSnapshot *)selectedItem; - (void)setSelectedItem:(DIXNodeSnapshot *)item;`
    - `- (NSArray<DIXNodeSnapshot *> *)zoomStack; - (void)zoomIntoItem:(DIXNodeSnapshot *)item; - (void)zoomOutOneStep; - (void)zoomOutToItem:(DIXNodeSnapshot *)item;`
    - `- (BOOL)itemIsNode:(DIXNodeSnapshot *)item;`
    - `- (void)fetchNodeWithID:(DIXNodeID)nodeID token:(DIXQueryToken *)token completion:(void (^)(DIXNodeSnapshot *snapshot, NSError *error))completion;`
    - `- (void)fetchChildrenOfNodeID:(DIXNodeID)parentID offset:(NSUInteger)offset limit:(NSUInteger)limit token:(DIXQueryToken *)token completion:(void (^)(DIXNodePage *page, NSError *error))completion;`
    - `- (void)fetchSelectionPageForKindName:(NSString *)kindName searchText:(NSString *)searchText scopes:(DIXSearchScope)scopes sortDescriptors:(NSArray *)sortDescriptors offset:(NSUInteger)offset limit:(NSUInteger)limit token:(DIXQueryToken *)token completion:(void (^)(DIXNodePage *page, NSError *error))completion;`
    - `- (void)fetchKindStatisticsWithCompletion:(void (^)(void))completion;` and `- (void)fetchKindStatisticsWithToken:(DIXQueryToken *)token completion:(void (^)(void))completion;` + `kindStatistics` dictionary/KVO; `kindStatisticForKind:`; `kindStatisticForItem:` (uses snapshot kindName); remove `itemsForKind:`/`allItemsForKindStatistics`/lazy caches from new doc (keep declarations only if old UI build temporarily needs; Task 4 removes).
    - `- (void)fetchTreeMapSnapshotForBoundsSize:(NSSize)size token:(DIXQueryToken *)token completion:(void (^)(DIXTreeMapSnapshot *snapshot, NSError *error))completion;` (current zoomed root/options, special free/other options; decrements/starts loader generation).
    - `- (void)refreshItem:(DIXNodeSnapshot *)item completion:(void (^)(BOOL changed))completion;` (nil item means current zoomed item; async staging scan/merge; posts notifications).
    - `- (void)itemsMovedToTrash:(NSArray<DIXNodeSnapshot *> *)items resultingURLs:(NSArray *)newFileURLs completion:(void (^)(void))completion;` and `- (void)moveItemToTrash:(DIXNodeSnapshot *)item error` only if existing callers still need; prefer async batch method.
    - Existing view-option getters/setters (`showPhysicalFileSize`, `showPackageContents`, `showFreeSpace`, `showOtherSpace`, `ignoreCreatorCode`) unchanged semantics; settings bump generation/invalidate caches/post notification.
    - Existing `scanErrors/scanErrorCount/scanSkippedCount/scanSkippedPaths` summary accessors or async detail methods (`fetchScanIssuesWithCompletion:`) for MainWindowController; `scanErrors` can return cached small arrays fetched after adoption from store async; plan Task 4 controller uses async fetch or cached; define `- (void)fetchScanErrorsWithCompletion:` / `- (void)fetchSkippedPathsWithCompletion:` and cached counts.
    - `readFromFile:ofType:` runs `DIXSQLiteScanner` off-main with progress sheet loop (same cancel/cooldown UX, per-iteration autorelease pool), adopts `DIXScanStore`/root snapshot/results on main, kicks initial kind stats fetch, sets errors/skips; cancellation sets cancelled-open flag and leaves doc empty/store nil; failure presents existing alert and cleans temp DB.
    - `- (NSString *)fileName/displayName` async/title behavior using zoomed snapshot; initial root snapshot from scan result; KVO/notification callbacks main-thread; document `dealloc` closes/deletes store async/sync safely no main DB queries (queue cleanup).
  - `FileKindStatistic` async value constructor comes from Task 2; keep legacy `initWithItem:`/add/remove temporarily until Task 5 removal if old scanner/test files still compile.

- [ ] **Step 1: Write failing document/mutation tests (new async expectations).**
  - In `DIXModelTests.m` retain/adapt helpful non-FSItem tests (DirectoryDeleter progress/cancel/reject, RecentLocations, Preferences, ScanSettings, AppsForItem, shared/async cache) and add/update document tests:
    - `testDocumentInitialScanAdoptsSQLiteStoreAndSummaries`: `readFromFile:` fixture adopts store/root snapshot/zoomed selected nil/title metadata; root snapshot path/kind/size/child count; kind stats load; errors/skip summary from fixture with locked/excluded paths; generate OpenFlag cleanup.
    - `testDocumentInitialScanCancellationLeavesEmptyAndCleansDB`: cancelled flag set, root nil/store nil, temp DB removed, no document retained store/queue.
    - `testDocumentFetchChildrenPagingAndViewOptionReload`: doc fetchChildren applies zoomed/package/physical/logical options, returns pages/hasMore; toggling `showPhysicalFileSize`/`showPackageContents` bumps format/list behavior and view option notification; generation/token discards stale fetch after zoom/option switch.
    - `testDocumentSelectionAndZoomStateWithSnapshots`: selecting/zooming snapshot posts notifications/KVO with snapshots; zoom stack stores snapshots, zoom out one step/to item, itemIsNode package/zoomed-root behavior; selection equality by ID/type.
    - `testDocumentKindStatisticsScopedToZoomedNodeAndOptions`: root stats, zoomed subfolder stats reload, zoomed package root hidden mode behavior, physical/logical toggle; kind stats dictionary KVO notification fires after async load.
    - `testDocumentRefreshSuccessAndCancelPreservesState`: refresh target subfolder after add/remove/size change replaces subtree rows under same path with new IDs, ancestor totals/child count/kind stats update, selection/zoom stack remapped by path, notifications emit replace/batch; cancel/failure leaves live rows/selection/zoom/kind stats unchanged and deletes staging DB.
    - `testDocumentRootRefreshKeepsRootIDAndReplacesDescendants`: root refresh preserves root ID 1/snapshot path and replaces descendants; selected/zoom remap.
    - `testDocumentTrashRemovalAndMoveInsideScannedTree`: fixture includes `.Trash` directory inside scanned root; batch `itemsMovedToTrash` with resultingURL inside `.Trash` moves row subtree parent/path rewrite/package ancestry, preserves kind stats, selection follows new path, notifies move; item moved to outside path removes subtree/ancestors totals/kind stats, selection falls to parent.
    - `testDocumentBatchSuccessAndPartialDeletionRefresh`: batch outcomes modeled by calling `itemsMovedToTrash` for successes and starting `refreshItem` for partial item after deleting some fixture descendants; successful rows removed, partial item rows refreshed asynchronously, untouched/failed items remain; notifications/order stable; cancel/failure refresh preserves prior rows.
    - `testDocumentSQLSpecialNamesAcrossOperations`: create files/folders with `'`, `%`, `_`, quotes, newline/unicode names; scan, fetch, search path/name, refresh/remove/trash move inside tree; assert exact paths/rows.
    - `testDocumentTempDBDeletedOnClose`: close/dealloc doc removes temp directory; repeated docs don't leak temp DB dirs.
  - Run new document tests; expected RED (new FileSystemDoc methods/behavior missing).

- [ ] **Step 2: Implement `DIXModelChange`, token registry, and new `FileSystemDoc`.**
  - Rewrite `FileSystemDoc.h/.m` removing `FSItem *_rootItem/_selectedItem/zoomStack items/kind sets`; fields: `DIXScanStore *_scanStore`, root/zoomed/selected `DIXNodeSnapshot`s, `NSMutableArray<DIXNodeSnapshot*> *_zoomStack`, generation counter plus registered `DIXQueryToken` collection canceled on generation bumps, cached kind stats dictionary, options, scan summary counts, progress controller/active scanner. Initialize defaults/KVO observations same as current.
  - Implement `newQueryToken`/generation bump: tokens are registered with document; query methods pass token to store; completions check token generation/current document generation on main before forwarding or mutating. Cancel registered tokens on zoom/view-option/refresh/delete/close and when replacing store.
  - Implement `readFromFile:ofType:` using `DIXSQLiteScanner` on background queue + progress loop (same LoadingPanelController/confirm flags/`DIXConsumeCancelledOpenFlag` behavior; preserve test stub cancel flag); create temp DB URL; adopt result root snapshot/store on main; cleanup old store; fetch kind stats/errors/skips; remove old DirectoryScanner tree path.
  - Implement generation tokens: document `-bumpGeneration` cancels active token and new token for fetch; each public async wrapper passes doc token/generation and on completion checks token/identity before updating/forwarding; selection/zoom/view-option/refresh/close bump/invalidate appropriately. Controllers that initiate their own query may create child token? Design doc says store tokens; doc methods can pass own token; Task 4 controllers need per-query cancellation (search) — expose `- (DIXQueryToken *)newQueryToken` from doc tied to generation? Add `- (DIXQueryToken *)newQueryToken` and query methods take optional token? To support Task 4 stale search/outline, declare doc methods with `token:` variants or let controllers use `DIXNodePage` generation. Simpler plan: all doc query methods accept optional `DIXQueryToken *token`; doc cancels its own generation tokens on changes; controllers create token via `[doc newQueryToken]`? Need update interfaces Task 3 now: include token param in listed methods? We can state doc wraps store query methods and cancels tokens when generation bumps: `- (DIXQueryToken *)queryToken;` returns token linked to generation; methods `... token:(DIXQueryToken *)token completion:` (nil allowed). Let's specify in Task 3 interface additional token param for fetch/selection/tree-map/kind queries; implementers can wire Task 4. Could leave simpler: controllers create token using `DIXQueryToken` class directly and pass to doc methods; doc includes token optional param. We'll adjust plan step text.
  - Implement package visibility `itemIsNode:` using snapshot flags and `zoomedItem.nodeID`, preserving zoomed-root always node exception.
  - Implement fetch wrappers mapping doc options to `DIXViewOptions`, cached kind stats async (`kindStatistics` returns cached dictionary / KVO change; initial fetch on scan adoption; `fetchKindStatisticsWithCompletion:`), selection/zoom methods (snapshots; equality nodeID/type; notifications with snapshot userInfo; info panel `showPanelWithNode:` new method—update InfoPanelController header Task 4? Test stub Task 3 can define old/new methods; FileSystemDoc calls new method declared in InfoPanelController.h maybe Task 3 updates header method signature or adds new method to header; Task 4 implementation updates; old method can remain for FSItem compilation).
  - Implement refresh staging: capture target snapshot/path/parent path; if target missing walk path nearest ancestor via store or parent path queries; nil refresh target = zoomed snapshot; run `DIXSQLiteScanner` into staging temp DB with progress sheet (reuse progress sheet code extracted from scan method), cancel cleanup; on success store merge transaction implemented in `DIXScanStore.m` (Task 3 modifies store):
    - Add store staging merge methods (internal/public): `- (void)mergeStagingDatabaseAtURL:(NSURL*)stagingURL replacingPath:(NSString*)oldPath targetID:(DIXNodeID)targetID parentID:(DIXNodeID)parentID isRoot:(BOOL)isRoot replacementRootIDOut... completion:`; delete old subtree by path prefix/ID; allocate new IDs via `meta.next_id` mapping staging root 1->targetID (subfolder replacement keep target ID? Wait current refresh creates new FSItem and selection/zoom remapped by path; design says subfolder refresh new IDs? Either replace target ID or new ID; design doc says staging merge "insert staging root/descendants with remapped IDs and target parent" and IDs untouched nodes unchanged; for target node, new ID can be allocated too; selection/zoom remapped by path; root refresh keeps root id 1. Let's specify subfolder replacement deletes old target subtree and inserts staging rows mapping staging root to newly allocated live ID; parent_id=parentID; root refresh preserves root ID 1 updating root row + new descendant IDs. Ancestor logical/physical sums update by delta old target totals vs staging root totals; parent child_count unchanged for subfolder; kind stats update using removed subtree aggregates before delete + added staging stats; commit; return new target snapshot/path and old/new IDs. Staging merge SQL with ATTACH DATABASE and ID remapping formula in transaction. On cancel/failure rollback/close/delete staging.
    - After store completion main: remap zoom stack entries by path to new snapshots queried asynchronously (or store returns snapshots map for paths); restore selection by old selected path allow ancestor within zoomed scope; update kind stats cache/reload; post replace/batch change; completion YES.
  - Implement trash/delete mutation store methods:
    - `applyTrashOperations` with array of item IDs + resulting URLs; store transaction for each: fetch item row/path/parent; determine destination parent directory row by path `newURL.path` deleting last component? Existing checks `trashItem = [root findItemByAbsolutePath: trashURL.path allowAncestors:NO]` where trashURL = newFileInTrash parent; new file name may collide/change; destination path for moved row = newFileInTrash.path; check destination parent exists in scanned tree and isn't item/descendant of item (path prefix); move: update node parent_id, new name (last component of newFileInTrash), path rewrite for subtree (old path prefix -> new path prefix), update package_ancestor_id/inside_package based on new parent context, update ancestor totals/child counts old/new parent (move updates totals delta; moving within same tree keeps root totals but parents change; child counts; kind stats unchanged), update indexes; return new snapshots/change; removal: delete subtree rows path prefix, update ancestor logical/physical totals subtract removed root totals, child_count-- parent, adjust kind stats for removed subtree (query removed rows aggregates or use kind stats tables? implement SQL aggregate over subtree path before delete plus package mode; update kind_stats); return change records and updated parent snapshot(s). Multiple items in one transaction; overlapping/nested items in batch validated by UI/current code removes descendants overlap; store can skip missing/visited subtree.
    - Partial deletion refresh uses refreshItem async (same staging pipeline) after success batch; MainWindow/controller calls; model tests directly call refresh.
  - Store methods for path lookup/parent snapshots after move/merge; expose internal synchronous helpers on store queue.
  - Update `DIXTestStubs.m`: remove FSItem dependency where new FileSystemDoc only; implement `InfoPanelController showPanelWithNode:` no-op; keep LoadingPanel stub; FileTypeColors stub grows `colorForNode:` maybe; MainWindowController stub same; ensure test target compiles with old files still present (legacy FileKindStatistic methods preserved).
  - Update test suite: remove/replace old FSItem-tree tests from `DIXModelTests.m` that exercised removed FileSystemDoc APIs; preserve unrelated tests; all new document tests pass.

- [ ] **Step 3: Run focused model tests to verify GREEN.**
  - Run: `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -only-testing:DiskInventoryXTests/DIXModelTests test`
  - Also run `-only-testing:DiskInventoryXTests/DIXSQLiteModelTests test`; expected all pass. (App target UI updates happen in Task 4; test target green is this task's gate.)

- [ ] **Step 4: Commit.**
  ```bash
  git add DIXModelChange.h DIXModelChange.m FileSystemDoc.h FileSystemDoc.m FileKindStatistic.h FileKindStatistic.m DiskInventoryXTests/DIXModelTests.m DiskInventoryXTests/DIXTestStubs.m "Disk Inventory X.xcodeproj/project.pbxproj"
  git commit -m "feat: back document model with async SQLite store and mutations"
  ```

---

### Task 4: Async AppKit data sources and controller integration

**Files:**
- Modify: `FilesOutlineViewController.h`, `FilesOutlineViewController.m`
- Modify: `TreeMapViewController.h`, `TreeMapViewController.m`
- Modify: `Frameworks/TreeMapViewSource/TreeMapView.h`, `Frameworks/TreeMapViewSource/TreeMapView.m` (and rebuild `Frameworks/TreeMapView.framework` via `./Frameworks/TreeMapViewSource/build.sh`)
- Modify: `SelectionListController.h`, `SelectionListController.m`
- Modify: `SelectionListTableController.h`, `SelectionListTableController.m`
- Modify: `FileKindsTableController.h`, `FileKindsTableController.m`, `FileKindsPopupController.m`
- Modify: `MainWindowController.h`, `MainWindowController.m`
- Modify: `InfoPanelController.h`, `InfoPanelController.m`, `FileTypeColors.h`, `FileTypeColors.m`, `MyDocumentController.m` (adapt any remaining FSItem references)
- Modify: `en.lproj/Localizable.strings`, `de.lproj/Localizable.strings`, `es.lproj/Localizable.strings`, `fr.lproj/Localizable.strings`
- Test: existing test suite plus build/TreeMapView build/manual smoke; update `DiskInventoryXTests/DIXTestStubs.m` if needed.

**Interfaces:**
- Consumes: Task 3 `FileSystemDoc` async API, `DIXNodeSnapshot`/`DIXNodePage`/`DIXTreeMapSnapshot`/`DIXModelChange`, Task 2 store tokens.
- Produces: no live `FSItem` references in app target; controllers use snapshots/IDs/async completions only; nib class/outlets/bindings remain compatible (keep existing class names/outlet ivars and bindings; `SelectionListController` remains `GenericArrayController` subclass and overrides `arrangedObjects`/`rearrangeObjects`; `FileKindsTableController` keeps array controller outlet/binding to updated `doc.kindStatistics`; `FilesOutlineViewController`/`TreeMapViewController` keep existing outlets).
- New localized keys (all 4 languages, values meaningful): `"%lu smaller items"`, `"%lu smaller items (%@)"`, `"Loading…"` (use existing if already present exact key? check and avoid duplicate; parity verification must show zero missing runtime keys).

- [ ] **Step 1: Update outline controller to paged async snapshots.**
  - Implement `FilesOutlineViewController`:
    - Track `NSMutableDictionary<NSNumber*, NSMutableArray<DIXNodeSnapshot*>*> *_loadedChildren`, `NSMutableDictionary<NSNumber*, NSNumber*> *_totalChildCounts`, `NSMutableSet<NSNumber*> *_expandedNodeIDs`, page size constant 256, `DIXQueryToken *_pageToken` per folder; map item objects: since NSOutlineView uses `DIXNodeSnapshot` objects and equality/hash by nodeID/type, replace snapshot instances on page refresh/reload; placeholders of type `DIXNodeTypePlaceholder` with nodeID `DIXInvalidNodeID` unique per parent? Need stable per-parent placeholder ID; define `placeholderSnapshotForParentID:path:`? Snapshot factory `+placeholderSnapshot`; outline can hold separate placeholder object per parent and store as last row; ensure equality identity by nodeID invalid could conflict between multiple expanded loading folders if same placeholder snapshot reused—create one placeholder per parent with unique negative? Snapshot nodeID is int64; use negative unique IDs below reserved or store placeholder object in arrays and equality includes pointer? Plan specify placeholder snapshots have distinct nodeID allocated by controller (`-(1000000 + parentID)`?) Better define placeholder as `DIXNodeSnapshot` factory `+placeholderNodeWithID:(DIXNodeID)placeholderID path:(NSString*)path`; controller tracks next negative placeholder ID; equality/hash by nodeID/type. Simpler plan mention unique placeholder node IDs (`DIXNodeID` negative below -1000) allocated per loading folder; Task 3 snapshot factory supports arbitrary placeholder type IDs.)
    - Outline data source:
      - `numberOfChildrenOfItem:` returns loaded count + 1 if folder has more rows (placeholder) or total count? Design says outline exact childCount but paged; plan choose loaded count (+placeholder) so AppKit only asks loaded rows; when scroll/expand asks placeholder? NSOutlineView may not ask "will display" for placeholder; need trigger next page when user scrolls to last loaded row. Simpler alternative: report exact total `childCount` from parent snapshot and implement `child:index:` returning placeholder snapshots for every unloaded index? That would create placeholder objects for arbitrary requested indexes only visible rows; AppKit view-based outline asks only visible rows; when it asks `child:index:` for an unloaded index, create/reuse placeholder snapshot for that index + trigger async fetch of page containing index; on completion reload data/row for that parent; placeholders for offscreen indices not requested; no million placeholders. `numberOfChildrenOfItem:` returns parent snapshot effective childCount (exact) immediately; `child:index:` returns loaded snapshot if page cached else placeholder snapshot unique per index (cache placeholder per (parent,index) only for requested indices), trigger page fetch `offset=(index/pageSize)*pageSize`; completion stores page and calls `reloadItem` (outlineView reloadItem:expandChildren:NO) or `reloadData`? `reloadItem:expandChildren:NO` might recreate rows; selection restored via snapshot IDs. Expanded item children loaded lazily on demand; `isItemExpandable:` returns doc itemIsNode snapshot; `child:index:` for root item nil uses zoomed snapshot.
      - This uses exact childCount and handles scrolling to arbitrary row; plan adopt this approach. Page cache dictionary by page key `(parentID, pageIndex)` bounded to e.g., 32 pages LRU or simple; clear on reload/zoom; placeholder objects unique by parentID+index; no data source blocking. `viewForTableColumn:` sees placeholder snapshot `isPlaceholder` and returns single text cell `"Loading…"` with accessibility label; real snapshot renders icon/name/unreadable color/tooltips/path/size as current. `isSourceDrag`/writeItems filters placeholders/special; selection mappings ignore placeholders.
      - On item changes notification (`DIXModelChange`) call `reloadData` or invalidate affected parent paths/IDs; simplest reloadData preserving expanded node IDs (async re-expansion maybe `expandItem` after reload by finding loaded rows? Could track expanded IDs and expand once items loaded; implement helper `restoreExpandedState` triggered after page load where snapshot matches ID; output notifications). On zoom change/view options, clear pages/reload data expand zoomed root? Existing behavior zoomed item root, outline shows root children; reset.
      - Selection change/outline selection did change maps selected snapshots excluding placeholders; ask doc setSelectedItem primary; multi selection snapshots stored for actions via helper.
  - Add unit-testable helper? UI-only not in test target; manual smoke in Task 5. Compile app after Task 4.

- [ ] **Step 2: Rewrite tree-map controller and TreeMapView snapshot handling.**
  - `TreeMapViewController`:
    - Build `DIXTreeMapSnapshot` asynchronously with `[doc fetchTreeMapSnapshotForBoundsSize:completion:]`, with token/generation; debounce/cancel reloads on zoom/view option/items change/frame resize; hold `_currentSnapshot`; on completion main set snapshot/data source root, call reloadData and restore selection if selected snapshot ID present in snapshot nodesByID; clear pending token; while loading keep previous snapshot or show empty? Keep previous snapshot until new one arrives for zoom/options (avoid flashing; for zoom maybe load then switch); on zoom animate using old/new snapshot node path if available; fallback plain reload.
    - Update data source methods to operate on `DIXTreeMapNode` items: root uses `_currentSnapshot.rootNode`; `child:index:ofItem:` returns node.children[index] (nil if out of bounds); `isNode:` returns snapshot node exists/effective node (not synthetic aggregate/placeholder/special; includes package rule using doc `itemIsNode:` on node.snapshot; root zoomed package node always node; synthetic aggregate is leaf); `numberOfChildrenOfItem:` returns children count for root/visible node (snapshot loader prefilled); `weightByItem:` returns node.weight; delegate color/label/tooltip use node.snapshot fields; synthetic aggregate node returns localized label `"%lu smaller items"` when label delegate asks and tooltip `"%lu smaller items (%@)"` with formatted remainder size (format from `FileSizeFormatter`); highlight kind ignores synthetic aggregate; activation/context menu/selection ignore synthetic aggregate; selected snapshot derives node.snapshot; treemap item touched for synthetic aggregate show tooltip fields without selection; accessibility snapshot root skips aggregate? TreeMapView accessibility enumerates children via delegate/dataSource; implement `treeMapView:shouldSelectItem:` returning NO for synthetic aggregate; update TreeMapView mouse/keyboard/accessibility/activate paths to consult it.
    - Update root selection/zoom animation path helper: `DIXTreeMapSnapshot` include parent node; build path array from old root to target snapshot ID; use with TreeMapView reload methods; if not in snapshot fallback reload/clear selection.
    - Free/other space snapshots come from builder; tree map controller no longer creates FSItem special items; update notification/isSpecial handling.
  - `Frameworks/TreeMapViewSource/TreeMapView.h/.m`: add `- (BOOL)shouldSelectItem:(id)item` or delegate method `treeMapView:shouldSelectItem:` already declared optional in header! Existing header shows optional `treeMapView:shouldSelectItem:`. Verify TreeMapView.m calls it; add checks if missing in mouseDown, keyboard selection/activation, accessibility children/actions, context selection maybe; ensure synthetic aggregate excluded from accessibility/traversal but still drawn/hover tooltip; rebuild framework via `./Frameworks/TreeMapViewSource/build.sh` and copy modified header. Add no other API churn if possible.

- [ ] **Step 3: Rewrite Selection List/search and kind statistics controllers.**
  - `SelectionListController` (keep `GenericArrayController` subclass/outlets/nib bindings):
    - Replace in-memory `_searchResults`/`_lastCollectionModel`/FSItemIndex logic with page state: `_rows` (loaded snapshots + `DIXNodeTypePlaceholder` loading row when hasMore/loading), `_kindName` (nil=all), `_searchString`, `_scopes`, `_sortDescriptors`, `_queryToken`, `_nextOffset`, `_hasMore`, `_loading`.
    - When kind popup selection changes (`_kindsPopupController` KVO `arrangedObjects`/selection; preserve existing contentArray binding? Make `collectionModel` return selected `FileKindStatistic` from `super collectionModel` or nil; guard), search string changes (debounce 0.2s if non-empty, 0.0 clear), sort descriptors change, document `FSItemsChanged`/view option/zoom notifications: cancel token, reset rows/offset, request page 0 async via doc `fetchSelectionPage...` with current kind name (extract from active popup/selected kind stat or all), zoomedNodeID automatically doc scope, scopes; set `_loading` row + KVO `arrangedObjects`; completion checks token/generation/main, replaces/appends rows and `hasMore/loading`, notify KVO; expose `- (void)loadMoreRows` called by table controller when scrolling near end/placeholder asked; selection indexes ignored for placeholders; clear query on empty search? Current Selection List with empty search shows all items of selected kind (not necessarily all? Existing arrangeObjects returns super arrangedObjects for objects collection which is selected kind's set; new rule: empty search shows page of selected kind/all within zoomed scope; design selection query handles searchText nil/empty no filter). Search field menu scopes actions set `_scopes`/reload; progress indicator start/stop during query; accessibility existing labels.
    - Keep `GenericArrayController` methods needed by nib/table: override `arrangedObjects`, `rearrangeObjects` trigger reload, `setSortDescriptors:` store+reload, `selection`/`selectedObjects` maybe inherited works on `_cachedObjects`? GenericArrayController uses `_cachedObjects`/`_mySelectionIndexes`; could instead call super? To minimize nib breakage, implement `arrangedObjects` returning `_rows` and override selection methods? Need inspect `GenericArrayController` selection methods; plan specify preserve selection/index behavior by storing rows in `_cachedObjects` and letting GenericArrayController selection use arrangedObjects; override `arrangedObjects` to return `_rows` and adapt `reload` to update KVO/rearrange; tableSelectionDidChange uses array controller selection; placeholders excluded. Could override `arrangeObjects:` not used; simplest in plan: subclass GenericArrayController, keep its selection methods, manage `_rows` and call `will/didChangeValueForKey:@"arrangedObjects"`; ensure `selection` returns selected snapshot when valid index. Implementer can inspect existing methods. Good.
  - `SelectionListTableController`: `numberOfRowsInTableView:` uses arrangedObjects count; viewForRow handles placeholder cell localized `"Loading…"` (text cell no icon, non-selectable color secondary); real snapshot uses snapshot icon/displayName/inaccessible/path/size/displayFolderName (for folder column fallback path/displayPath); `tableViewSelectionDidChange` ignore placeholder selection/reset; trigger `[selectionController loadMoreRows]` on scroll/willDisplay last rows/placeholder; `writeRowsWithIndexes` uses snapshot exists/pasteboard; selection sync from document selected snapshot by matching nodeID/type index not pointer identity (`indexOfObjectIdenticalTo:` may fail after page replacement; update to match nodeID/type helper); no FSItem references.
  - `FileKindsTableController`/`FileKindsPopupController`: kind statistics async load triggered by doc notification/KVO; preserve `_kindsTableArrayController` contentArray binding to `document.kindStatistics` (dictionary of `FileKindStatistic` values; verify NSArrayController binding behavior; if needed set content explicitly on main from sorted values and reload table preserving sort); cells render kindName/size/fileCount/color via `FileTypeColors colorForKind`; popup controller uses kind stats and no FSItem; clicking kind opens selection list and selects kind; preserve highlight notification/tree map divider selection sync.
  - Update `SelectionListController`/`FileKindsTableController` KVO/observers to new notifications (`DIXModelChangeKey`) and doc async methods; remove imports of FSItemIndex/FSItem where no longer needed.

- [ ] **Step 4: Adapt MainWindowController, InfoPanel, FileTypeColors, document controller.**
  - `MainWindowController`: replace all `FSItem` typed variables/casts with `DIXNodeSnapshot`; selected items from active outline/treemap/selection list via snapshot helpers; validation checks `isSpecialItem`, folder/package/alias/inaccessible, `fileURL` transient; Quick Look/Open With/AppsForItem use snapshot `fileURL`; Copy Path/Info use snapshot `path`/`displayName`/kind/size; reveal selected path; trash sheet validation uses nodeID/snapshot paths, overlapping path prefix/descendant check by IDs/paths (use helper `isDescendantSnapshot:of` via path prefix or store? snapshot paths available; node IDs for current tree; path prefix handles moved? paths accurate), outcomes store `DIXNodeSnapshot` instead of FSItem, call `[doc itemsMovedToTrash:resultingURLs:completion:]` once and `[doc refreshItem:partial completion:]` for partial outcomes (serialize/await? Use completion chain/serial queue on main; ensure errors alert after operations or existing order; UI completion flows); update selected/poof/reveal; scan issues accessory uses async fetch counts/details; title sync uses snapshots; menu validation; open file/context actions.
  - `InfoPanelController`: `showPanelWithNode:`/`selectedItem` snapshot; update property reads/URLs; remove old `showPanelWithFSItem:` compile refs or keep temporary wrapper; `InfoPanelController.h` method used by FileTypeColors? test stubs update.
  - `FileTypeColors`: `colorForNode:`/`colorForSnapshot:` or change `colorForItem:` signature to `DIXNodeSnapshot*`; update callers `TreeMapViewController`/`FileKindsTableController`; keep kind color reuse/regeneration methods; old FSItem reference removed from app (legacy `FSItem.m` may still compile if header kept? Task 5 removes; if FileTypeColors header changes old FSItem.m only calls color? FSItem doesn't call; okay).
  - `MyDocumentController` and any remaining files: replace FSItem types where compile errors surface; no behavior change.
  - Ensure nib class/outlet names preserved; fix compile errors from removed FSItem imports/signatures; keep tests stubs compiling (update DIXTestStubs InfoPanel/FileTypeColors old/new method signatures as needed; old FSItem files still present until Task 5).
  - Localization: add new keys in all 4 `Localizable.strings` with proper encodings (`en`/`fr` UTF-8, `de`/`es` UTF-16), lint with `plutil -lint`, verify all runtime `NSLocalizedString` keys resolve in every language.

- [ ] **Step 5: Build app/framework and verify.**
  - Run `./Frameworks/TreeMapViewSource/build.sh`; expected universal framework build OK.
  - Run `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' build`; expected `** BUILD SUCCEEDED **`.
  - Run full tests command; expected all model/SQLite tests pass.
  - Verify localization parity with script/plutil; fix any missing/empty keys.
  - Commit:
    ```bash
    git add FilesOutlineViewController.h FilesOutlineViewController.m TreeMapViewController.h TreeMapViewController.m Frameworks/TreeMapViewSource/TreeMapView.h Frameworks/TreeMapViewSource/TreeMapView.m Frameworks/TreeMapView.framework SelectionListController.h SelectionListController.m SelectionListTableController.h SelectionListTableController.m FileKindsTableController.h FileKindsTableController.m FileKindsPopupController.m MainWindowController.h MainWindowController.m InfoPanelController.h InfoPanelController.m FileTypeColors.h FileTypeColors.m MyDocumentController.m en.lproj/Localizable.strings de.lproj/Localizable.strings es.lproj/Localizable.strings fr.lproj/Localizable.strings DiskInventoryXTests/DIXTestStubs.m
    git commit -m "feat: migrate UI data sources to async SQLite model"
    ```

---

### Task 5: Remove legacy model, docs, localization/release verification, and final smoke

**Files:**
- Delete: `FSItem.h`, `FSItem.m`, `FSItem-Utilities.h`, `FSItem-Utilities.m`, `FSItemIndex.h`, `FSItemIndex.m`, `FSItemChange.h`, `FSItemChange.m`, `DirectoryScanner.h`, `DirectoryScanner.m` (after migrating any still-used progress/scan constants/tests to `DIXSQLiteScanner`/`DIXScanStore`; ensure no remaining references)
- Modify: `FileSystemDoc.h`, `FileSystemDoc.m` (remove legacy compatibility methods/legacy lazy fields; confirm no old includes), `FileKindStatistic.h/.m` (remove legacy `initWithItem:`/add/remove if unused), `DIXTestStubs.m`, `DiskInventoryXTests/DIXModelTests.m` (remove obsolete legacy tests/helper references; keep final suite), `Disk Inventory X.xcodeproj/project.pbxproj` (remove deleted refs/build files; check app/test target source lists and linked libsqlite3; ensure no dangling PBX refs), `README.md` (temp SQLite scratch-disk/memory note), design/plan docs if status update needed.
- Test: full suite, universal Release build, codesign, memory/throughput benchmark, manual UI smoke checklist.

- [ ] **Step 1: Remove legacy files and references; update docs/config.**
  - Search repo for `FSItem`, `FSItemIndex`, `FSItemChange`, `DirectoryScanner` references; move any still-needed helper constants (e.g., progress types) to `DIXSQLiteScanner`/`DIXScanStore` headers and delete old classes from filesystem and `project.pbxproj` (remove all PBXFileReference/PBXBuildFile/group/Sources entries for deleted files in both targets).
  - Remove legacy compatibility methods from `FileSystemDoc`/`FileKindStatistic`/`FileTypeColors`/`InfoPanelController`; ensure no dead old tests remain; keep `DIXModelTests.m` focused on DirectoryDeleter/RecentLocations/Preferences/ScanSettings/AppsForItem + final document persistence/cleanup tests as applicable. (Remove any remaining legacy `FileKindStatistic initWithItem:`/add/remove methods if unused.)
  - Update `README.md` to mention temporary SQLite scan database/scratch disk behavior and unchanged signing/release docs.
  - Update design doc status to implemented? Keep design doc; maybe plan doc commit.

- [ ] **Step 2: Full verification.**
  - Run `./Frameworks/TreeMapViewSource/build.sh`; expect universal framework built.
  - Run full tests:
    `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Debug -destination 'platform=macOS' -derivedDataPath /private/var/folders/j7/sjlw7b1579j821nvs72mph5h0000gn/T/opencode/dix-test-dd test`
    Expected: `** TEST SUCCEEDED **`, zero failures.
  - Run gated memory benchmark (`DIX_RUN_MEMORY_BENCHMARK=1 ...`) 50k and optionally 100k files; record output: scanner node state should be constant/bounded and live bytes per item far below old 121 B/item tree memory (budget assertions pass); scanner throughput baseline remains reasonable.
  - Run universal Release build:
    `xcodebuild -project "Disk Inventory X.xcodeproj" -scheme "Disk Inventory X" -configuration Release -destination 'generic/platform=macOS' -derivedDataPath /private/var/folders/j7/sjlw7b1579j821nvs72mph5h0000gn/T/opencode/dix-rel-dd ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" build`
    Expected: `** BUILD SUCCEEDED **`; `lipo -archs` app + TreeMapView framework both include `x86_64 arm64`; `codesign --verify --deep --strict` returns OK.
  - Localization parity check: parse/pull all `NSLocalizedString` runtime keys from `.m` files and compare against `en/de/es/fr.lproj/Localizable.strings` via `plutil -lint` + JSON conversion; expected 0 missing and 0 empty in all four.
  - UI smoke on Debug/Release fixture: open large fixture; verify temp SQLite DB created and deleted on close; progress/cancel; outline expand/scroll/populated placeholders/selection/drag; treemap zoom/labels/free/other space/aggregate block non-selectable/legend/keyboard/VoiceOver; selection list kind switching/search/debounce/cancel/paging/sort; kind stats on zoom/options; refresh cancel/success selection/zoom preserved; single/bulk trash + move inside scanned tree + partial deletion cancel; scan errors/skipped sheet; dark mode/accessibility; drag/drop/Quick Look/Open With/Copy/Reveal. Clean test defaults afterward.
  - If issues found, fix with targeted tests and rerun affected commands; no known failures left.

- [ ] **Step 3: Commit cleanup.**
  ```bash
  git add -A
  git commit -m "refactor: remove legacy FSItem tree and finalize SQLite async model"
  ```

---

## Plan Self-Review Notes

- Spec coverage: SQLite writer/streaming scan (Task 1), temp lifecycle/schema/error/skip/kind stats (Tasks 1–2), async store/paging/search/cancel/tree-map bounded snapshots (Task 2), async document/selection/zoom/options/refresh staging/trash move/removal/partial delete/change records/snapshot helpers (Task 3), all AppKit data sources/controllers/treemap framework/localization/nibs compatibility (Task 4), legacy removal/memory benchmark/Release/signing/smoke/localization parity (Task 5).
- Review Focus coverage: SQL-special/Unicode names in Tasks 1–3; huge flat directories/top-K/paging in Tasks 2/4; rapid async cancellation/generation in Tasks 2/3; trash inside tree/partial batch refresh in Tasks 3/4; temp DB cleanup lifecycle in Tasks 1–3/5.
- Type consistency: shared IDs/flags/options/token/page/tree-map/snapshot/change signatures are declared once in Tasks 1–3 and reused by Tasks 3–4; instructions call out no live `FSItem` references after Task 4 and removal in Task 5.
