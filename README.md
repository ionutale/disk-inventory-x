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

Scanning stores the live folder/file tree in a temporary per-document SQLite
database instead of keeping the full tree in RAM. This keeps memory use roughly
bounded instead of growing with every scanned item. The app uses macOS's system
`libsqlite3`, so no external SQLite dependency is required.

The temporary database is created under the system temporary directory, one
per open document, and is deleted when the document closes or the scan is
cancelled or fails. It is a scratch store for the current session, not a
persistent scan history or archive.

Very large scans temporarily need scratch disk space proportional to the
number of scanned items — roughly hundreds of MB for multi-million-file disks,
depending on path lengths and indexes. Make sure the system temporary volume
has sufficient free space when scanning large volumes.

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
