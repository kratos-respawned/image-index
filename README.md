# ImageIndex

A fully local, Photos-style gallery for any folder or external drive — semantic
search ("blue sky yellow flowers"), date-aware queries ("beach last december"),
people (face clustering + naming), places, OCR'd screenshots, and videos in the
timeline. Everything runs on-device (Neural Engine + Apple Intelligence); the
index lives on the drive itself in `.imageindex/` and travels with it.

See `PLAN.md` for architecture, decisions, and the milestone ledger.

## Requirements

- Apple Silicon Mac, macOS 26+ (Apple Intelligence optional — enables
  natural-language date parsing; everything else works without it)
- Xcode 26+ (build only)
- XcodeGen (`brew install xcodegen`, or drop the release binary at
  `tools/xcodegen/bin/xcodegen`)

## Build & run

```bash
# Core library + CLI + tests (no Xcode project involved)
cd Core && swift test && cd ..

# The app
xcodegen generate            # or ./tools/xcodegen/bin/xcodegen generate
xcodebuild -project ImageIndex.xcodeproj -scheme ImageIndex -configuration Debug build
open build/Build/Products/Debug/ImageIndex.app   # with -derivedDataPath build
```

Or open `ImageIndex.xcodeproj` in Xcode and ⌘R.

First indexing run downloads the MobileCLIP search models (~200 MB,
sha256-pinned, cached forever in Application Support).

### Face model (People feature, one-time)

Apple ships no public face-identity model, so stock SFace from the OpenCV Zoo
(Apache-2.0) is converted locally:

```bash
python3.9 -m venv /tmp/facevenv
/tmp/facevenv/bin/pip install torch coremltools onnx onnx2torch onnxruntime
/tmp/facevenv/bin/python tools/convert_sface_model.py face_recognition_sface_2021dec.onnx
```

The next index run (⌘R in the app) picks it up and People appears.

### CLI

```bash
Core/.build/debug/imageindex-cli index  <folder>     # scan + full pipeline
Core/.build/debug/imageindex-cli search <folder> beach sunset 2023
Core/.build/debug/imageindex-cli stats  <folder>
```

## Distributing to friends

```bash
./scripts/release.sh 0.2.0
```

Produces `dist/ImageIndex-0.2.0.zip` — a Release build, ad-hoc signed, with
your converted face model bundled in (so People works for them out of the box).

Recipients need an Apple Silicon Mac on macOS 26+. Because the app isn't
notarized, the **first** launch needs right-click → Open → Open (or
`xattr -dr com.apple.quarantine /Applications/ImageIndex.app`). To ship
without that prompt, sign with a paid Apple Developer ID and notarize:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" ./scripts/release.sh 0.2.0
xcrun notarytool submit dist/ImageIndex-0.2.0.zip --keychain-profile <profile> --wait
xcrun stapler staple build/release/Build/Products/Release/ImageIndex.app
```

## License notes

- MobileCLIP weights: Apple ML research license (via `apple/coreml-mobileclip`)
- Face embedder: OpenCV Zoo SFace, Apache-2.0
- CLIP BPE merges: OpenAI CLIP, MIT · Cities data: GeoNames (CC-BY)

Personal-use friendly; review the above before any commercial distribution.
