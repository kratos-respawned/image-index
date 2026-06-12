#!/bin/bash
# Build a distributable ImageIndex.app zip.
#
#   ./scripts/release.sh [version]            # ad-hoc signed (friends right-click → Open)
#   SIGN_IDENTITY="Developer ID Application: …" ./scripts/release.sh 0.2.0
#
# If the face model exists locally (tools/convert_face_model.py), it is
# bundled into the app so recipients get the People feature out of the box.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-0.2.0}"
XCODEGEN="./tools/xcodegen/bin/xcodegen"
[ -x "$XCODEGEN" ] || XCODEGEN="xcodegen"

"$XCODEGEN" generate >/dev/null
# arm64 only: Float16/ANE code has no x86_64 story, and the app requires
# Apple Silicon anyway. Command-line overrides reach SPM packages too
# (Release otherwise builds universal via ONLY_ACTIVE_ARCH=NO).
xcodebuild -project ImageIndex.xcodeproj -scheme ImageIndex \
    -configuration Release -derivedDataPath build/release \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES build \
    | grep -E "error:|BUILD"

APP="build/release/Build/Products/Release/ImageIndex.app"
[ -d "$APP" ] || { echo "build failed"; exit 1; }

FACE_MODEL="$HOME/Library/Application Support/ImageIndex/models/facenet_vggface2.mlpackage"
if [ -d "$FACE_MODEL" ]; then
    rm -rf "$APP/Contents/Resources/facenet_vggface2.mlpackage"
    cp -R "$FACE_MODEL" "$APP/Contents/Resources/"
    echo "✓ face model bundled (People works out of the box)"
else
    echo "⚠ no face model at $FACE_MODEL — recipients won't get People until they run tools/convert_face_model.py"
fi

# Bundle modified → re-sign (ad-hoc unless SIGN_IDENTITY is set).
IDENTITY="${SIGN_IDENTITY:--}"
codesign --force --sign "$IDENTITY" \
    --entitlements App/ImageIndex.entitlements "$APP"
echo "✓ signed with: $IDENTITY"

mkdir -p dist
ZIP="dist/ImageIndex-$VERSION.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
echo "✓ $ZIP  ($(du -h "$ZIP" | cut -f1))"
echo
echo "Recipients (Apple Silicon Mac, macOS 26+):"
echo "  1. Unzip, drag ImageIndex.app to /Applications"
echo "  2. First launch: RIGHT-CLICK the app → Open → Open (unsigned-app prompt, once)"
echo "     or: xattr -dr com.apple.quarantine /Applications/ImageIndex.app"
echo "  3. First indexing run downloads the search models (~200 MB, one time)"
