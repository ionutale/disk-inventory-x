# Disk Inventory X

A macOS disk usage visualizer using treemaps. Originally created by
[Tjark Derlien](https://www.derlien.com/); this repository is a community
build that modernizes the project and includes performance and usability
fixes.

## Highlights

- **Bounded memory usage while scanning:** files and folders are streamed into
  a temporary per-document SQLite database instead of keeping the whole tree
  in RAM, so memory stays roughly bounded regardless of item count (at the cost
  of temporary scratch disk space; see below).
- **Non-blocking Move to Trash:** filesystem operations run on a background
  queue with a progress sheet, so the app stays responsive during slow or
  network-volume deletes.
- **Self-contained build:** no external OmniFrameworks checkout required.
  TreeMapView is vendored as GPL-3.0 source in
  `Frameworks/TreeMapViewSource/` and built reproducibly into
  `Frameworks/TreeMapView.framework` (universal `arm64` + `x86_64`).
- **Universal binary:** builds for Apple Silicon (`arm64`) and Intel (`x86_64`).
- **Modern deployment target:** macOS 12.0 or later.

## Download

Pre-built release archives are available on the
[Releases](../../releases) page.

The app is ad-hoc signed (not notarized with an Apple Developer ID), so macOS
may warn on first launch. Right-click the app and choose **Open**, or run:

```sh
xattr -cr "Disk Inventory X.app"
```

## Building

Requirements: macOS 12+ and Xcode.

To rebuild the vendored TreeMapView framework from source:

```sh
./Frameworks/TreeMapViewSource/build.sh
```

Then build the app:

```sh
xcodebuild \
  -project "Disk Inventory X.xcodeproj" \
  -scheme "Disk Inventory X" \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -derivedDataPath build/DerivedData \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  build
```

The app is produced at:

```text
build/DerivedData/Build/Products/Release/Disk Inventory X.app
```

## Scan storage and memory

Scanning stores the live folder/file tree in a per-scan SQLite database instead
of keeping the full tree in RAM. This keeps memory use roughly bounded instead
of growing with every scanned item. The app uses macOS's system `libsqlite3`,
so no external SQLite dependency is required.

Each scan gets its own persistent directory under Application Support:

```text
~/Library/Application Support/com.derlien.DiskInventoryX/
  latest.sqlite -> scans/<yyyyMMdd-HHmmss>-<8 hex>/scan.sqlite
  scans/<yyyyMMdd-HHmmss>-<8 hex>/scan.sqlite
```

`latest.sqlite` is a relative symlink that is atomically repointed at the most
recently completed scan. Refreshes build their replacement subtree in
`staging.sqlite` next to the live `scan.sqlite` and reset only that scratch
file at the start of the next refresh.

The app never deletes stored scan databases on its own: closing a document,
cancelling or failing a scan, replacing a document's scan, and refreshing all
leave the files in place. The only automatic prompt is a single Clean/Keep
dialog at app startup (default Keep); Clean removes the `scans/` contents, the
`latest.sqlite` link and legacy per-scan directories from older temp-based
builds. Set `DIX_SCAN_DATA_DIR` to override the Application Support root (tests
use this to stay in a sandbox).

Very large scans need disk space proportional to the number of scanned items —
roughly hundreds of MB for multi-million-file disks, depending on path lengths
and indexes. Stored scans stay on disk until the user chooses Clean at startup
or deletes them by hand.

## Scan database (for AI agents and scripts)

An AI agent or script can query the most recent completed scan directly with
`sqlite3`; the app does not need to be running:

```sh
DB="$HOME/Library/Application Support/com.derlien.DiskInventoryX/latest.sqlite"
sqlite3 "$DB" "SELECT path, physical_size, logical_size FROM nodes ORDER BY physical_size DESC LIMIT 20;"
sqlite3 "$DB" "SELECT name, physical_size FROM nodes WHERE parent_id = 1 ORDER BY physical_size DESC LIMIT 20;"
sqlite3 "$DB" "SELECT k.name, ks.count_all, ks.physical_all FROM kind_stats ks JOIN kinds k ON k.id = ks.kind_id ORDER BY ks.physical_all DESC LIMIT 20;"
sqlite3 "$DB" "SELECT path, reason FROM scan_errors LIMIT 20;"
```

`latest.sqlite` follows the most recent completed scan; previous scans remain
under `scans/` until the user chooses Clean in the startup prompt.

Schema (scan schema version 1):

- `meta` — `key`, `value`: `root_path`, `total_files`, `total_folders`,
  `total_bytes`, `elapsed`, `scan_physical_size`, `scan_show_packages`,
  `schema_version`.
- `nodes` — one row per scanned file/folder: `id`, `parent_id` (root is id 1),
  `name`, `path`, `kind_id`, `flags`, `logical_size`, `physical_size`,
  `child_count`, `package_ancestor_id`, `inside_package`. `logical_size` is the
  file size / sum of children; `physical_size` is allocated bytes (`st_blocks *
  512`) / sum of children.
- `flags` bits: `1` directory, `2` package, `4` symlink/alias, `8` inaccessible.
- `kinds` — `id`, `name` (file kind/UTI description).
- `kind_stats` — per-kind whole-root totals (`count_all`, `logical_all`,
  `physical_all`, and the `*_no_pkg` variants excluding package contents).
- `scan_errors` — `path`, `reason` for paths that could not be read.
- `skipped_paths` — `path` entries skipped by exclusion patterns.

## Continuous Integration and Releases

The workflow in `.github/workflows/build.yml`:

- rebuilds TreeMapView.framework from the vendored source,
- runs the model XCTest suite headlessly,
- builds the universal Release app on every push and pull request,
- verifies the architecture and code signature,
- packages `DiskInventoryX-<version>.zip` and `DiskInventoryX-<version>.dmg`
  with `SHA256SUMS.txt`,
- uploads the packages as a workflow artifact, and
- on tags matching `v*`, creates a GitHub Release and attaches the packages.

### Optional signing and notarization

By default CI produces an ad-hoc signed app. If you configure all of these
repository secrets, CI will also sign with a Developer ID, notarize and staple
the app and DMG:

- `MACOS_CERT_P12_BASE64` — base64-encoded Developer ID Application `.p12`
- `MACOS_CERT_PASSWORD` — password for the `.p12`
- `MACOS_SIGNING_IDENTITY` — e.g. `Developer ID Application: Your Name (TEAMID)`
- `APPLE_ID` — Apple ID for notarization
- `APPLE_TEAM_ID` — Apple Developer Team ID
- `APPLE_APP_SPECIFIC_PASSWORD` — app-specific password for notarization

To publish a release:

```sh
git tag -a v1.6.0 -m "Disk Inventory X 1.6.0"
git push origin v1.6.0
```

## Credits and License

- Original Disk Inventory X and TreeMapView by Tjark Derlien.
- TreeMapView framework Apple Silicon/macOS updates from the
  [treemapview-framework](https://github.com/KeitaIkeda/treemapview-framework)
  project.
- OmniFrameworks dependency removed using small local replacement categories
  in `OmniReplacements.h` / `OmniReplacements.m`.

Licensed under the GNU General Public License v3.0 or later. See `COPYING`.
