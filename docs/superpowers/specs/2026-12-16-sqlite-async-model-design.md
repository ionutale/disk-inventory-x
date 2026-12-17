# Disk Inventory X — SQLite-backed asynchronous scan model

- **Date:** 2026-12-16
- **Status:** implemented (2026-12-17); legacy in-memory `FSItem` tree removed
- **Scope:** replace the live in-memory `FSItem` tree with a temporary per-document SQLite database and asynchronous, paginated data sources for the outline, treemap, selection list, search, kind statistics, refresh, and delete/trash flows.
- **Decision owner:** human partner selected **Full async SQLite data sources** (not lazy `FSItem` proxies).

## Intent and why

Scanning a large disk currently builds one Objective-C `FSItem` object per file/folder plus per-item names and child arrays. Even after the 1.5.1 compaction (80-byte `FSItem`, UTF-8 name bytes, lazy UI state), memory still grows linearly with item count: roughly 121 bytes/item live in the scanner benchmark, and multi-million-file disks can still use close to 1 GB.

The goal is to make scanner and browsing memory approximately independent of total item count: stream nodes into a temporary SQLite database during scanning, then query only the rows visible or needed by the current UI interaction. SQLite becomes the canonical live scan store for the lifetime of the open document; the app no longer retains a full `FSItem` object graph in RAM.

## Goals

- During a scan, do not allocate an object or name string per scanned file/folder. Memory growth is dominated by SQLite page cache, FTS/directory buffers, kind caches, and scan-depth stack.
- Full async model/data sources: no database queries on the main thread. UI controllers receive immutable row snapshots/pages on the main queue and update incrementally.
- Preserve current behavior and user-visible semantics:
  - scan progress/cancel, presets, exclusions, skipped/error reporting;
  - physical vs logical size option, show package contents option, free/other space treemap items;
  - outline expansion, sorting, selection, drag/drop, context menus, Quick Look/Open With/Copy/Reveal/Trash;
  - treemap zoom, labels, legend/highlight, keyboard/VoiceOver support, tooltips, free/other space;
  - kind statistics scoped to the currently zoomed item, with toggling options;
  - selection-list/search with background work, debounce, stale-result rejection, sorting, and cancellation;
  - refresh with progress/cancel, atomic swap, preserved selection/zoom stack;
  - bulk Move to Trash and cancellable network permanent delete;
  - error/skip summaries, localization parity, accessibility, dark mode;
  - existing CI test gate, universal Release build, ad-hoc/optional signing, packaging.
- Keep a strong correctness/memory gate in tests: scanner memory must not scale with item count, and concurrent/async updates must not show stale or wrong rows.

## Non-goals (v1)

- Persisted scan archives across app restarts. The SQLite database is temporary for the open document and deleted on close. (The schema may later be reused for saved scans, but no reopen-from-disk UI or long-term retention is in this scope.)
- Replacing SQLite with another storage engine or rewriting the app in another language.
- A full visual redesign. Existing TreeMapView/AppKit layouts stay; only data sourcing/layout input changes as required.
- FTS5 or a custom full-text search index in v1. Search uses cancellable SQL queries with page windows; FTS can be added later if profiling shows it is needed.
- Changing delete behavior on network volumes or adding new file operations.

## Current architecture constraints found in the code

- `FileSystemDoc` owns a root `FSItem`, selected item, zoom stack, kind statistics dictionary, lazy item caches, and scan errors/skips. It mutates the `FSItem` tree directly for refresh and trash/delete.
- `DirectoryScanner` traverses with `fts_read` and currently builds `FSItem` nodes, sets kind names from UTI/extension caches, computes post-order totals, then builds `FileKindStatistic` entries.
- `FilesOutlineViewController` is an `NSOutlineView` data source calling `childCount`/`childAtIndex:` synchronously on `FSItem`.
- `TreeMapViewController` is a `TreeMapView` data source. `TMVItem.layoutChilds` currently materializes arrays of **all immediate children** (`childItems`, `weights`, `rows`, `childWidths`) of every rendered node before deciding which child rectangles are at least 1 pt; rendered renderers are already pruned by size and capped, but direct-child arrays are not bounded for huge single directories.
- `SelectionListController`/`SelectionListTableController` use `GenericArrayController` + `FSItemIndex`, which collect item sets/arrays and build in-memory indexes; kind collections are currently built lazily from the tree.
- `FileKindsTableController` binds to `FileSystemDoc.kindStatistics`/array controllers; kind statistics are scoped to the zoomed item and rebuilt in memory on zoom/option changes/mutations.
- `FSItemChange` notifications carry `FSItem *` pointers (`parent`, `item`, old/new items) consumed by outline and treemap controllers.
- `MainWindowController`, `InfoPanelController`, drag/drop, Quick Look, Open With, and trash code read display properties from `FSItem` and use its `fileURL`/`path`.

Because the live UI is synchronous AppKit data-source code and `FSItem` is referenced across the app, replacing it requires new asynchronous data-source controllers and an immutable snapshot type, not just swapping storage behind `FSItem`.

## Approaches considered

### 1. Compact in-memory model (status quo plus more compaction)

Continue shrinking `FSItem`/names (arena, packed arrays) and keep kind/search caches lazy. Lowest code churn and no disk I/O, but memory still grows linearly and peak scan memory is fundamentally O(number of files). Rejected because it does not meet the goal for multi-million-file disks.

### 2. SQLite-backed lazy `FSItem` proxies

Scanner writes rows to SQLite; `FSItem` remains a live object but fetches children/paths lazily from an indexed store. Less UI controller churn than a full async rewrite, but synchronous DB calls behind AppKit data sources or hidden queries would couple UI responsiveness to disk/query latency, and implementing bounded async behavior for huge folders/treemap is awkward without still rewriting data sources. Rejected in favor of the explicit async approach below.

### 3. Full async SQLite data sources (chosen)

SQLite is the live scan store; scanner writes rows directly; UI data sources are rewritten around stable node IDs, immutable row snapshots, background queries, pagination, cancellation, and bounded tree-map snapshots. Existing controllers keep display/action code by using new lightweight `DIXNodeSnapshot` value objects (no parent/child graph). This gives predictable bounded memory and explicitly handles huge folders, at the cost of rewriting the model and data sources plus adapting controllers and tests.

## High-level architecture

### Components

1. **`DIXScanSchema` / `DIXScanID`**
   - Defines schema version, DDL, flags, and `typedef int64_t DIXNodeID` with reserved negative pseudo IDs for treemap free/other space.
2. **`DIXScanWriter`** (used on scan thread only)
   - Owns a dedicated `sqlite3 *` connection to a new temporary database file.
   - Creates schema, prepares insert/update statements, batches transactions, streams rows from FTS, writes meta/error/skipped/kind-stat rows, commits, closes, and returns a small `DIXScanResult` (DB URL, root ID, totals, errors/skips counts/summary, elapsed, failure/cancel status).
   - On cancel/failure/exception rolls back, closes, deletes the temp database directory.
3. **`DIXScanStore`** (per open document)
   - Owns the temp DB URL, a single SQLite connection, and a private serial `dispatch_queue_t` for all store operations after scan completion.
   - Exposes asynchronous methods (completion always delivered on main queue unless noted): fetch node snapshot by ID, fetch paged children of a parent with sort/view options, fetch subtree path/nearest-ancestor lookup, kind-statistics query for a zoomed node, paged search/selection queries, paged tree-map child lists, mutation transactions (remove/trash, refresh merge), error/skipped summary/detail queries.
   - Keeps connection settings bounded (`cache_size` around 8 MiB, temp store file, foreign keys on, `busy_timeout`); no queries run on the main thread.
   - Tracks a monotonic generation/cancellation token per operation; supports interrupting long SQLite reads (`sqlite3_progress_handler` + atomic cancel flag) so stale searches/zoom queries return promptly.
4. **`DIXNodeSnapshot`** (immutable UI value object; manual MRR)
   - Lightweight replacement for the read-only display/action surface of `FSItem`. It contains stable `nodeID`, `parentID`, raw/display name, full `path`, kind name, flags (folder/package/symlink-alias/inaccessible/special type), logical/physical/selected `sizeValue`, `childCount` (effective count supplied by query), `packageAncestorID`/`insidePackage` as needed by visibility helpers, and scan generation/version.
   - No `parent`/`childs` object pointers. It may lazily compute localized `displayName` from `path` with a transient URL (visible rows only), construct transient `NSURL`/file info, provide shared icon lookup, pasteboard helpers, and represent special free/other-space entries with negative IDs.
   - Snapshot objects exist only for rows currently held by a page, visible table/outline cells, treemap snapshot, selection, or pending action. Bounded caches may keep them for visible/recent rows; no global all-items cache.
5. **`FileSystemDoc`** (main-thread document facade/coordinator)
   - Owns scan lifecycle, `DIXScanStore`, zoom stack (node IDs + snapshots), selected snapshot/ID, view options, scan options, error/skip summaries, and current kind statistics (small value objects).
   - Provides async query methods to controllers (applying current view options and zoom scope), and owns generation/cancellation logic so callbacks from old queries are ignored after zoom/refresh/option changes.
   - Keeps existing notification/KVO names where practical (`DocKeySelectedItem`, `ZoomedItemChangedNotification`, `GlobalSelectionChangedNotification`, `FSItemsChangedNotification`, `ScanErrorsChangedNotification`, `ViewOptionChangedNotification`) with new payload objects based on IDs/snapshots.
   - Handles selection/zoom state transitions asynchronously: restoring/remapping selection and zoom stack by path after refresh, clearing or moving selection to parent/sibling after delete, and updating info panel/title.
6. **Async UI data sources/controllers**
   - New paged outline data source/controller replacing synchronous `childCount` calls.
   - New tree-map snapshot loader + updated `TreeMapView` data source protocol/driver.
   - New paged query controller for Selection List/search, and async kind-statistics loader for `FileKindsTableController`.
   - `MainWindowController` actions keep using immutable snapshots/IDs for primary/multi-selection and delegate mutations to `FileSystemDoc`/store.
7. **Change model**
   - Replace pointer-based `FSItemChange` payload fields with a new `DIXModelChange`/`DIXNodeChange` using `DIXNodeID`s and paths (types: remove, insert, replace, move, reload, batch). Notifications tell controllers which parent/zoomed nodes/paths changed; controllers reload/invalidate affected pages/snapshots asynchronously rather than mutating a shared tree.

### Threading and callback rules

- All `sqlite3` calls for a live document run on `DIXScanStore`'s serial queue. During initial/staging scans the writer uses its own connection on the scanner thread; live UI does not query that staging DB.
- Store APIs take completion blocks, store results in immutable objects, then `dispatch_async(dispatch_get_main_queue(), ...)` to deliver. Callbacks carry/check the document's generation and operation token; stale completions are dropped.
- Long-running queries (search/kind aggregation/large page sort) install a SQLite progress handler that checks a per-operation atomic cancellation flag and the document generation; cancellation calls `sqlite3_interrupt` or lets the progress handler abort. `NSOperationQueue`/dispatch queues use userInitiated QoS for interactive fetches.
- `FileSystemDoc` is main-thread confined. Controllers never retain raw `sqlite3*` handles or block on semaphores.
- `DIXScanStore` close cancels pending operations, closes the connection on its queue, and deletes the temp database files; document dealloc/close and app termination clean up. Temp databases live under a per-document UUID directory in `NSTemporaryDirectory`; stale temp directories from crashed sessions can be purged safely on launch.

## SQLite schema (v1)

Database is per document, UTF-8, temporary, `journal_mode=OFF`/`synchronous=OFF` with batched transactions for scan speed (crash durability is not required for temp scan data), then used read/write on the serial store queue. Schema version stored in `PRAGMA user_version`/`meta`.

```sql
PRAGMA foreign_keys = ON;

CREATE TABLE meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
-- keys: root_path, root_id (1), total_files, total_folders, total_bytes,
--       elapsed, scan_physical_size, scan_show_packages, schema_version, next_id

CREATE TABLE kinds (
    id INTEGER PRIMARY KEY,
    name TEXT NOT NULL UNIQUE
);

CREATE TABLE nodes (
    id INTEGER PRIMARY KEY,
    parent_id INTEGER REFERENCES nodes(id) ON DELETE CASCADE,
    name TEXT NOT NULL,             -- raw filename (filesystem bytes converted UTF-8)
    path TEXT NOT NULL,             -- full absolute path, denormalized for display/search/selection
    kind_id INTEGER NOT NULL REFERENCES kinds(id),
    flags INTEGER NOT NULL,         -- folder/package/symlink-alias/inaccessible bits
    logical_size INTEGER NOT NULL,  -- file st_size for files; sum of children for folders/packages
    physical_size INTEGER NOT NULL, -- file st_blocks*512; sum of children for folders/packages
    child_count INTEGER NOT NULL DEFAULT 0, -- raw immediate child count
    package_ancestor_id INTEGER,    -- nearest ancestor package id (NULL if none)
    inside_package INTEGER NOT NULL DEFAULT 0 -- 1 if any ancestor is a package
);

CREATE UNIQUE INDEX idx_nodes_path ON nodes(path);
CREATE INDEX idx_nodes_parent ON nodes(parent_id);
CREATE INDEX idx_nodes_kind ON nodes(kind_id);

CREATE TABLE kind_stats (
    kind_id INTEGER PRIMARY KEY REFERENCES kinds(id),
    -- Precomputed whole-root aggregates for both package-visibility and size modes.
    count_all INTEGER NOT NULL DEFAULT 0,
    logical_all INTEGER NOT NULL DEFAULT 0,
    physical_all INTEGER NOT NULL DEFAULT 0,
    count_no_pkg INTEGER NOT NULL DEFAULT 0,
    logical_no_pkg INTEGER NOT NULL DEFAULT 0,
    physical_no_pkg INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE scan_errors (
    id INTEGER PRIMARY KEY,
    path TEXT NOT NULL,
    reason TEXT NOT NULL
);

CREATE TABLE skipped_paths (
    id INTEGER PRIMARY KEY,
    path TEXT NOT NULL
);
```

Notes:
- `meta.root_id` is always `1`; root row uses `parent_id NULL`, full path in `path`, and its basename in `name`. Child paths are produced from FTS path strings and are unique within a scanned tree.
- Node IDs are assigned in pre-order using a `meta.next_id` allocator (not reused after deletes). Subtree mutations use `path` prefix queries (with escaped prefix / range support) or recursive parent queries; foreign keys/indices support cascade cleanup. Refresh/staging merges remap staging IDs to newly allocated live IDs so IDs of untouched nodes never change.
- Moving a node whose trash destination is still inside the scanned tree updates its `parent_id` and rewrites the moved root and descendant `path` values by replacing the old path prefix with the new trash path prefix (including re-indexing the unique path index), recomputes `inside_package`/`package_ancestor_id` for the moved subtree when the new parent changes package context, and updates ancestor totals/child counts. If `package_ancestor_id` values inside the subtree point at moved nodes, they remain valid IDs; if moving into/out of a package, update them from the new parent context. Destination lookup and overlap checks use path queries and must reject moving an item into its own subtree.
- Flags are bitfields: directory, package, symlink/alias, inaccessible, and view-independent type bits; special free/other-space entries are not stored in `nodes` (negative pseudo IDs in snapshots).
- Folder `logical_size`/`physical_size` are finalized when FTS reports `FTS_DP` (post-order) by accumulating children values on the scanner's stack; this preserves both totals needed for the physical/logical toggle and package-as-file sizes. Directory itself is not counted as a file in kind stats; package rows are counted as one file in hidden-package mode only when they are not inside another package and are not the zoomed root.
- `package_ancestor_id` + `inside_package` let queries evaluate package visibility/inaccessible rules and scoped kind stats for zoomed subtrees. A single document-level helper defines node visibility/node-vs-file semantics for a given zoomed node and `showPackageContents` value.
- `kind_stats` precomputes whole-root aggregates during scan (scanner maintains small per-kind accumulators, one SQLite row per kind) for both size modes. For a zoomed subtree other than root, kind statistics are computed asynchronously by a scope-aware SQL aggregate over the subtree (using path/package visibility rules), cached per zoomed node/option set until a mutation invalidates it. The kind table has only a few hundred rows, so UI loading is small.
- Search matches name/path/kind scope with SQL `instr`/custom case-fold function (registered SQLite scalar function using Foundation lowercase to preserve Unicode case-insensitivity) or a future FTS table; no extra all-items memory index and no persistent lowercase columns in v1. Queries are paged (`LIMIT`/`OFFSET` or keyset), cancellable, and run off-main.
- Errors and skipped paths are stored in tables; `FileSystemDoc` exposes counts and async paged detail/summary for the scan-issues UI (and keeps only small cached summary counts if desired).

## Scan pipeline

1. `FileSystemDoc readFromFile:` prepares a temp DB directory/URL and starts `DirectoryScanner` on a background queue with a `DIXScanWriter` (schema created, prepared statements, initial transaction, `meta` root options).
2. Scanner uses the existing FTS traversal/detection logic (mount skipping, firmlinks, symlinks/packages, exclusions, inaccessible handling, progress snapshots) but instead of allocating `FSItem`s:
   - maintains a C/NSMutable stack of open folder entries (`nodeID`, logical/physical sums, child count, package context);
   - inserts one row per item in small batches (prepared statement, e.g., every ~4,096 rows or 50–100ms; commit/begin transaction) and pushes/pops folder IDs on FTS events;
   - on `FTS_DP`, updates the folder row's accumulated totals/child count; on root completion writes `meta` totals;
   - on error/skip, inserts `scan_errors`/`skipped_paths` and marks inaccessible folder rows;
   - resolves kind names via existing UTI/extension caches (`kinds` table cache in memory) and accumulates `kind_stats` counters in a small dictionary keyed by kind ID;
   - publishes throttled `ScanProgress` as today.
3. Cancellation checks the scanner atomic flag between FTS entries and before commits; cancel/failure closes and deletes the temp directory, returns cancelled/failed result, leaves no document/store/model behind.
4. On success writer commits, closes its writer connection, and returns `DIXScanResult` with DB URL/root ID/totals/errors summary options. `FileSystemDoc` opens `DIXScanStore` on its serial queue, adopts root metadata/kind stats/totals, clears old store/database, and swaps to the new generation. Initial scan still uses the progress panel; no UI queries occur until scan completes.
5. Refresh uses the same scanner/writer into a **staging SQLite database** for the target folder (progress/cancel unchanged). On success `DIXScanStore` runs one transaction on the live DB: deletes old target subtree rows, inserts staging root/descendants with remapped IDs and target parent, updates ancestor logical/physical totals, adjusts kind stats via aggregate/subtraction, commits. On cancel/failure staging DB is deleted and live rows are untouched.

## UI data sources

### Outline (`FilesOutlineViewController`)

- Replace synchronous `NSOutlineView` data source over `FSItem` with a paged async data source/controller.
- Outline items are `DIXNodeSnapshot` objects backed by node IDs; expanded state is tracked by node ID. Each folder expansion requests a page of children (starting 256 rows) from `FileSystemDoc`/store.
- `numberOfChildrenOfItem:` reports loaded children plus one loading placeholder when more pages exist, or uses a bounded virtual/paging scheme; `child:index:` returns loaded snapshots/placeholder synchronously. Fetching a page completion updates the loaded array on main and calls `reloadItem:...` to replace placeholder/reveal rows. Scrolling near the end of a large folder requests the next page; unreached pages are not loaded.
- Effective child count/expansion honors package rules and the current zoomed root (a zoomed package root displays its children even when package contents are otherwise hidden).
- Store sort order for children matches existing size-descending/default behavior (with a defined filename collation for ties); if outline supports column sorting, sort descriptors are passed to store queries or applied to loaded pages with a clear policy. (Existing outline column sorting is preserved where present.)
- Selection/drag/drop/menus/actions retain snapshot objects for selected rows; reloading pages replaces snapshots for affected row ranges and restores selection by node ID/path where possible.
- `MainWindowController`/document selection KVO continues to receive the primary selected `DIXNodeSnapshot`; multi-selection comes from outline controller snapshots.

### Tree map (`TreeMapViewController` + TreeMapView)

- Replace the `FSItem`-tree data source with an immutable **bounded tree-map snapshot** built off-main by a loader:
  - For the zoomed root and each rendered node, query children sorted by effective weight (`sizeValue`) with a cap (initial constant, e.g., top 4,096 children by selected size). If `childCount > cap`, include a synthetic aggregate remainder block representing the count/size of omitted children. Nodes with no remaining real children become leaves.
  - **Synthetic aggregate block semantics (design call):** the remainder block is a leaf-like visual placeholder that is not selectable, activatable, zoomable, draggable, or included in keyboard/VoiceOver traversal; mouse clicks on it do not change selection/context-menu actions. It is not highlighted by kind highlight/legend (always uses neutral other-space styling) and has no file-kind color. When large enough for a label it shows a localized `"%lu smaller items"` label and its tooltip shows the localized count plus formatted total size (`"%lu smaller items (%@)"`). Because it is synthetic, it is excluded from `DIXNodeSnapshot` identity/actions and represented by a distinct treemap descriptor flag; outline and selection list expose all real omitted items. Zooming into the folder or changing bounds rebuilds the snapshot using the new top-K children.
  - Only expand a node's descendants into the snapshot when its calculated rectangle can be at least 1 pt in the current view bounds, so snapshot size is bounded by visible blocks and existing `maxRenderers` cap rather than total disk nodes. Free/other-space special items are injected as synthetic pending nodes under the zoomed root when enabled.
  - Layout math needed to determine visible child rectangles is run on the loader/background queue using immutable node descriptors (extract/expose a pure layout helper from TreeMapView/TMVItem or refactor TMVItem to operate on snapshot descriptors). The finished snapshot (snapshots + kind/color info + synthetic blocks) is handed to `TreeMapViewController` on main and assigned to TreeMapView.
  - For typical small trees where all children fit under the cap and visible bounds, visual output matches the current treemap. For giant flat folders, the cap/aggregate block is an explicit, documented approximation of unrenderable tiny blocks; outline/search retain access to all items.
- TreeMapView data source methods (`child:ofItem:`, `isNode:`, `numberOfChildrenOfItem:`, `weightByItem:`, labels/colors/tooltips) become synchronous reads against the immutable snapshot; reloads/resizes/zooms trigger background snapshot rebuilds (debounced/cancelled) and then `reloadData`/animation.
- Zoom: `FileSystemDoc` updates zoom stack with the target `DIXNodeSnapshot`; tree map loads a snapshot rooted at the new zoomed node. Keep zoom animation when feasible by loading before invoking `reloadAndPerformZoomIntoItem:` with the snapshot path, or fall back to a normal reload if loading is slow/cancelled. Keyboard/VoiceOver actions and legend/highlight use the same snapshot IDs/kind names.
- Hover tooltip/status/size/color uses snapshot fields (`path`, `kindName`, `sizeValue`, flags); special items use snapshot special type.

### Selection list, search, and kind statistics

- Retire `FSItemIndex`, `GenericArrayController`-based all-item collection, and in-memory lazy NSSets for the Selection List. Replace with a paged query controller backed by SQLite:
  - The Selection List table shows files for the selected kind (or all files) within the current zoomed scope, respecting `showPackageContents` and size mode. Queries use implicit sort descriptor (size descending, then filesystem-name collation) and support table column sorting via ORDER BY on available columns.
  - Search filters name/path/kind/all with the search scope menu, using debounced `setSearchString:` behavior, generation tokens (discard stale results), background cancellation/progress state, and page windows (`LIMIT`/keyset + a bounded page cache with placeholders; no full result array for huge results).
  - **No upfront exact total count:** paged queries fetch `pageSize + 1` rows to determine `hasMore` and return a page plus `hasMore` (not a full-table `COUNT(*)`, which would be a second full scan for search). Selection List table row count is the number of loaded rows plus one loading-placeholder row while `hasMore` is true; scrolling near the end loads/appends the next page (or slides a bounded page window with placeholders), and a new search/sort/kind selection resets the query. The UI does not require an exact result total before showing first results. Outline children have an exact `child_count` on the parent row, so outline pagination can report exact counts while still loading pages lazily.
  - Rows are `DIXNodeSnapshot` objects; selection, drag/drop, Quick Look, reveal, and trash actions work from snapshots/IDs. Mutations invalidate the query or reload affected pages.
- Kind statistics sidebar (`FileKindsTableController`) loads `FileKindStatistic` value objects asynchronously from `DIXScanStore` (root `kind_stats` table fast path; zoomed subtree SQL aggregate otherwise), scoped to the zoomed item and options. It updates the table via notification/KVO when zoom, options, or mutations complete. Selection of a kind drives the Selection List query; treemap highlight/legend still uses kind names/colors. The kind rows are lightweight (no item sets).
- View option changes (`showPhysicalFileSize`, `showPackageContents`) update document options, bump generation/invalidate caches, and trigger async reloads of outline/treemap/kind stats/selection queries without rescanning.

## Mutations and document state

### Selection, zoom, document metadata

- Document stores zoom stack entries as `DIXNodeSnapshot`/node ID pairs and selected snapshot/ID; `zoomedItem` snapshot is available synchronously for title/tooltips, refreshed asynchronously from store when needed.
- `windowTitleForDocumentDisplayName`/`displayName` use zoomed snapshot `displayName`/`path` and selected-size value once available; `InfoPanelController`, Quick Look, Copy Path/Info, Reveal in Finder, Open With, drag/drop use snapshot `path`/transient `fileURL`/kind/size/flags.
- `FileSystemDoc` KVO/completion callbacks deliver root/zoomed/selection/kind-stat updates on main; old generation callbacks are ignored.

### Trash / permanent delete

- Existing MainWindowController gathers selected `DIXNodeSnapshot`s and URLs, validates against zoomed item, determines local vs network permanent deletion, and runs filesystem operations off-main using existing `moveItemAtURLToTrash`/`DirectoryDeleter` progress/cancel flow.
- **Preserve existing partial-batch and partially-deleted-network-item behavior:**
  - Outcomes are applied as a batch of *successful* items (local trashed and permanently deleted). For each successful item, store mutation either performs a **move** (when the resulting trash URL's parent directory exists in the scanned tree and is not the item/inside it) or a **removal** (subtree deleted from scanned tree). Move rewrites parent/path/package ancestry for the subtree and keeps kind stats unchanged; removal deletes subtree rows, updates ancestor totals/counts, and adjusts kind stats. A single transaction commits the applied subset and returns parent/ancestor snapshots plus move/remove change records.
  - After applying successes, any item with `partialDeletion` (a failed or cancelled network permanent delete that removed some descendants from disk) is queued for an asynchronous **targeted subtree refresh** using the same staging-refresh pipeline described under Refresh (serialized after the batch mutation, without blocking main thread). Its rows/statistics are replaced with the current on-disk state; this mirrors the current app calling `refreshItem:` for partially deleted items.
  - Items that were not attempted due to cancellation/remaining count or failed without deleting anything keep their existing rows unchanged. Both success notifications and each completed partial refresh notify controllers; selection/kind stats/zoom are remapped after each mutation.
  - Errors/status summary alert behavior, Reveal in Trash, and confirmation text remain as today. Selection is cleared or moved to the nearest surviving parent/sibling; if the selected item was moved within the tree (trash destination inside scanned tree), selection follows its new snapshot path. Zoom stack entries are remapped by path after moves/partial refreshes; deleting the zoomed root itself remains prevented by existing validation.

### Refresh

- Target can be zoomed item or nil (current behavior) or explicit selected folder; target snapshot path and node ID captured. Existing existence check: if target path vanished, walk parent path snapshots async or query store; preserve informational alert behavior.
- Scan target with same engine into staging DB; progress sheet/cancel; on cancel/failure delete staging and leave all live rows/selection/zoom/kind stats unchanged.
- On success store merge transaction replaces target subtree (root refresh preserves root ID 1 by updating root row and replacing descendants; subfolder refresh inserts new subtree IDs under existing parent, deletes old subtree rows first, updates ancestors). Document then asynchronously restores selection by old selected path (or nearest surviving ancestor) within new zoomed scope, remaps zoom stack paths to new node IDs/snapshots, invalidates caches, posts replace/reload change + selection/zoom notifications. Tree map/outline/selection views reload from store.
- Search/selection list queries invalidated by generation; kind stats refreshed for current zoomed node.

### Scan errors/skipped and exclusions/presets

- Presets/exclusions continue to feed `ScanSettings` into scanner; excluded subtrees are skipped and recorded in `skipped_paths` with counts; unreadable folders produce error entries/inaccessible flags. `FileSystemDoc` exposes counts/summaries and async detail fetch for the titlebar warning sheet; `FilesOutlineViewController` labels inaccessible snapshots.
- Scan files can contain arbitrary SQL-reserved characters (`'`, `%`, `_`, quotes, Unicode, newlines); all values use bound parameters, never string concatenation. Tests cover filenames with SQL-significant characters and Unicode.

## Memory, performance, and budgets

- **Scanner:** node/item memory is O(depth + small caches), not O(items). Explicitly avoid retaining names/rows in ObjC collections; use prepared SQLite statements and C/stack buffers for open folders; bound UTI/kind caches and error/skip summary memory (e.g., counts plus capped/DB-backed details). Reuse existing autorelease-pool batching so progress messages do not accumulate.
- **Store:** `cache_size` bounded (starting ~8 MiB, tunable), temp store file; single connection serialized queue; prepare/cache statements per connection; batch transaction insert speed targeted so scanning stays competitive with the current FTS baseline and remains CPU/IO bound rather than SQLite-bound.
- **UI:** outline child pages, selection/search page cache, and treemap snapshot caps are bounded by visible/loaded view state, not total nodes. A typical open scan should keep model/snapshot overhead in tens of MB; tests/benchmarks measure `malloc` live bytes and physical footprint for a generated multi-100k-file tree and assert memory does not scale linearly like the old tree (adjusting absolute thresholds to measured baseline).
- **Disk:** temp DB stores one row per item plus indexes/denormalized paths; expected disk on the order of ~100–250 bytes/item (multi-million-file scans can need hundreds of MB of scratch disk). Document this in README/help if relevant; clean up temp files reliably. If disk usage is unacceptable in measurements, path denormalization/search columns can be revisited in a follow-up before shipping.
- **Performance targets:** scan + SQLite insert should preserve the fast FTS traversal behavior (benchmark test against legacy reference walk or baseline; no per-item ObjC string/object churn). UI interactions must never block the main thread on SQLite; page latency handled asynchronously with visible loading state; tree map snapshot rebuilds debounced/cancelled.

## Testing strategy

- **Store/schema tests:** schema creation/version, parameter binding with SQL-significant/Unicode names, insert/meta totals, root/child counts, kind stats accumulators/modes, error/skip tables, temp cleanup on close/cancel/failure, interrupted queries.
- **Scanner tests:** adapt existing model tests to inspect SQLite rows/snapshots rather than FSItem tree: metadata parity (names, paths, kinds, logical/physical sizes, folder/package/symlink-alias/inaccessible flags, hidden/unicode/extensionless files, root behavior), exclusions/skips, progress phases/counts/monotonic/cancel, cancellation leaves no DB/document, configurable SQLite bulk-insert performance.
- **Async store tests:** deterministic `XCTestExpectation`/main-queue-completion helpers; paged children (ordering, page boundaries, total count), nearest ancestor/path lookups, scoped kind stats for zoomed root/package/subfolder and both package/size options, cancellation/stale generation, search paging/sort/filters/SQL-injection-safe strings, tree-map top-K+aggregate snapshot queries.
- **Document/mutation tests:** refresh success (size/add/remove/selection/zoom remap, parent totals/kind stats, notifications) and cancel preserving all live rows/state; single/batch trash/delete updates rows/ancestors/kind stats/selection/notifications; refresh staging merge ID remap and atomic failure rollback; view-option toggles; errors/skips summary; async ordering (no main-thread DB).
- **Memory/performance regression tests:** gated benchmark measuring live malloc/footprint per item for a generated 50k/100k fixture against explicit budgets, and scanner throughput baseline; keep existing DirectoryDeleter/pasteboard/app-cache tests where still applicable; remove obsolete FSItem-tree/index/lazy-set tests.
- **UI smoke checklist (manual):** open large fixture with SQLite temp DB, observe progress/cancel; expand/scroll huge outline pages; treemap zoom/labels/keyboard/VoiceOver/legend/highlight/free+other space; Selection List kind switching/search/sort/cancel; kind stats on zoom/option toggle; refresh cancel/success; trash single/bulk and Reveal; Errors/Skipped sheet; dark mode; drag/drop/Quick Look/Open With/Copy; verify temp DB deleted on close and memory stays bounded.
- CI continues to build TreeMapView, run model tests before Release, build universal app, verify signatures/checksums; add `libsqlite3` linkage to app + test targets and any needed fixtures without destructive user-data tests.

## Delivery outline (for planning, not the detailed task plan)

1. Add `libsqlite3` linkage, schema/writer/store primitives, scanner streaming writer + row/meta parity tests and memory benchmark; keep old path temporarily buildable/testable if possible.
2. Add `DIXNodeSnapshot`, async `FileSystemDoc` facade/store queries, document scan adoption/progress/cancel, view options, special items, and snapshot helpers (icons/pasteboard/fileURL).
3. Rewrite outline data source for paged async children + selection/drag/actions; adapt MainWindowController/InfoPanel/quick actions/title.
4. Add bounded async tree-map snapshot loader and update TreeMapView data source/zoom/reload behavior.
5. Replace selection list/search/kind statistics with paged SQLite queries and async kind-stat loading; remove FSItemIndex/GenericArrayController/lazy set paths.
6. Implement staging refresh merge and trash/delete transactions + ID-based change notifications; update selection/zoom restoration and cleanup/notification tests.
7. Remove legacy in-memory `FSItem` tree/scanner paths, update localization/README/accessibility notes, run full tests/Release/signature/smoke checks, and clean up temporary artifacts.

## Risks and mitigations

- **AppKit async outline complexity:** placeholders/reloads and expansion state can cause visual jitter; mitigate with a dedicated paged outline data source, stable snapshot objects, explicit loading rows, and manual smoke/UI tests.
- **Treemap semantics for huge folders:** top-K + aggregate remainder changes display for tiny blocks; document it, tune cap, preserve zoom/selection/legend behavior, and verify typical trees match pixel layout.
- **SQLite scan speed:** per-row inserts can be slow if transactions/statements are wrong; mitigate with prepared statements, batching, minimal indexes during load (build secondary indexes after bulk insert if needed), and benchmark against baseline.
- **Disk usage/lifecycle:** temp DBs can be large; calculate/GC cleanly in per-document temp directory, cancel/delete on all exit paths, purge stale temp directories on launch; document scratch disk requirements.
- **Async stale state:** zoom/refresh/delete/query races; mitigate with document generation tokens, per-operation cancellation, store serial queue, main-thread-only UI/document mutation, and tests for late callbacks.
- **Scope/size:** this is a substantial rewrite touching model, controllers, TreeMapView data sourcing, tests, and CI linkage; staged slices and keeping old/new behavior comparable via parity tests reduce risk.

## Decisions made in this design

- Use **system `libsqlite3`** linked into app and tests; no third-party database wrapper.
- Use a **temporary per-document SQLite file**, not persisted archives, for v1.
- Use a **single serialized store queue/connection** for live reads/writes; scanner writer has its own connection; all completions on main.
- Store **full path per node** (denormalized) in temp DB to make paging/display/selection/mutations/search straightforward; accept temp disk tradeoff and revisit if measured disk cost is excessive.
- Use finite **page sizes/caps and top-K treemap aggregation** so UI memory stays bounded for pathological folders.
- **Preserve partial batch deletion semantics:** apply successful items immediately, support move-if-trash-destination-is-inside-scanned-tree, and asynchronously refresh any items whose permanent deletion partially removed descendants.
- **Treemap remainder block is non-interactive neutral placeholder:** non-selectable/activatable/zoomable/draggable/accessible, not kind-highlighted, localized `"%lu smaller items"` label and count+size tooltip; distinct treemap descriptor flag.
- **Selection list/search has no upfront total count:** paged query returns page + `hasMore`; table uses loaded rows plus a loading placeholder row while more pages exist; outline uses exact `child_count` from rows but still loads pages lazily.
- Preserve existing user-facing features, notifications where practical, localization parity, accessibility, universal Release build, and CI test gate.

## Open items for builder/planning

- Exact SQL for scoped kind-stat queries (zoomed package/subfolder + package visibility) and exact ancestor/size update queries for subtree delete/refresh.
- Final page/top-K/cache constants and whether outline/selection support arbitrary column sorting through SQL or loaded-page sorting.
- How to share/extract TreeMapView layout math on background without breaking existing TMVItem rendering/animation code.
- Whether existing `FSItemChange` class is replaced or adapted to ID-based payloads versus a new change class (keep notifications compatible).
- Exact localized strings for the treemap remainder label/tooltip (en/de/es/fr parity is required).
