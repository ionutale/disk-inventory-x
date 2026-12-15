# Disk Inventory X — performance, UX, UI and reliability improvements

- **Date:** 2026-12-15
- **Status:** ready-for-agent
- **Project:** `disk-inventory-x`
- **Scope:** all brainstormed follow-up improvements after the 1.4.0 memory and delete fixes
- **Test seam:** one model-level XCTest seam

## Problem Statement

Disk Inventory X 1.4.0 fixed the worst memory overhead and moved the file-system side of Move to Trash off the main thread, but using the app on a large disk still exposes several user-facing problems:

- Initial scans and folder refreshes still run synchronously on the main thread while manually pumping the run loop, so the window hitches and progress feedback is minimal (only a path and a cancel button, no counts, bytes, elapsed time, or clear phase).
- The selection-list search builds its index and filters synchronously on the main thread; typing in the search field or opening a large kind can freeze the UI.
- Kind statistics still keep every file in a per-kind item set even when the Selection List and search are never used, which keeps memory unnecessarily high after the compact 1.4.0 model change.
- Icon lookup asks the workspace for a file icon per item and caches icons per item as the user browses, so memory grows again on large trees.
- Unreadable folders silently appear as zero bytes (an old known bug), so users can trust an incomplete result without knowing it is incomplete.
- Deleting or refreshing shows only a minimal progress sheet; there is no completion feedback such as Reveal in Trash, no multi-selection in the Files view for bulk Move to Trash, and deletes on network volumes are destructive without a clear count/summary flow or a cancellable progress experience.
- The app is still built around old AppKit patterns: cell-based outline/table views, drawers, bitmap-era toolbar icons, and no real dark-mode or accessibility pass. The modernized build also currently has a no-op Preferences menu.
- Treemap navigation is limited (no double-click zoom, no keyboard zoom/back, no kind legend/highlight, no labels on large blocks), and hover/selection information is sparse.
- Several model edge cases remain: path prefix matching can confuse siblings whose names share a prefix, NSURL size fallbacks can lose their fallback value, tree walks are recursive, and LaunchServices app lookups happen during menu validation on the main thread.
- Large scanning, browsing, and deletion workflows are not covered by an automated test target, and release packaging is limited to a ZIP and checksum.

## Solution

Make Disk Inventory X feel responsive and trustworthy on multi-million-file disks while modernizing the experience:

- Run scanning, refresh, search indexing, and deletion model work asynchronously with clear, cancellable progress and structured completion/error summaries.
- Reduce remaining memory growth: stop retaining every item in kind statistics until needed, share standard icons by content type, and keep per-item caches bounded and lazy.
- Surface inaccessible folders and scan/delete errors instead of silently showing zero-byte folders.
- Improve deletion UX with bulk selection, clear progress, cancellation for slow network deletes, and a completion confirmation with Reveal in Trash.
- Add high-value browsing actions: Quick Look, Copy Path/Copy Info, cached Open With, recent locations, scan presets/exclusions, and a functional Preferences window.
- Modernize the interface: view-based reusable cells, modern sidebar/split layout, SF Symbols, semantic colors/dark mode, clearer treemap legend/labels/contrast and keyboard/hover affordances.
- Harden the model and engineering foundation: fix path/size edge cases, use stack-safe traversals, add a model-level XCTest seam and CI test gate, prevent blocking LaunchServices work in menu validation, and extend release packaging with tests, optional notarization, DMG/ZIP artifacts, and checksums.

## User Stories

1. As a user scanning a large disk, I want the scan to run in the background, so that the app window stays responsive and I can interact with or cancel it.
2. As a user scanning a large disk, I want to see the current folder path, number of files, number of folders, bytes processed, elapsed time, and scan phase, so that I know the app is making progress and roughly how long it may take.
3. As a user scanning a folder, I want an obvious Cancel action that stops promptly without leaving a partially loaded document, so that I can abandon an accidental scan.
4. As a user refreshing a large folder, I want the refresh to run in the background with progress and cancel, so that refreshing does not freeze the rest of the app.
5. As a user refreshing a folder, I want the old contents to remain available until the new scan succeeds, so that cancelling or failing a refresh never destroys my current view.
6. As a user scanning a very large tree, I want faster directory traversal so that scans finish sooner on APFS volumes with many small files.
7. As a user viewing results, I want folders that could not be read to be clearly identified instead of appearing as zero-byte folders, so that I do not misread the result.
8. As a user, I want a summary of inaccessible folders and scan errors with their reasons, so that I can understand what was excluded and decide whether to grant access or retry.
9. As a user, I want to choose scan presets such as Home, root disk, or a mounted volume, so that I can start common scans without navigating file dialogs.
10. As a user, I want to configure folders to exclude from scans (for example Time Machine snapshots or virtual machine images), so that noisy locations do not dominate my results.
11. As a user, I want excluded or skipped items to be reported, so that I know the results do not include them.
12. As a user with a large disk, I want kind statistics not to retain every file item until I actually open the Selection List or search by kind, so that browsing memory stays lower.
13. As a user, I want opening the Selection List or searching to build its item index on demand, so that normal scanning stays fast and memory-efficient.
14. As a user, I want kind counts and sizes to remain accurate after scanning, refreshing, moving to trash, and deleting, even when item sets are built lazily.
15. As a user browsing many files, I want standard file icons to be shared by content type and size, so that scrolling does not steadily increase memory usage.
16. As a user, I want files with custom icons to keep their correct custom icon, so that sharing standard icons does not lose visual information.
17. As a user searching in the Selection List, I want search input debounced and indexed in the background, so that typing stays smooth.
18. As a user searching quickly, I want stale results from earlier keystrokes to be discarded, so that the list always matches my current query.
19. As a user running a long search, I want a visible progress/busy state and the ability to cancel or clear the query, so that I know the app is working and can stop it.
20. As a user deleting a single file or folder, I want the progress sheet to show what is happening and a clear completion confirmation, so that I know the operation finished.
21. As a user who just moved an item to Trash, I want a Reveal in Trash action, so that I can recover or inspect it quickly.
22. As a user deleting many items, I want to select multiple rows in the Files view and move them to Trash together, so that cleanup is faster.
23. As a user deleting items on a network volume, I want a clear warning with the number of items that will be permanently deleted, so that I do not accidentally destroy data.
24. As a user deleting a very large folder on a slow or network volume, I want delete progress and a cancel option when possible, so that a long operation does not trap me.
25. As a user after a bulk delete, I want the selection, stats, and treemap to update correctly in one pass, so that I do not see stale rows or inconsistent totals.
26. As a user pressing Space on a selected file, I want Quick Look preview, so that I can inspect a file without leaving the app.
27. As a user, I want to copy a selected item's path or file information to the clipboard, so that I can paste it into another tool.
28. As a user, I want Reveal in Finder to work from the selection and context menu, so that I can act on the file in Finder.
29. As a user opening the context menu, I want the Open With list to appear immediately using cached application lookups, so that menu validation never stalls on the main thread.
30. As a user, I want to choose from recently scanned locations, so that I can reopen a common folder without browsing.
31. As a user, I want a functional Preferences window for viewing options, small-font settings, split layout, animated zooming, color sharing, logging, and scan exclusions, so that I can configure the app without editing defaults manually.
32. As a user navigating the treemap, I want double-click to zoom into a folder and keyboard shortcuts to zoom in, zoom out, and go back, so that treemap navigation is faster.
33. As a user hovering over a treemap cell, I want a tooltip with the full path and size, so that I can identify the item unambiguously.
34. As a user, I want a visible color legend linking colors to file kinds and a way to highlight a chosen kind's blocks, so that I can interpret treemap colors.
35. As a user, I want large treemap blocks to show readable labels where space permits, so that I can identify big items without hovering.
36. As a user with low vision or a light/dark appearance preference, I want stronger contrast, semantic colors, and proper dark-mode support, so that the app is readable in either appearance.
37. As a user with a huge directory, I want outline and kind/selection tables to use reusable view-based cells, so that scrolling and updates stay smooth.
38. As a user on a modern Mac, I want sidebars/split views and SF Symbols instead of old drawers and bitmap-era icons, so that the app feels at home on current macOS.
39. As a screen-reader user, I want VoiceOver labels and roles for the outline, treemap, progress sheets, toolbar, and menus, so that I can navigate the app without sight.
40. As a French, German, or Spanish user, I want all new strings localized across the existing languages, so that the interface does not fall back to English mid-feature.
41. As a user with a folder name containing unusual characters or symlinks, I want metadata, kind, sizes, and paths to remain identical to the previous behavior after scanner refactoring, so that results stay trustworthy.
42. As a developer, I want an automated model-level test target that runs in CI, so that scan, stats, delete, path lookup, and search behavior are protected against regressions.
43. As a developer, I want path lookups to distinguish siblings with similar prefixes, so that `/foo/bar` is never mistaken for `/foo/barbaz`.
44. As a developer, I want recursive tree operations to be stack-safe on deeply nested directory structures, so that a pathological tree cannot crash the app.
45. As a developer, I want file size fallbacks to preserve their fallback values when the primary resource key is missing, so that sizes are not silently zero.
46. As a developer, I want the release workflow to run tests, build a universal app, optionally sign and notarize when credentials are configured, and attach ZIP/DMG artifacts with checksums to GitHub Releases, so that every release is verifiable and reproducible.

## Implementation Decisions

- **Scanning engine:** Introduce a dedicated scan operation that runs off the main thread and communicates via a completion/result boundary plus throttled progress and cancellation callbacks. It builds a detached filesystem tree and statistics data off-main; the document adopts the finished result on the main thread in one swap. Cancellation discards partial results. Initial scan and refresh share this engine.
- **Progress contract:** Progress reports include phase, current path, file count, folder count, byte total, elapsed time, skipped/error count, and a cancellation request hook. Updates are throttled to avoid flooding the main queue. UI progress sheets subscribe to this contract rather than reaching into scanner internals.
- **Fast traversal:** Offer a batched low-level directory traversal backend behind the scanner interface, with the existing resource-value behavior as reference semantics. Metadata parity is required for names, paths, directory/package flags, sizes (logical and physical), UTIs/kind names, symlinks/aliases, firmlinks, and volume roots.
- **Error model:** Scan results include structured entries for unreadable folders/errors (path, reason). The document exposes a summary and per-item accessibility state so unreadable folders are distinguishable from genuinely empty folders in the UI.
- **Exclusions and presets:** Scan presets and exclusion patterns are stored in user defaults. The scanner skips excluded subtrees and reports skipped counts. Presets are thin UI wrappers around the same scan entry point.
- **Lazy kind statistics:** Kind statistics keep counts and sizes eagerly, but item collections are materialized lazily on demand for Selection List and kind search. Lazy snapshots are invalidated on scan, refresh, delete, and other model mutations; counts/sizes remain authoritative and always consistent with the tree.
- **Shared icons:** Standard icons are cached by content type/kind and icon size in a bounded shared cache; per-item icon storage is reserved for files whose custom icon differs from the shared icon. Icon resolution stays on the main thread.
- **Async search:** Selection List search debounces text input, builds the needed item index off-main, cancels superseded work, and delivers only the result for the latest query on the main thread. UI shows a busy/progress state and never blocks typing.
- **Delete flow:** Move to Trash supports a batch of selected items with one progress/completion flow. Local volumes use the system trash operation; network volumes keep the destructive warning, now naming the item count, and use a cancellable progress-capable delete engine where possible. Completion feedback offers Reveal in Trash. Model updates are applied as a single batch.
- **Change notifications:** Model mutations (delete, refresh, replace) publish structured change descriptions alongside existing notifications so outline and treemap views can update affected items incrementally instead of full reloads. Views remain backward-compatible during migration.
- **Quick actions and recent locations:** Quick Look uses the system preview panel; Copy Path/Copy Info writes to the general pasteboard; Reveal in Finder uses the existing workspace path; recent locations are persisted path entries capped and validated before opening.
- **Cached Open With:** Application lookups by item URL/UTI/extension are cached and computed off-main; menu validation reads cached state and never calls LaunchServices synchronously.
- **Preferences:** Replace the current no-op Preferences controller with a functional AppKit preferences window bound to existing defaults keys (view options, fonts, split layout, animated zooming, shared colors, logging, and scan exclusions). Keep defaults backward-compatible.
- **Treemap experience:** App-layer controller work adds double-click zoom, keyboard zoom/back shortcuts, richer hover tooltips (full path and formatted size), a color legend driven by the same kind-color mapping, and kind highlighting. Block labels and contrast improvements require vendoring the GPL-3.0 TreeMapView framework source so the framework can be rebuilt reproducibly in CI; no untraceable binary-only behavior changes.
- **UI modernization:** Convert cell-based outline/table views to view-based reusable cells while preserving sorting, drag-and-drop, context menus, editing/selection behavior, and image/text layout. Migrate drawers to modern sidebar/split layout, use SF Symbols for toolbar items where appropriate, and use semantic system colors/updated assets for dark mode and Retina displays.
- **Model hardening:** Fix path matching to compare path components rather than raw string prefixes; fix NSURL logical/physical size fallback assignment; replace deep recursive tree walks with iterative or explicitly bounded traversal where large/deep trees are possible.
- **Testing seam:** Add one model-level XCTest target that exercises public document/item/index behavior with temporary directory fixtures. UI controllers remain thin and are verified through model notifications, progress/result contracts, and manual smoke checks for visuals. CI adds an `xcodebuild test` gate.
- **Release workflow:** Keep universal `arm64` + `x86_64` build, add the test gate, produce ZIP and DMG artifacts plus SHA-256 checksums, and support optional Developer ID signing/notarization when CI secrets are configured; otherwise ad-hoc sign. Attach all artifacts to tag-triggered GitHub Releases.

## Testing Decisions

- **What makes a good test:** Tests assert observable behavior at the model boundary using temporary directory fixtures: scan metadata, progress/cancel outcomes, kind statistic counts/sizes and lazy item availability, path lookup, delete/trash model updates, exclusions, icon cache identity, and search results. Tests must not depend on private implementation details, exact timing, or AppKit view internals; progress/cancellation tests assert monotonic/settled outcomes and bounded waits rather than fixed sleeps.
- **Test seam:** One new XCTest target over existing public model interfaces (document, items, kind statistics/index, search) plus small pure helpers extracted for exclusions, recent locations, and app-lookup caching. This is the only new automated seam; no controller injection framework is added.
- **Model modules covered:** Scanner result parity and cancellation, refresh swap semantics, error reporting, exclusion matching, lazy kind-statistic materialization/invalidation, delete/batch-delete consistency, path prefix edge cases, size fallback behavior, icon cache sharing/custom fallback, async search/index cancellation results, recent-location storage, and Open With cache behavior.
- **UI verification:** Controllers are kept thin and verified through notification/progress/completion contracts and manual smoke testing: progress sheet values/cancel, multi-select and confirmation sheets, Quick Look, Preferences window, TreeMap zoom/tooltip/legend, dark mode, view-based table scrolling, sidebars, VoiceOver, and localization.
- **Prior art:** The repo currently has no automated test target; the temporary-directory standalone model checks used during the 1.4.0 fixes established the fixture style and behavior assertions. This spec creates the first permanent XCTest target so the CI test gate becomes the baseline for subsequent work.
- **CI:** The existing build workflow gains a test step before packaging; tests must run headless on the macOS runner and finish within the normal build job budget.

## Out of Scope

- Replacing the treemap layout algorithm or rewriting TreeMapView from scratch; only vendoring/rebuilding the existing GPL-3.0 framework for labels/contrast is in scope.
- Cross-platform ports, sandboxing architecture changes, or cloud sync.
- Automatic permanent deletion of local-volume items without using the system trash.
- Shipping Apple Developer signing/notarization credentials or requiring them for contributor builds; notarization is optional when CI secrets exist.
- Full visual rebrand, new application icon design language, or replacing existing localization languages beyond completing missing strings.
- Changing the GPL-3.0 license or removing original attribution.
- Adding a full UI-test automation harness or controller dependency-injection framework; UI remains verified by contracts and manual smoke tests.

## Further Notes

- The current build removed the external OmniFrameworks dependency; Restoring the Preferences window is included because the modernization left it as a no-op stub.
- The app remains a non-sandboxed GPL-3.0 macOS app with ad-hoc signing by default; release artifacts should continue to include first-launch guidance.
- Keep scan metadata parity tests strict: the 1.4.0 memory fixes already validated that compact item metadata matches the legacy NSURL-backed implementation on representative fixtures.
