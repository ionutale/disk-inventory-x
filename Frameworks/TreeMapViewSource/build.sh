#!/bin/bash
# Builds the vendored TreeMapView.framework as a universal (arm64 + x86_64)
# release framework and installs it in Frameworks/TreeMapView.framework.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
DERIVED_DATA="${TMPDIR:-/tmp}/treemapview-build-derived"
DEST="$REPO_ROOT/Frameworks/TreeMapView.framework"

xcodebuild \
  -project "$SCRIPT_DIR/TreeMapView.xcodeproj" \
  -scheme TreeMapView \
  -configuration Release \
  -destination "generic/platform=macOS" \
  -derivedDataPath "$DERIVED_DATA" \
  ARCHS="arm64 x86_64" \
  ONLY_ACTIVE_ARCH=NO \
  MACOSX_DEPLOYMENT_TARGET=12.0 \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGN_STYLE=Manual \
  DEVELOPMENT_TEAM="" \
  build

BUILT="$DERIVED_DATA/Build/Products/Release/TreeMapView.framework"
test -d "$BUILT"

rm -rf "$DEST"
mkdir -p "$DEST"
ditto "$BUILT" "$DEST"

# Make sure the bundled framework really is universal.
lipo -info "$DEST/Versions/A/TreeMapView"
