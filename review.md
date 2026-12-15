# Code Review — Disk Inventory X (`feat/next-improvements`)

> **Resolution status (2026-12-16):** All 30 findings in this report were addressed in follow-up changes on `feat/next-improvements`. Key fixes include guarded mount/volume deletion with `FTS_XDEV`, ownership/leak fixes in refresh/delete/split layout, restored exclusion editor and persistence semantics, live preference propagation, transactional trash outcome reporting, lazy/pruned treemap layout and accessibility keyboard support, snapshot-based async search, shared/async icon and Open With caching, localization parity (184 runtime keys verified in en/de/es/fr), and CI least-privilege/final checksum handling. Verification: 26 model tests pass, universal Release build passes, dark-mode GUI smoke passed.

> **Date:** 2026-12-16  
> **Reviewer:** Adversarial multi-role subagent panel + lead verification  
> **Stack:** Objective-C · AppKit · manual MRR · Xcode · FTS scanner/deleter  
> **Range:** `main` (`b796b45`) ... `feat/next-improvements` (`91fc8f3`), 103 files, +11,638 / -864  
> **Verdict:** **NO-SHIP** until data-safety/memory-corruption issues are fixed  
> **Risk Score:** 🔴 Critical: 4 | 🟠 High: 15 | 🟡 Medium: 11 | 🟢 Low: 0 (see ponytail list)

---

## Static Analysis

`git diff --check main...HEAD` reports only trailing whitespace in several added lines.

`xcodebuild ... analyze` result: **ANALYZE SUCCEEDED** with analyzer warnings. Verified real warnings introduced by this branch:

- `MainWindowController.m:219` — copied `subviews` array leaked.
- `MainWindowController.m:263` — over-release of autoreleased pane controllers (`selectionController`, `kindsController`, lines 260/276).
- `DirectoryScanner.m:23` — fallback string over-autoreleased on non-UTF-8 bytes.
- `DirectoryScanner.m:296` — package UTI cache use-after-release.
- `DirectoryDeleter.m:20` — fallback string over-autoreleased on non-UTF-8 bytes.
- `DirectoryDeleter.m:246/253` — error object double-release (not reported by analyzer; verified by inspection).
- `AppsForItem.m:160` — `cacheKeyForURL:` declared in a category interface but implemented in the main `@implementation` (compiler warning; runtime works).

Verified analyzer false positives / pre-existing warnings:

- `FilesOutlineViewController.m:416` (`newOutlineParent`) — out-parameter receives an unretained existing parent; no ownership transfer.
- `FSItem.m:211,216,761` — pre-existing unchanged; analyzer cannot prove weak-parent/ivar ownership.
- `FSItem.m:1205,1209,1217` — pre-existing DEBUG-only block shifted by the diff.
- `FSItem.m:641` — pre-existing dead store; `ignoreCreatorCode` is never read (the preference itself is dead in Finding 11).
- `NSURL-Extensions.m:376` — pre-existing line shifted by the diff.

---

## Executive Summary

The branch adds substantial functionality, but adversarial review found four ship-blocking ownership/data-safety defects and several broken user flows. The most dangerous are recursive deletion that can cross mount points or target volume roots, a dangling `_rootItem` after Refresh All, an over-released `NSError` on any network delete failure, and over-released split-view pane controllers. Core features are also functionally broken: saving scan exclusions discards edits, selecting any file globally dims the treemap, and Preferences changes do not apply to open windows despite the accessibility help claiming they do. Performance and concurrency issues remain on large trees, and several accessibility/localization promises are not implemented.

---

## Findings

| # | Severity | Category | Location | Title |
|---|----------|----------|----------|-------|
| 1 | 🔴 Critical | Destructive ops | `DirectoryDeleter.m`, `DirectoryScanner.m`, `MainWindowController.m` | Recursive delete crosses mounts / can target volume roots |
| 2 | 🔴 Critical | Memory safety | `FileSystemDoc.m` | Root refresh creates dangling `_rootItem` and stale lazy kind cache |
| 3 | 🔴 Critical | Memory safety | `DirectoryDeleter.m` | Error object over-released on delete failure |
| 4 | 🔴 Critical | Memory safety | `MainWindowController.m` | Autoreleased split-view pane controllers over-released |
| 5 | 🟠 High | Broken feature | `PrefsPanelController.m`, `MyDocumentController.m` | Exclusion editor saves pre-modal text |
| 6 | 🟠 High | Model correctness | `DirectoryScanner.m` | Root scan double-counts `/System/Volumes/Data` |
| 7 | 🟠 High | Memory safety | `DirectoryScanner.m`, `DirectoryDeleter.m` | Non-UTF-8 fallback over-release and package UTI use-after-release |
| 8 | 🟠 High | State corruption | `FileSystemDoc.m`, `TreeMapViewController.m` | Refresh after deleted zoomed item corrupts zoom stack |
| 9 | 🟠 High | Data integrity | `FileSystemDoc.m`, `FSItem.m` | Trash rename collision / stale descendant `fileURL` |
| 10 | 🟠 High | UI regression | `FileKindsTableController.m`, `TreeMapViewController.m` | Selecting any file highlights its kind and dims treemap globally |
| 11 | 🟠 High | Broken feature | `FileSystemDoc.m`, `PrefsPanelController.m`, `MainWindowController.m` | Preferences do not apply live; dead controls |
| 12 | 🟠 High | Edge-case input | `ScanSettings.m` | Cannot clear default exclusions; `?`/`*` pattern matches root component |
| 13 | 🟠 High | Data integrity / UX | `MainWindowController.m` | Bulk delete summary lies about local/network outcomes and omits cancelled items |
| 14 | 🟠 High | Accessibility | `TreeMapViewController.m`, `TreeMapView.m` | Treemap help promises unimplemented keys; folders/legend excluded from AX |
| 15 | 🟠 High | Concurrency / perf | `SelectionListController.m`, `FSItemIndex.m`, `FSItem.m` | Search restarts indexing per token, exposes stale results, races live FSItems |
| 16 | 🟠 High | Performance | `TMVItem.m`, `TreeMapView.m` | Eager renderer tree for every item before layout culling |
| 17 | 🟠 High | Performance | `DirectoryScanner.m`, `FileSystemDoc.m` | No per-entry autorelease pool during scan |
| 18 | 🟠 High | Performance | `FileSystemDoc.m`, `SelectionListController.m` | Full-tree kind/item statistics built synchronously on main thread |
| 19 | 🟠 High | Performance | `FSItem.m`, `AppsForItem.m`, `MainWindowController.m` | Main-thread resource/LaunchServices lookups in hot paths |
| 20 | 🟡 Medium | Memory leak | `MainWindowController.m`, `TreeMapViewController.m` | Copied subview snapshots leaked |
| 21 | 🟡 Medium | Concurrency | `FSItem.m`, `NSURL-Extensions.m` | Unsynchronized process-global caches/counters |
| 22 | 🟡 Medium | Model correctness | `DirectoryDeleter.m`, `DirectoryScanner.m`, `FileSystemDoc.m` | Post-delete `lstat` error treated as success; root unreadable flag lost |
| 23 | 🟡 Medium | State loss | `RecentLocations.m` | Reading recent locations prunes offline paths from defaults |
| 24 | 🟡 Medium | Accessibility | `LoadingPanelController.m`, `MainWindowController.m` | Delete progress announced as scan; Selection List pane label dropped |
| 25 | 🟡 Medium | Localization / a11y / edge | `MainWindowController.m`, `FileSystemDoc.m`, `SelectionListTableController.m` | Scan-issues label/duplicate lines, hardcoded refresh alert, missing unreadable marker, UTF-16 truncation |
| 26 | 🟡 Medium | UX / data export | `FilesOutlineViewController.m` | Multi-select drag asserts and writes only first item |
| 27 | 🟡 Medium | Lifecycle / race | `MainWindowController.m`, `TreeMapView.m` | Event-monitor retain cycle; double-click bypasses zooming guard/legend |
| 28 | 🟡 Medium | Error handling | `MyDocumentController.m`, `FileSystemDoc.m` | Cancelling initial scan shows an error alert |
| 29 | 🟡 Medium | CI / release security | `.github/workflows/build.yml` | Workflow write permissions/secrets on PRs; checksum generated before DMG signing |
| 30 | 🟡 Medium | Performance | `DirectoryScanner.m`, `ScanSettings.m`, `FileSystemDoc.m`, `TreeMapView.m` | Per-entry exclusion matching, O(k·n) bulk trash model updates, per-draw label allocations |

---

## Detailed Findings

### 1 🔴 Critical — Recursive delete crosses mounts and can target volume roots

**Files:** [DirectoryDeleter.m](DirectoryDeleter.m) (`113-138`, `130`, `189`), [DirectoryScanner.m](DirectoryScanner.m) (`514-525`), [MainWindowController.m](MainWindowController.m) (`621-643`)

```objc
// DirectoryDeleter.m:115-130
NSString *rootPath = [_url path];
...
FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
// no FTS_XDEV, no st_dev check, no URL/root/volume-root validation
...
int result = isDirectory ? rmdir(entry->fts_accpath) : unlink(entry->fts_accpath);
```

```objc
// MainWindowController.m:637-641
for ( FSItem *item in candidates )
{
    if ( item != nil && item != [doc zoomedItem] && ![item isSpecialItem] )
        [valid addObject: item];
}
```

**Risk:** Scanning `/Volumes` includes mounted-volume roots as selectable folders; `selectedTrashableItemsInDocument:` does not reject volume roots, and `DirectoryDeleter` has no guard for non-file URLs, `/`, volume roots, or mount points. Permanent delete (`nonLocalCount > 0`) then recursively unlinks volume contents; without `FTS_XDEV`/`st_dev` checks it can also delete files on a filesystem mounted beneath the selected network folder.

**Fix:**
```objc
// DirectoryDeleter: reject unsafe roots before fts_open
BOOL isDir = NO;
if ( ![_url isFileURL] || rootPath.length == 0 || ![rootPath isAbsolutePath] ||
     [rootPath isEqualToString:@"/"] || [_url isVolume] )
{
    if ( error ) *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                             code:NSFileWriteUnsupportedSchemeError
                                         userInfo:nil];
    return NO;
}
// and guard traversal across devices:
FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL);
// also reject entries where fts_statp != NULL && fts_statp->st_dev != rootStat.st_dev
```
In `selectedTrashableItemsInDocument:`, reject `[item fileURL].isVolume` and validate candidates are inside the scanned document root; prune ancestor/descendant overlaps before deletion.

---

### 2 🔴 Critical — Root refresh creates dangling `_rootItem` and stale lazy kind cache

**File:** [FileSystemDoc.m](FileSystemDoc.m) (`741-753`, `759-763`, `842`)

```objc
FSItem *refreshedItem = [result.rootItem retain];
...
if ( _rootItem == item )
{
    FSItem *oldRoot = [[_rootItem retain] autorelease];
    [_rootItem release];
    _rootItem = refreshedItem;                 // no retain
    ...
    // lazy caches not invalidated
}
...
[refreshedItem release];                       // balances line 741; _rootItem now dangling
```

**Risk:** After Refresh All / root refresh, `_rootItem` is released when the autorelease pool/result is drained; next access is use-after-free. `_lazyKindItems`/`_lazyAllKindItems` still return old-tree objects; selecting them can mutate detached items.

**Fix:**
```objc
_rootItem = [refreshedItem retain];
[self invalidateLazyKindItems];
// keep [refreshedItem release] at end (balances the line 741 retain)
```
Also call `[self invalidateLazyKindItems]` in `readFromFile:` when installing a new tree, and add root-refresh tests.

---

### 3 🔴 Critical — `NSError` over-released on delete failure

**File:** [DirectoryDeleter.m](DirectoryDeleter.m) (`177`, `195`, `231`, `246`, `253`)

```objc
firstError = [DIXPOSIXError(err) retain];      // +1 retain, plus factory autorelease
...
if ( firstError != nil )
    *error = [firstError autorelease];          // queues another release
...
[firstError release];                           // drops +1; pool later drops twice
```

**Risk:** On any `DirectoryDeleter` failure (EACCES, short read, etc.), the caller receives a dangling `NSError *`. `DIXTrashOutcome` retains `_error` then reads it in the completion alert; crash at pool drain after partial deletion.

**Fix:**
```objc
if ( firstError != nil )
{
    if ( error != NULL )
        *error = firstError;                    // transfer one retained reference
    else
        [firstError autorelease];
}
// remove the unconditional [firstError release] after this block
```
Or retain/autorelease consistently once and keep `[firstError release]` only for the owned variable. Add a failure-path test with non-NULL `error`.

---

### 4 🔴 Critical — Autoreleased split-view pane controllers over-released

**File:** [MainWindowController.m](MainWindowController.m) (`99-120`, `238-261`, `266-277`)

```objc
static NSViewController *DIXMakePaneViewController(...)
{
    ...
    NSViewController *controller = [[[NSViewController alloc] init] autorelease];
    [controller setView: container];
    return controller;                          // autoreleased
}
...
NSViewController *kindsController = DIXMakePaneViewController(...);
NSViewController *selectionController = DIXMakePaneViewController(...);
...
[mainController release];
[selectionController release];                  // extra release
...
[kindsController release];                      // extra release
```

**Risk:** Each controller is autoreleased and retained by its `NSSplitViewItem`; the explicit extra releases drop the retain below the split item's ownership, leaving dangling view controllers after pool drain or on later layout updates (analyzer warning at line 263).

**Fix:** Delete `[selectionController release];` and `[kindsController release];`, keeping the `autorelease` ownership convention. Or return +1 from `DIXMakePaneViewController` and remove its `autorelease`; pick one convention.

---

### 5 🟠 High — Exclusion editor saves pre-modal text

**Files:** [PrefsPanelController.m](PrefsPanelController.m) (`183-200`), [MyDocumentController.m](MyDocumentController.m) (`305-326`)

```objc
[alert setAccessoryView: scrollView];
[scrollView release];
NSString *editedText = [[textView string] copy];   // copied BEFORE modal
[textView release];
NSModalResponse response = [alert runModal];
if ( response == NSAlertFirstButtonReturn )
    [ScanSettings setExcludedPatterns: [editedText componentsSeparatedByCharactersInSet: ...]];
```

**Risk:** Every Save re-applies the original patterns; user edits are silently discarded in both Preferences and File > Scan Presets > Edit Exclusions. MyDocumentController's duplicate also omits the text view's accessibility label/help.

**Fix:** Copy the string after `runModal` returns (keep the text view alive via the alert's retained scroll view), then parse; extract one shared helper in `ScanSettings`/UI utility and delete the duplicate. Add `accessibilityLabel`/`accessibilityHelp` in the shared helper.

---

### 6 🟠 High — Root scan double-counts `/System/Volumes/Data`

**File:** [DirectoryScanner.m](DirectoryScanner.m) (`514-526`)

```objc
if ( entry->fts_statp != NULL && rootDevice != 0 && entry->fts_statp->st_dev != rootDevice )
{
    BOOL isFirmlink = [[NSURL fileURLWithPath: fullPath] isFirmlink];
    if ( !isFirmlink )
    {
        skipDescendants = YES;
        fts_set(fts, entry, FTS_SKIP);
    }
}
```

**Risk:** Verified on this macOS: `stat -f %d /` and `/System/Volumes/Data` both return `16777233`. The check only skips when `st_dev` differs, so a Root Disk scan descends into `/System/Volumes/Data` and encounters the same data volume entries again (via firmlinks and/or the Data mount), inflating counts/sizes and potentially underflowing other-space totals.

**Fix:** Precompute the set of mounted volume roots / check `NSURLIsVolumeKey` and explicit mount-point paths (and always skip `/System/Volumes/Data` when scanning `/` or the sealed system volume) regardless of `st_dev`; preserve explicit firmlink handling only for intended paths. Add a root-scan fixture/guard test.

---

### 7 🟠 High — Non-UTF-8 fallback over-release and package UTI use-after-release

**Files:** [DirectoryScanner.m](DirectoryScanner.m) (`16-24`, `288-299`), [DirectoryDeleter.m](DirectoryDeleter.m) (`13-21`)

```objc
NSString *string = [[NSString alloc] initWithBytes: rep length: strlen(rep) encoding: NSUTF8StringEncoding];
if ( string == nil )
    string = [[NSFileManager defaultManager] stringWithFileSystemRepresentation: rep length: strlen(rep)];
return [string autorelease];                    // fallback already autoreleased
```

```objc
NSString *candidate = (NSString *)cfUTI;
if ( ![candidate hasPrefix: @"dyn."] )
    uti = candidate;
CFRelease(cfUTI);                               // may deallocate candidate
...
[_utiCache setObject: uti forKey: key];         // use-after-release
```

**Risk:** Scanning/deleting files with non-UTF-8 bytes (legacy HFS/ISO/archive/network filenames) over-releases the string and can crash. Package UTI cache insertion uses a CF string after `CFRelease(cfUTI)`, causing use-after-free for non-constant UTIs.

**Fix:**
```objc
// fallback helper
if ( string == nil )
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation: rep length: strlen(rep)];
return [string autorelease];
```
And insert `uti` into `_utiCache` before `CFRelease(cfUTI)` (or `[[candidate retain] autorelease]` before release), matching `fileUTIForExtension:`. Consolidate the two FSRep helpers into one and add invalid-byte filename tests.

---

### 8 🟠 High — Refresh after deleted zoomed item corrupts zoom stack

**Files:** [FileSystemDoc.m](FileSystemDoc.m) (`684-691`, `805-822`), [TreeMapViewController.m](TreeMapViewController.m) (`397-413`)

```objc
while ( item != nil && ![item exists] )
{
    if ( item == [self zoomedItem] )
        zoomedItemIsInvalid = YES;
    item = [item parent];
}
...
if ( zoomedItemIsInvalid )
{
    FSItem *newZoomItem = item;                 // old ancestor, may be in old zoom stack
    while ( [_zoomStack indexOfObjectIdenticalTo: newZoomItem] == NSNotFound && ... )
        newZoomItem = [newZoomItem parent];
    [self zoomOutToItem: newZoomItem];          // leaves replaced/detached item in stack
}
else
{
    if ( [_zoomStack lastObject] == item )
        [_zoomStack replaceObjectAtIndex:... withObject: refreshedItem];
}
```

**Risk:** When `b` in stack `[a,b]` is deleted externally and refresh climbs to `a`, `a` is replaced by `refreshedItem` but `newZoomItem` is the old `a`; `zoomOutToItem:a_old` leaves detached old `a` as `zoomedItem`. For stack `[z]` with root replaced, the old zoomed item cannot be resolved from the new root; animated zoom calls `fsItemPathFromAncestor:` and hits an assertion.

**Fix:** Before resolving zoom-out, remap `_zoomStack` entries through the refreshed subtree: replace `item` with `refreshedItem` (and map surviving ancestors into the new tree) before choosing `newZoomItem`; if the old zoomed item is not an ancestor of the new zoomed item, emit a reload notification instead of a zoom-out notification. Add two-level zoom delete/refresh test.

---

### 9 🟠 High — Trash move drift: rename collision and stale descendant `fileURL`

**Files:** [FileSystemDoc.m](FileSystemDoc.m) (`547-558`, `625-634`), [FSItem.m](FSItem.m) (`219-228`, `752-762`)

```objc
[item setFileURL: newFileInTrash];             // only replaces _fileURL; _name unchanged
[trashItem insertChild: item updateParent: YES];
```

```objc
- (void) setFileURL: (NSURL*) url
{
    ...
    _fileURL = url;
    _displayName = nil;                        // no _name update and no descendant cache clear
}
```

**Risk:** If Trash collides on name (`foo` → `foo 2`) or the Trash folder is inside the scanned tree, `path` is still built from the old `_name`, so refresh/delete/info targets the wrong path; descendants of a moved folder keep cached `_fileURL` pointing to the old location. A later delete/trash on such an item can act on a new file at the old path.

**Fix:** When moving an item, update `_name` from `[newFileInTrash lastPathComponent]`, clear `_displayName`/icon/hash caches, and recursively invalidate descendant `_fileURL` caches (or derive `fileURL` from `path`/parent chain without a stale cache). Test Trash name collision and descendant access after move.

---

### 10 🟠 High — Selecting any file globally highlights its kind and dims treemap

**Files:** [FileKindsTableController.m](FileKindsTableController.m) (`199-217`, `316-336`), [TreeMapViewController.m](TreeMapViewController.m) (`92-95`, `594-617`)

```objc
// documentSelectionChanged: programmatically selects kind row
[_kindsTableArrayController setSelectedObjects: [NSArray arrayWithObject: stat]];
[self syncTableSelectionFromArrayController];

// tableViewSelectionDidChange: always posts global notification
[[NSNotificationCenter defaultCenter] postNotificationName: DIXTreeMapHighlightKindNotification
                                                    object: nil
                                                  userInfo: info];
```

```objc
// TreeMapViewController observes all documents
[notificationCenter addObserver: self
                       selector: @selector(highlightKindChanged:)
                           name: DIXTreeMapHighlightKindNotification
                         object: nil];
```

**Risk:** Selecting a normal file in the outline triggers the kind table sync, which posts the highlight notification; the treemap then dims every block except that kind. The notification uses `object:nil`, so highlighting in one window changes every open document's treemap.

**Fix:** Suppress highlight posting during programmatic selection (`BOOL _syncingTableSelection`), and scope the notification to the document (`object:doc` / userInfo doc id) with observers matching `object:doc`. Post only for user-initiated kind-table or legend clicks.

---

### 11 🟠 High — Preferences do not apply live; dead controls contradict claims

**Files:** [FileSystemDoc.m](FileSystemDoc.m) (`86`, `88-92`, `443-459`), [PrefsPanelController.m](PrefsPanelController.m) (`72`, `133`), [MainWindowController.m](MainWindowController.m) (`197-200`)

```objc
_viewOptions = [[NSMutableDictionary alloc] initWithDefaults];  // snapshot at document init
// only ShareKindColors is observed; other defaults never propagate
...
- (void) setIgnoreCreatorCode: (BOOL) ignoreIt
{
    /* ... entire implementation commented out ... */
}
```

```objc
// PrefsPanelController accessibility help claims:
"Changes take effect immediately for open windows."
```

**Risk:** Toggling package contents, free/other space, physical sizes, or split layout in Preferences changes only `NSUserDefaults`; open windows keep old `_viewOptions` and menu checkmarks disagree. Menu toggles mutate only the document, not defaults. "Ignore Creator Code" is a complete no-op and logging only changes at next launch.

**Fix:** Observe the relevant defaults keys in `FileSystemDoc` (and `MainWindowController` for split preference) and apply changes to open documents; update defaults from menu toggles too (or make menu actions update all open docs consistently). Implement or remove the dead Ignore Creator Code/Enable Logging controls; align the help text with actual behavior.

---

### 12 🟠 High — Exclusion persistence and relative-pattern matching bugs

**File:** [ScanSettings.m](ScanSettings.m) (`21-43`, `88-96`)

```objc
if ( [cleaned count] == 0 )
    [defaults removeObjectForKey: DIXExcludedScanPatternsDefaultsKey];
...
+ (NSArray*) excludedPatterns
{
    NSArray *stored = [defaults arrayForKey: DIXExcludedScanPatternsDefaultsKey];
    if ( stored == nil )
        return [self defaultExcludedPatterns];
}

// path:matchesPattern:
NSArray<NSString *> *components = [normalizedPath pathComponents];  // first component is "/"
for ( NSString *component in components )
    if ( fnmatch([rawPattern fileSystemRepresentation], [component fileSystemRepresentation], 0) == 0 )
        return YES;
```

**Risk:** (a) Clearing all exclusion lines removes the key, which `excludedPatterns` interprets as "never configured", restoring the defaults; users cannot run with zero exclusions. (b) A relative pattern such as `?` or `*` matches the root `/` component (`fnmatch` without `FNM_PATHNAME`), so every absolute path is excluded and the scan silently returns an empty tree.

**Fix:** Persist an explicit empty array (`@[]`) when the user saves zero patterns and only fall back to defaults when the key is absent (or store a configured flag). Skip `"/"` and empty components before `fnmatch`; add tests for `?`, `*`, character classes, and empty exclusions.

---

### 13 🟠 High — Bulk delete summary and cancellation reporting are wrong

**File:** [MainWindowController.m](MainWindowController.m) (`1221-1265`, `1329-1402`)

```objc
for ( DIXTrashOutcome *outcome in outcomes )
{
    if ( outcome.success )
    {
        [successfulItems addObject: outcome.item];   // includes permanently deleted network items
        if ( outcome.newURL != nil ) anyTrashedLocally = YES;
    }
    ...
}
...
else if ( anyTrashedLocally )
    alert.messageText = [NSString stringWithFormat: @"Moved %lu item(s) to the Trash.",
                         successfulItems.count];      // count includes permanently deleted items
    alert.informativeText = @"You can restore the items from the Trash.";
```

```objc
for ( NSUInteger i = 0; i < [items count]; i++ )
{
    if ( _trashCancelRequested ) break;              // remaining items omitted from outcomes
    ...
}
```

**Risk:** Mixed local/network batches report permanently deleted items as moved to Trash and restorable. Cancelling leaves untouched items out of all counts; cancelling an in-flight network delete produces a `NSUserCancelledError` in `failures` (reported as "could not be moved to the trash") or falls through to "Deleted 0 item(s)" when nothing completed.

**Fix:** Track separate arrays `locallyTrashed`, `permanentlyDeleted`, `failed`, `cancelledRemaining`; propagate a cancelled flag and original count; build distinct localized summaries and only offer "Reveal in Trash" if local trash items exist. If a failure outcome is a cancellation, report cancelled/remaining rather than generic failure.

---

### 14 🟠 High — Treemap accessibility and keyboard contract is not implemented

**Files:** [TreeMapViewController.m](TreeMapViewController.m) (`102-104`, `498-503`), [TreeMapView.m](Frameworks/TreeMapViewSource/TreeMapView.m) (`287-319`, `919-938`)

```objc
// Accessibility help promises key behavior that has no implementation:
"Shows folder and file sizes as rectangles. Use arrow keys to select items and press Return to zoom into folders."
```

```objc
// TreeMapView.m collectAccessibleLeavesForItem:
if ( ![item isLeaf] ) { ... recurse ... return; }   // folders never exposed
if ( [leaves count] >= 200 ) return;                // hard cap, rest invisible
// accessibilityChildren also returns only leaf elements, omitting real subviews
// (the legend backdrop/buttons added as subviews of TreeMapView)
```

**Risk:** Focusing the treemap and pressing arrow keys/Return does nothing (no `keyDown:`/`insertNewline:` exists anywhere in TreeMapView or controller); VoiceOver users cannot reach folders, free/other space blocks, the legend buttons, or anything beyond 200 leaves, and pressing an element only selects it, never zooms.

**Fix:** Implement `keyDown:`/`interpretKeyEvents:` in `TreeMapView` for arrow selection, Return/Enter zoom, Escape/back and post existing notifications; expose internal folder renderers and legend subviews in `accessibilityChildren` (group/button roles, custom zoom action), remove/virtualize the 200 cap, and make folder press zoom or offer an explicit action. If keyboard support is deferred, remove the false help promise from all translations immediately.

---

### 15 🟠 High — Search restarts indexing per keystroke, exposes stale results, and reads live FSItem state off-main

**Files:** [SelectionListController.m](SelectionListController.m) (`88-94`, `121-132`, `296-355`), [FSItemIndex.m](FSItemIndex.m) (`102-117`), [FSItem.m](FSItem.m) (`783-831`)

```objc
// Every token cancels the in-progress index build and discards it:
if ( _backgroundIndex == nil || _backgroundIndexVersion != version )
{
    [_backgroundIndex release];
    _backgroundIndex = [[FSItemIndex alloc] initWithKindStatistics: ... itemProvider: nil];
    ...
    [_backgroundIndex addItemsFromArray: items cancelChecker: ^BOOL{
        return token != __atomic_load_n(&_searchToken, __ATOMIC_RELAXED);
    }];
    if ( token != ... ) { [_backgroundIndex release]; _backgroundIndex = nil; ... return; }
}
```

```objc
// setSearchString schedules new search but leaves _searchResults intact
// arrangeObjects: returns old _searchResults whenever searchString is non-empty
```

**Risk:** (a) Typing slowly while the huge initial index builds cancels/restarts it every debounce tick, so search can spin indefinitely. (b) During debounce/index/search, the table shows the previous query's results; selecting them can hit deleted items. (c) `FSItemIndex addItem:` calls `[item displayName]`, `[item displayPath]`, `[item kindName]` on the background queue, lazily mutating FSItem caches and walking parent chains while the main thread can mutate/refresh the tree.

**Fix:** Decouple index construction from query cancellation (let index build finish by source version, cancel only superseded searches), store the query/scope/version alongside `_searchResults` and return empty until it matches, and snapshot immutable search records (name/path/kind/item pointer) on the main thread before dispatching. Cancel/join old index work before releasing old tree nodes.

---

### 16 🟠 High — Eager treemap renderer tree before layout culling

**Files:** [TMVItem.m](Frameworks/TreeMapViewSource/TMVItem.m) (`63-77`, `523-562`), [TreeMapView.m](Frameworks/TreeMapViewSource/TreeMapView.m) (`505-528`)

```objc
- (id) initWithDataSource: ... renderedItem: (id) item treeMapView: (id) view
{
    ...
    _cushionRenderer = [[TMVCushionRenderer alloc] init];
    if ( ![self isLeaf] )
        [self createChildRenderers];               // recursively creates all children
}

// calcLayout culls sub-1pt rects only after the full tree already exists
```

**Risk:** A huge flat folder or deep tree creates one `TMVItem` + `TMVCushionRenderer` per descendant before layout; reload/zoom/view-option toggles can allocate hundreds of thousands to millions of objects, causing multi-second hangs or OOM.

**Fix:** Compute row/child rects first and lazily create renderers only for children intersecting the laid-out bounds above a minimum pixel size; prune/collapse invisible subtrees and avoid descending into zero-size areas. Consider aggregating sibling leaves below a pixel threshold.

---

### 17 🟠 High — Scan loop lacks per-entry autorelease pool

**Files:** [DirectoryScanner.m](DirectoryScanner.m) (`355-542`), [FileSystemDoc.m](FileSystemDoc.m) (`212-222`)

```objc
while ( (entry = fts_read(fts)) != NULL )
{
    ...
    NSString *name = DIXStringFromFSRep(entry->fts_name);
    NSString *fullPath = DIXStringFromFSRep(entry->fts_path);
    ...
    progress.currentPath = fullPath;
    ...
}
```

**Risk:** Only one `@autoreleasepool` wraps the entire background scan in `FileSystemDoc`; every entry allocates autoreleased name/path/extension/error strings that stay live until scan completion. Millions of files cause hundreds of MB to >1GB avoidable peak memory.

**Fix:** Wrap batches (e.g., every 512–1024 entries or inner loop iteration) in `@autoreleasepool`; avoid building `fullPath` unless needed for exclusions/errors/progress; reuse scan-local buffers where possible.

---

### 18 🟠 High — Full-tree kind/item work on the main thread

**Files:** [FileSystemDoc.m](FileSystemDoc.m) (`993-1049`, `850-929`), [SelectionListController.m](SelectionListController.m) (`103-114`, `280-296`), [GenericArrayController.m](GenericArrayController.m) (`147-161`)

```objc
- (NSSet *) collectKindItemsMatchingKindName: (NSString *) kindName
{
    NSMutableSet *items = [NSMutableSet set];
    ...
    while ( [stack count] > 0 ) { ... walk every node ... }
    return items;
}

- (void) zoomIntoItem: (FSItem*) item
{
    ...
    [self refreshFileKindStatistics];   // full subtree walk on main thread
}
```

**Risk:** Opening Selection List or changing kind synchronously walks the entire zoomed tree and builds an `NSSet`, retains it in `_lazyKindItems`/`_lazyAllKindItems`, then copies it to an `NSArray` in `SelectionListController` and sorts/copies again; millions of files freeze the UI. Zoom in/out, refresh, physical-size toggle also rebuild kind stats on main.

**Fix:** Build per-kind buckets/aggregates during scan or off-main; keep results in an index-friendly representation and avoid retaining duplicate full-tree sets/arrays; compute zoomed kind statistics from cached subtree aggregates off-main and apply deltas on completion.

---

### 19 🟠 High — Main-thread resource/LaunchServices work in cell and selection paths

**Files:** [FSItem.m](FSItem.m) (`331-380`), [AppsForItem.m](AppsForItem.m) (`63-89`, `216-245`), [MainWindowController.m](MainWindowController.m) (`354-363`, `1042-1050`)

```objc
- (NSImage*) iconWithSize: (unsigned) iconSize
{
    ...
    NSURL *url = [NSURL fileURLWithPath: [self path]];
    id customIcon = nil;
    [url getResourceValue: &customIcon forKey: NSURLCustomIconKey error: NULL];  // before shared cache
    ...
    // negative results are never cached; every cell redraw/scroll repeats I/O
}
```

```objc
// AppsForItem cacheKeyForURL: synchronous resource values on main:
NSString *uti = [url getStringValue: NSURLTypeIdentifierKey];
BOOL isDirectory = [url isDirectory];
```

**Risk:** Scrolling Files/Selection List triggers per-row synchronous filesystem/LaunchServices resource lookups on the main thread; negative custom-icon results are never cached. Every selection prefetches Open With lookups with synchronous cache-key resource lookups on main, an unbounded pending queue, and no cancellation/debounce, stalling on network volumes.

**Fix:** Compute icon metadata (has custom icon, UTI, isDirectory) during scan/off-main and cache negative results per item; key shared icons by kind/size only after checking the in-memory item cache. Build AppsForItem keys from stored FSItem metadata without resource I/O, prefetch only on demand/debounced, cancel stale lookups and cap pending entries.

---

### 20 🟡 Medium — Copied subview snapshots leaked

**Files:** [MainWindowController.m](MainWindowController.m) (`219-225`), [TreeMapViewController.m](TreeMapViewController.m) (`506-511`)

```objc
for ( NSView *subview in [[oldContent subviews] copy] )
{
    [subview removeFromSuperview];
    ...
    [subview release];
}
// copied NSArray never released; releases elements below array's retain ownership
```

```objc
for ( NSView *view in [[_legendStackView subviews] copy] )
    [view removeFromSuperview];                 // copied array leaked every rebuild
```

**Risk:** Every window creation leaks the copied subviews array plus subviews retained by it; every legend rebuild (kind selection, zoom, stats change) leaks all previous legend buttons.

**Fix:**
```objc
NSArray *subviews = [[oldContent subviews] copy];
for ( NSView *subview in subviews ) { ... no manual [subview release] ... }
[subviews release];
```
For legend: `[[_legendStackView subviews] makeObjectsPerformSelector:@selector(removeFromSuperview)];`.

---

### 21 🟡 Medium — Unsynchronized process-global caches/counters

**Files:** [FSItem.m](FSItem.m) (`610-623`, `1044-1047`), [NSURL-Extensions.m](NSURL-Extensions.m) (`27-57`)

```objc
// background scan thread:
NSString *cachedKindName = [g_kindNameDictionary objectForKey: uti];
...
[g_kindNameDictionary setObject: kindName forKey: uti];
...
g_folderCount++;   // non-atomic
```

```objc
void LoadFirmlinks()
{
    if ( g_Firmlinks != nil ) return;
    g_Firmlinks = [[NSMutableDictionary alloc] init];
    ...
    [g_Firmlinks setObject:... forKey:...];     // lazy unsynchronized global
}
```

**Risk:** Concurrent scans (possible from nested run loops/multiple documents) and main-thread lazy lookups race on `NSMutableDictionary` and counter globals; `LoadFirmlinks` can initialize twice or read while mutating during background scanning, causing corruption/crash.

**Fix:** Serialize `g_kindNameDictionary` access with a lock/serial queue or use a thread-safe/per-scanner cache merged on main; make counters per-scanner/atomic; build `g_Firmlinks` once with `dispatch_once` into an immutable object before publication.

---

### 22 🟡 Medium — Post-delete `lstat` error treated as success; root unreadable flag lost

**Files:** [DirectoryDeleter.m](DirectoryDeleter.m) (`223-233`), [DirectoryScanner.m](DirectoryScanner.m) (`364-372`), [FileSystemDoc.m](FileSystemDoc.m) (`773-776`)

```objc
if ( success )
{
    struct stat afterStat;
    if ( lstat(rootCString, &afterStat) == 0 ) { success = NO; ... }
    // any other lstat failure (EACCES/EIO/ENOTCONN) leaves success = YES
}
```

```objc
if ( entry->fts_level == 0 )
{
    if ( info == FTS_DNR || info == FTS_ERR || info == FTS_NS )
        [errors addObject: ...];
    continue;                                     // rootItem.isInaccessible never set
}
```

**Risk:** If `lstat` fails for a reason other than ENOENT after a delete/cancel/network disconnect, the app reports full deletion and removes the item from the model while files may remain. Refreshing an unreadable subfolder replaces it with a normal empty folder (`isInaccessible == NO`), losing the unreadable marker/orange UI.

**Fix:** Treat only `lstat != 0 && errno == ENOENT` (or ENOTDIR) as fully deleted; return the `errno` as failure otherwise. Set `rootItem` inaccessible on root-level FTS_DNR/FTS_NS and propagate that state through `refreshItem:`. Add tests.

---

### 23 🟡 Medium — Recent locations pruned when offline during read/menu rebuild

**File:** [RecentLocations.m](RecentLocations.m) (`15-46`)

```objc
+ (NSArray<NSString *> *) recentLocations
{
    ...
    if ( ![fm fileExistsAtPath: entry isDirectory: &isDirectory] || !isDirectory )
    {
        pruned = YES;
        continue;
    }
    ...
    if ( pruned )
        [defaults setObject: valid forKey: DIXRecentLocationsDefaultsKey];
}
```

**Risk:** Simply opening the File menu (or scanning another location) calls `recentLocations`, synchronously stats every saved path, and permanently deletes entries for unmounted/temporarily unavailable network or external volumes. Menu construction can block on stale network mounts.

**Fix:** Never mutate defaults from the read/display path; filter only malformed/non-string entries, show unavailable locations (or mark them disabled) without deleting, validate when selected, and avoid blocking filesystem checks for remote paths during menu rebuilds (use bookmark/resource metadata or lazy checks).

---

### 24 🟡 Medium — Progress/accessibility labels misrepresent delete operations; Selection List pane label dropped

**Files:** [LoadingPanelController.m](LoadingPanelController.m) (`56-63`, `224-233`), [MainWindowController.m](MainWindowController.m) (`99-120`, `238-241`)

```objc
// LoadingPanelController used for both scans and trash/network delete:
[_loadingPanel setAccessibilityLabel: @"Scanning folder"];
[_loadingTextField setAccessibilityLabel: @"Scan progress"];
[_loadingCancelButton setAccessibilityLabel: @"Cancel scan"];
[_loadingCancelButton setAccessibilityHelp: @"Stop scanning and keep the items found so far."];
```

```objc
// MainWindowController helper only labels sidebarStyle wrapper:
if ( sidebarStyle )
{
    ...
    [effect setAccessibilityLabel: accessibilityLabel];
}
// selectionController passes sidebarStyle:NO -> "Selection list panel" label is discarded
```

**Risk:** VoiceOver announces "Cancel scan / keep items found" for destructive network-delete progress and trash moves; the "Selection list panel" localized string is dead and the pane has no accessible name.

**Fix:** Add an operation mode to `LoadingPanelController` (`Scan`/`Refresh`/`Delete`) selecting distinct localized labels/help; apply the accessibility label to the container view unconditionally in `DIXMakePaneViewController`, not only inside the sidebar visual-effect branch.

---

### 25 🟡 Medium — Localization/accessibility/edge-case defects

**Files:** [MainWindowController.m](MainWindowController.m) (`429-488`), [FileSystemDoc.m](FileSystemDoc.m) (`180-188`, `701`), [SelectionListTableController.m](SelectionListTableController.m) (`107-119`)

```objc
// always formats "unreadable, skipped" even when one count is zero
[_scanIssuesButton setAccessibilityLabel: [NSString stringWithFormat:
    NSLocalizedString(@"%lu folders could not be read, %lu skipped", @""), count, skipped]];
```

```objc
for ( ScanErrorEntry *entry in errors ) {
    if ( shown >= 25 ) { [details appendFormat: NSLocalizedString(@"\n... and %lu more", @""), ...]; break; }
    ...
}
for ( NSString *path in skipped ) {
    if ( shown >= 25 ) { [details appendFormat: NSLocalizedString(@"\n... and %lu more", @""), ...]; break; } // duplicate line
    ...
}
```

```objc
// FileSystemDoc.m:701 hardcoded English (localized key exists in all 4 files)
NSString *msg = [NSString stringWithFormat: @"\"%@\" does not exist any more.", ...];
```

**Risk:** VoiceOver reads wrong counts for skipped-only/unreadable-only scan issues; alerts can show "... and N more" twice; deleted-folder refresh message stays English in de/es/fr; Selection List only colors unreadable folders orange (no `(unreadable)` text), so color-blind/VoiceOver users miss the state; `DIXShortenPath` slices UTF-16 units and can split surrogate pairs/emoji in progress text.

**Fix:** Branch accessibility label identically to visible title and clear it when hidden; append truncation line once after both loops; use `NSLocalizedString` for the refresh alert; apply the unreadable suffix/accessibility value in Selection List cells; use `rangeOfComposedCharacterSequencesForRange:` (or grapheme enumeration) in `DIXShortenPath`.

---

### 26 🟡 Medium — Multi-select drag asserts and drops all but first item

**File:** [FilesOutlineViewController.m](FilesOutlineViewController.m) (`65`, `168-184`)

```objc
[_outlineView setAllowsMultipleSelection: YES];
...
- (BOOL) outlineView:(NSOutlineView*)outlineView writeItems:(NSArray*)items toPasteboard:(NSPasteboard*)pboard
{
    NSAssert( [items count] == 1, @"only first item will be written to the pasteboard" );
    FSItem *item = [items objectAtIndex: 0];
    ...
}
```

**Risk:** With multiple rows selected, dragging exports only the first item (or trips the assertion in debug builds), silently losing the rest of the selection.

**Fix:** Write all valid/selected items to the pasteboard using a multi-item pasteboard representation (file URLs + filenames) or restrict drag initiation to single selection and remove the assertion; add a drag test for multiple rows.

---

### 27 🟡 Medium — Event-monitor retain cycle and unguarded double-click zoom/legend hit

**Files:** [MainWindowController.m](MainWindowController.m) (`317-336`, `1022-1037`), [TreeMapView.m](Frameworks/TreeMapViewSource/TreeMapView.m) (`507`, `532`)

```objc
_treeMapDoubleClickMonitor = [[NSEvent addLocalMonitorForEventsMatchingMask: NSEventMaskLeftMouseDown
    handler: ^NSEvent *(NSEvent *event) {
        if ( event.window == [self window] && event.clickCount == 2 ) {
            NSPoint point = [_treeMapView convertPoint: ...];
            if ( NSPointInRect(point, [_treeMapView bounds]) ) {
                ...
                [document zoomIntoItem: item];     // no zoomingInProgress check
            }
        }
        return event;
    }] retain];
```

**Risk:** The copied block captures `self` strongly and `self` retains `_treeMapDoubleClickMonitor`; `windowWillClose:` never removes the monitor, so the controller/monitor leak for process lifetime and every closed document leaves a global mouse monitor. Double-clicking a legend button (a subview inside `_treeMapView`) hit-tests the block underneath and zooms it; double-clicking during an active zoom calls reload/zoom paths whose `NSAssert(![self zoomingInProgress])` can fire.

**Fix:** Use a non-retaining `__block MainWindowController *weakSelf`/alive flag cleared in `windowWillClose:`, remove and nil the monitor in `windowWillClose:` (not only `dealloc`), require `![_treeMapView zoomingInProgress]`, and ignore events whose hit view is not `_treeMapView` or is inside `_legendBackdrop`.

---

### 28 🟡 Medium — Cancelling initial scan presents an error alert

**Files:** [MyDocumentController.m](MyDocumentController.m) (`79-85`), [FileSystemDoc.m](FileSystemDoc.m) (`286-305`)

```objc
- (BOOL) readFromFile: (NSString *) folder ofType: (NSString *) docType
{
    ...
    if ( result == nil || result.cancelled )
    {
        LOG( @"scan cancelled" );
        return NO;                                  // no NSUserCancelledError
    }
```

```objc
[self openDocumentWithContentsOfURL: fileURL display: YES completionHandler:^(NSDocument *document, BOOL wasOpen, NSError *error) {
    if ( error != nil )
        [self presentError: error];
}];
```

**Risk:** Cancelling the initial scan after choosing a huge folder results in an "could not be opened" error dialog rather than a clean cancellation.

**Fix:** Track cancellation in `FileSystemDoc` (or return a documented cancellation error/flag) and have `MyDocumentController` ignore `NSUserCancelledError`/cancelled results; only present real read failures.

---

### 29 🟡 Medium — Workflow write permissions/secrets on PRs and stale DMG checksum

**File:** [.github/workflows/build.yml](.github/workflows/build.yml) (`11-12`, `22-42`, `141`, `144-183`, `191-199`)

```yaml
permissions:
  contents: write                       # workflow-wide, including pull_request runs
...
- name: Build TreeMapView framework from vendored source
  run: ./Frameworks/TreeMapViewSource/build.sh   # PR-controlled script

# Package step:
shasum -a 256 "$ZIP" "$DMG" > dist/SHA256SUMS.txt  # line 141, before optional signing
...
- name: Optional sign and notarize DMG
  env: ... secrets ...                  # not gated on non-PR events
  run: |
    codesign ... "$DMG"
    xcrun notarytool submit "$DMG" ...
    xcrun stapler staple "$DMG"
    shasum -a 256 "$DMG" > "${DMG}.sha256"   # SHA256SUMS.txt now stale
```

**Risk:** PR-triggered jobs run repo scripts under write token and expose signing secrets to non-fork same-repo PRs; tag releases can be mutated by compromised action tags. With notarization enabled, `dist/SHA256SUMS.txt` hashes the pre-signing DMG while the published DMG is rewritten after signing, causing checksum verification failures.

**Fix:** Set top-level `permissions: contents: read`; grant `contents: write` only in a tag-only release job; gate signing/notarization with `if: github.event_name != 'pull_request'`; pin actions by commit SHA; generate `SHA256SUMS.txt` after all signing/stapling and remove the divergent `${DMG}.sha256` (or regenerate both from final artifacts).

---

### 30 🟡 Medium — Remaining hot-path costs

**Files:** [DirectoryScanner.m](DirectoryScanner.m) (`207-212`), [ScanSettings.m](ScanSettings.m) (`45-119`), [FileSystemDoc.m](FileSystemDoc.m) (`592-640`), [TreeMapView.m](Frameworks/TreeMapViewSource/TreeMapView.m) (`863-938`)

**Problems:**
- `pathIsExcluded:` runs `[ScanSettings path:matchesAnyPattern:]` per FTS entry; each pattern re-standardizes the path, expands patterns, splits components, and converts to filesystem representation for `fnmatch`.
- `itemsMovedToTrash:` calls `indexOfChild:` + `removeChild:` (linear scans) per item and `URLForDirectory:NSTrashDirectory ...` on main per item; outline then applies each batch subchange individually.
- `drawLabelsForItem:` walks every leaf on every draw and allocates new colors, paragraph style, shadow, font lookup and attribute dictionary per visible label; `accessibilityChildren` clears/rebuilds up to 200 elements + tooltip formatters on every AX query.

**Risk:** Large scans and bulk deletes spend significant main/scan CPU on avoidable allocations and O(n) work; treemap redraw/zoom and VoiceOver polling stall on large trees.

**Fix:** Compile exclusion patterns once at scan start into normalized prefixes/name rules and match raw FTS names where possible; batch-resolve trash directories per volume and mutate children in one pass using index sets (single batch UI update); cache label attributes/render labels into bitmap or spatial index and cache accessibility children invalidation on reload/layout/appearance.

---

## Quick Wins
> Fixes achievable under 1 hour

- [ ] Finding 2 — retain `_rootItem = [refreshedItem retain]` and call `invalidateLazyKindItems` on root refresh/read.
- [ ] Finding 3 — fix `firstError` ownership in `DirectoryDeleter.m`.
- [ ] Finding 4 — remove the two extra controller `release` lines in `MainWindowController.m`.
- [ ] Finding 5 — copy exclusion text after `runModal` and share one editor helper.
- [ ] Finding 7 — fix invalid-UTF-8 fallback returns and insert UTI before `CFRelease`.
- [ ] Finding 10 — suppress highlight notifications during programmatic kind-table sync and scope to document.
- [ ] Finding 12 — persist empty exclusions array; skip `/` component in relative pattern matching.
- [ ] Finding 20 — release copied subview snapshots in split layout and legend rebuild.
- [ ] Finding 25 — use localized refresh alert, fix duplicate "... and N more", branch scan-issues accessibility label, add Selection List unreadable marker.
- [ ] Finding 27 — remove event monitor in `windowWillClose:`, use weak self, ignore legend/subview hits, guard `zoomingInProgress`.

---

## Roadmap

### Milestone 1 — Data Safety & Memory Corruption (P0)
1. Findings #1, #2, #3, #4, #7, #8, #9, #22 — add regression tests for volume-root/mount refusal, root refresh, delete failure errors, invalid UTF-8, zoom deletion refresh, Trash collision and post-delete lstat errors.

### Milestone 2 — Broken Core Flows & Regressions (P1)
1. Findings #5, #6, #10, #11, #12, #13, #14, #15, #23, #28 — exclusions persistence/editor, root scan mount handling, treemap highlight scoping, live preferences, bulk delete reporting, search cancellation/state, treemap accessibility or remove false claims.

### Milestone 3 — Performance & Concurrency (P2)
1. Findings #15, #16, #17, #18, #19, #20, #21, #26, #27, #30 — lazy treemap renderers, scanner autorelease pools, icon/Open With caching without main I/O, off-main kind/items aggregation, global cache synchronization, snapshot search records.

### Milestone 4 — Accessibility, Localization & Release Hardening (P3)
1. Findings #24, #25, #29 and remaining ponytail cuts — accessibility labels/roles/legend exposure, localized strings/truncation, CI least privilege/pinned actions/final checksums.

---

## Dismissed or Not Substantiated

- **Batch outline removal oldIndex mismatch (state reviewer #4):** not a bug as written. `itemsMovedToTrash:` computes `oldIndex = [parent indexOfChild:item]` inside the loop after each prior model removal (lines 592–609), so batch changes are relative to the sequentially shrinking model; the view applies them in the same order. No change needed unless moves across parents are reordered.
- **Cancel timer not firing in sheet run-loop mode (chaos reviewer #3):** not substantiated by inspection. `LoadingPanelController initAsSheetForWindow:` uses `beginSheet:modalForWindow:` without `runModalForWindow:`; the main thread returns to the default run loop and a default-mode scheduled timer should fire. Worth an interactive test, but not reported as a confirmed finding.
- **`disable-library-validation` entitlement (security reviewer #10):** intentional for ad-hoc local/CI universal builds. Verified launch of the bundled framework fails without it on this machine; CI's optional Developer ID signing re-signs the framework and app. Keep unless release policy requires tightening; consider scoping the entitlement to ad-hoc builds only.
- **Static analyzer false positives:** `FilesOutlineViewController.m:416` out-parameter leak, `FSItem.m:211/216/761` weak-parent reports, `FSItem.m:1205/1209/1217` pre-existing DEBUG code, `NSURL-Extensions.m:376` pre-existing shifted line. `FSItem.m:641` dead store is pre-existing but part of Finding 11's dead-preference cleanup.
- **Ponytail cut list (not ship blockers, but net ≈ −800 lines possible):** remove legacy `ImageAndTextCell` after view-based migration, old preference page classes/nibs/TIFFs and `Preferences.strings`, untouched OAPreferenceController APIs, dead `preparedCellAtColumn:` override, commented old implementations in `FSItem.m`, duplicate exclusion editor, duplicate selection-sync helpers, unused toolbar `imageNameOffState` remap, stale `BuildRelease.sh`, checked-in `Doom.mode1` Xcode state files, and unused stub `Frameworks/TreeMapViewSource/main.c`.
