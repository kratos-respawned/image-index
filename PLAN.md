# ImageIndex — local gallery + semantic search for an SSD photo archive

Owner: Gaurav · Machine: MacBook Pro M4 Pro, 24 GB, macOS 26.5, Xcode 26.5 · Started: 2026-06-12

Fully local app. The index lives **on the drive itself** (`<root>/.imageindex/`), so it travels with the SSD.
Network is used for exactly three things, all optional: reverse-geocoding refinement (CLGeocoder),
one-time ML model downloads, and map tiles in the info panel. Everything else works offline.

## Locked decisions

| Area | Decision |
|---|---|
| UI | SwiftUI, macOS 26 min target, `NavigationSplitView` + day-sectioned `LazyVGrid` |
| Store | SQLite on the SSD via GRDB (WAL) · FTS5 for tags/OCR/filenames · R*Tree for geo |
| Semantic search | MobileCLIP (Apple's Core ML release, downloaded first-run) — image+text dual encoder; brute-force cosine via Accelerate/vDSP over in-RAM Float16 matrix |
| Tags / OCR / face detect / aesthetics | Vision framework |
| Face identity | Open-source ArcFace-family Core ML model (Apple has no public face-ID embedding API). Non-commercial license — fine for a personal tool |
| Query parsing | FoundationModels `@Generable` guided generation → `{dateRange, place, person, freeText}`, regex/NSDataDetector fallback |
| Fuzzy tag matching | `NLContextualEmbedding` (see study below) |
| Geocoding | **Hybrid**: offline GeoNames nearest-city immediately at index time → CLGeocoder (network, what Photos uses) refines lazily, rate-limited ~1 req/s, deduped by ~1 km grid cell, cached forever in `places` |
| Map | MapKit mini-map pin in the Info inspector (free for native apps, no key/quota) |
| Metadata / decode / thumbs | ImageIO header-only reads; downsampled decodes; 512 px HEIC thumbnail cache |
| Concurrency | Swift 6 strict concurrency; actor-owned pipeline; width-limited TaskGroups |
| Dependencies | GRDB + vendored CLIP tokenizer. Nothing else. |

### API studies (verified on this machine, 2026-06-12)

- **FoundationModels**: `SystemLanguageModel.default.availability` → **AVAILABLE** (Apple Intelligence is on). Query parser is a go.
- **NLContextualEmbedding** (NaturalLanguage): loads, dim **512**, **20 Latin-script languages**, assets already on disk, ~12 ms/sentence, mean-pooling works. **Text-only — cannot embed images**, so it cannot do text→image search and does not replace CLIP. Role here: M3 query-side fuzzy tag matching ("puppy" ↔ tag "dog") and synonym/multilingual-ish normalization. No Devanagari support in this asset (Latin script only).
- **MobileCLIP**: exact Core ML artifact names/URLs to be verified at M2 against Apple's official release; downloads are sha256-pinned, cached in Application Support. Fallbacks if awkward: OpenCLIP→coremltools conversion, or another small open dual encoder. Decision stands: small downloadable models are fine.

## Storage layout

```
<chosen root>/
  .imageindex/
    index.db          SQLite (WAL): roots, assets, places, embeddings, tags, ocr, faces, clusters, people
    thumbs/ab/<id>.heic   512px thumbnails, sharded by id
    cloud-sync.json   local-only push ledger (library id, uploaded-thumb versions, remote ids)
~/Library/Application Support/ImageIndex/
    models/           downloaded Core ML models (CLIP, face embedder)
    libraries.json    recent libraries + security-scoped bookmarks (app side, not on drive)
    cloud/<libid>/    materialized cloud libraries: .imageindex/index.db + lazily fetched thumbs
```

## Cloud adapter (v0.3 axis — r2-drive-backend)

Two doors on the welcome screen, same browsing machinery behind both:
**This Mac** (folder picker, everything as before) and **Cloud**
(better-auth sign-in/sign-up against the `r2-drive-backend` Cloudflare
Worker, server URL in Settings ⌘,).

- Indexing always happens locally. "Sync to Cloud" pushes, in order:
  thumbnails, the **original files** (gdrive mode — mirrored to a
  user-visible drive folder named after the library, each image with a
  512px JPEG companion at `thumb/<key>` so the web UI shows previews),
  an `index.db` snapshot (GRDB backup, WAL-safe), and last the merkle
  manifest. System objects live under
  `.imageindex/<libraryID>/{manifest.json, index.db, thumbs/ab/<id>.heic}`
  (dot-prefixed so the backend's hidden-namespace rule keeps them out of
  web listings — see r2-drive-backend/IMAGEINDEX-BACKEND-PLAN.md).
- The manifest carries the per-directory merkle fingerprints (same values
  the rescan diff uses), a root hash, the index.db sha256, and an
  assetID → remote-object-id map for thumbnails.
- Browse side: fetch manifest, compare `indexDBHash` with the cached copy,
  download `index.db` only when it changed, then run every query
  (timeline/search/people/places) locally against the downloaded index.
  Thumbnails stream in lazily (one presign per image) and cache on disk;
  the viewer downloads full-res originals once into the cache on open, and
  videos stream straight off a presigned URL.
- Change detection on push is a local ledger (`cloud-sync.json`): thumb
  size+mtime versions + last uploaded db hash. Lost ledger or a wiped
  remote heals: name collisions list-delete-retry, and a lib folder with
  no manifest resets the ledger for a clean full re-upload.
- Backend contract quirks the client encodes: cookie session only (no
  bearer plugin), sizes sent in bytes but stored/returned in KB, duplicate
  names per folder rejected (replace = delete + re-upload), folder names
  normalized server-side (lowercase, spaces/hyphens → `_`), parents must
  exist before writes, email verification required before first sign-in.
- `imageindex-cli cloud signup|sync|libs|pull` drives all of it headlessly
  (server via `IMAGEINDEX_SERVER`, default `http://localhost:8787`).

Indexing is **resumable**: per-asset status flags (`status_meta`, `status_ml`, `status_face`, `ml_version`) — kill the app mid-index and it continues; bump a model version and only stale rows re-run. Newest photos index first.

---

## Milestones

### M0 — Walking skeleton (browse any folder Photos-style) — current
- [x] Repo scaffolding: `Core/` SPM package (lib + CLI + tests) + XcodeGen app project, sandbox + bookmarks + network entitlements
- [x] SQLite schema v1 (`roots`, `assets`) + GRDB migrations, WAL
- [x] Discover pass: enumerate → batched upserts; rescan-safe (scan generation counter, missing-file marking, mtime/size change resets stage flags)
- [x] Metadata pass: EXIF capture date (+tz offset), GPS, dimensions(+orientation), camera via ImageIO header reads; newest-first; width-limited concurrency; resumable
- [x] Thumbnail store: NSCache memory layer + on-drive HEIC disk layer; downsampled ImageIO decode (never full-res in RAM); in-flight request de-dupe
- [x] App shell: welcome screen + folder picker + persisted security-scoped bookmarks + recents
- [x] Timeline: day-sectioned `LazyVGrid`, pinned date headers, bottom-anchored scroll (newest at bottom, like Photos)
- [x] Viewer overlay: double-click to open, ←/→ navigate, Esc closes, downsampled-to-screen decode
- [x] Sidebar with indexing progress (phase + counts), People/Places placeholders
- [x] `imageindex-cli index|stats <path>` — smoke-tested: 6 HEICs discovered + metadata in <0.1 s, DB verified
- [x] Unit tests: migrations, scanner filtering, rescan upsert semantics, EXIF/GPS parse, day-key — 8/8 passing
- [ ] App verified end-to-end with a real folder pick (app builds & launches; awaiting first human folder pick + visual check of grid/viewer)

Deferred within M0: pause/resume button wiring, EXIF-aspect-correct (non-square) cells, scroll position restore.

### M1 — Timeline complete
- [x] Zoom ladder: pinch-to-zoom (trackpad `MagnifyGesture`, one continuous pinch steps multiple levels) + ⌘+/⌘− + Days/Weeks/Months toolbar control. Zoom in → fewer/bigger cells; zoom out → more columns, then regroup day → week → month. Time position preserved across regroups (top-visible asset re-anchored); zoom level persisted across launches. Section builder lives in Core with unit tests.
- [x] Rescan-on-relaunch diff (works since M0: every library open re-runs the scan generation; unchanged files keep progress)
- [x] Reveal in Finder (M0 context menu)
- [ ] Year tier with representative covers (wants the aesthetics score → revisit after M3)
- [ ] Profile grid with Instruments (SwiftUI template) against the real SSD library — gate for windowing work
- [ ] Pause/resume + thermal throttle + ETA in progress UI
- [ ] Selection model + basic Cmd-C copy
- [ ] (If profiling demands) windowed timeline data source → `NSCollectionView` fallback

### M2 — Semantic search — DONE 2026-06-12
- [x] Model manager: sha256-pinned manifest (bundled), one-time download to Application Support, compile + cache; indexing degrades gracefully offline and resumes later
- [x] MobileCLIP-S2 image+text encoders on ANE — verified & pinned from `apple/coreml-mobileclip` (HF); input/output names + size read from model description (S0/S1/B-LT = manifest swap)
- [x] CLIP BPE tokenizer written in Swift against bundled OpenAI merges (MIT) — verified against the canonical reference vector ("a photo of a cat" → 49406,320,1125,539,320,2368,49407). Gotcha found: merges lines can legitimately start with `#`; only the `#version` header may be skipped
- [x] `embeddings` table (Float16 BLOB, schema v2) + in-RAM Float32 matrix + `vDSP_mmul` cosine top-K with relative-window + floor cutoff
- [x] Embedding pass in indexer: one ~1024px decode per photo → 512px thumbnail backfill + CLIP embedding (Core ML centerCrop); newest-first; resumable; `ml_version` stamped; model failures can't wedge the loop
- [x] Search field in toolbar → debounced semantic results grid (viewer works from results); "getting ready" state while models prepare
- [x] `imageindex-cli models|search` — eval on color wallpapers: "blue abstract background" → Blue ones top, "green"/"warm orange sunset colors" → exact hits; ~166 ms/query after first-query model load
- [ ] Eval pass on the real 12 GB library (Gaurav: try "blue sky", "yellow flowers", people/scene queries — tune scoreFloor/relativeWindow if too strict/loose)

### M3 — Search depth: tags, OCR, places, natural-language queries
- [x] Vision `ClassifyImageRequest` tags (+confidence ≥0.25, top 20) + FTS5 mirror (incl. filename words) — folded into the unified ML pass (`ml_version` 2; older rows re-process automatically)
- [x] `RecognizeTextRequest` OCR as trailing pass (`.fast`, 1600px decode) + FTS5 — screenshots searchable by their text ("pagarbook" → invoice fixture, verified)
- [x] `CalculateImageAestheticsScoresRequest` → `aesthetic` + utility flag stored (covers/tiebreak wiring later)
- [x] FoundationModels query parser (`@Generable` date extraction, date-hint regex gate so only date-y queries pay LLM latency, per-query cache) + regex fallback (years/months/yesterday) — "blue 2024" → freeText + 2024 range, returned only the 2024 blue image (verified)
- [x] Hybrid ranking: day-key range as hard SQL filter ∩ RRF fusion of (CLIP cosine ⊕ tags BM25 ⊕ OCR BM25); dates-only queries browse newest-first
- [x] FM prompt polish: freeText instructed to never contain time words
- [x] Places: bundled GeoNames cities1000 extract (170k cities + admin1 names, 5.7 MB TSV) → offline nearest-city in a geocode pass (grid-bucketed equirectangular lookup, ~1 km place cells shared between photos); verified Calangute/Goa + Bengaluru/Karnataka from raw GPS
- [x] CLGeocoder refinement queue: most-used cells first, 1.3 s throttle, 300/session cap, failures marked so they can't wedge the queue, offline = pause until next session; names cached forever in `places`
- [x] Place words live in the same FTS labels as tags+filename (one shared rebuild keeps geocode/ML/refine passes consistent) — "goa" search verified
- [x] Places sidebar section: top places with counts → place grid view
- [x] Info inspector (⌘I): preview, capture date, dimensions/size, camera, quality score, tags, place + MapKit mini-map pin, OCR text disclosure, Reveal in Finder. Single-click inspects (ring highlight), viewer keeps it in sync
- [ ] NLContextualEmbedding fuzzy tag matcher (embed Vision label vocabulary once; cosine-match query terms)

### M4 — People + incremental scanning (built 2026-06-12)
- [x] **Merkle-fingerprint scan** (replaces full re-enumeration *and* the briefly-considered FSEvents design, rejected because the SSD gets written by iPhones/Androids that leave no fseventsd journal): every open walks the tree comparing per-directory fingerprints (direct children names+sizes+mtimes); matching nodes are skipped entirely, mismatched nodes re-upsert + re-check missing, vanished dirs mark their whole subtree missing. Trusts the filesystem, not an OS journal. Manual Rescan button (⌘R)
- [x] **Content-hash dedup**: size+head+tail hash computed in the metadata pass; renamed/moved/copied files adopt the donor's embedding, tags, OCR, faces, flags, and thumbnail instead of recomputing (verified: rename → EXIF date kept, embedding adopted, old path missing, search still hits)
- [x] Face detection + landmarks (Vision `VNDetectFaceLandmarksRequest`), eye-line alignment into 160×160 crops, min-size + confidence gating
- [x] Face identity embedder: facenet-pytorch InceptionResnetV1/VGGFace2 (MIT) converted locally by `tools/convert_face_model.py` (Apple has no public face-ID API; conversion runs on Gaurav's say-so — see Build & run). Pipeline lies dormant until the .mlpackage exists, then activates on next index run
- [x] `faces`/`clusters`/`people` tables (schema v6); greedy quality-first centroid clustering (cos ≥ 0.62), incremental by construction; cover faces auto-picked
- [x] People sidebar section (clusters ≥3 faces, named first) → person grid with inline naming, photo/face counts, "Merge into…" menu
- [x] Person names join the shared search labels → "priya beach 2023" works through the existing hybrid ranking
- [ ] Verify clustering quality on the real library once the model is generated; tune `clusterThreshold` (0.62) if people split/merge wrongly
- [ ] Merge *suggestions* (close centroids), "not this person" face removal, hide cluster
- [ ] Stale rows in the in-RAM vector matrix for missing assets (filtered from results; compact the matrix periodically)

### M5 — Living library
- [x] Videos in timeline (no indexing/search, per Gaurav): AVFoundation creation date + ISO 6709 GPS + duration + orientation-corrected dimensions in the metadata pass; poster-frame thumbnails (1s in, same HEIC cache); duration badge on cells; AVKit player in the viewer; places work for videos; excluded from ML/OCR/faces/search
- [x] Viewer UX round: inspector docks INSIDE the viewer (⌘I / ⓘ) so ←/→ updates metadata live; Esc scrolls the grid back to the viewed photo with the selection ring on it; viewer scoped to the grid it opened from (search results / place / person — no more leaking outside scope)
- [x] Keyboard grid navigation: arrows move the selection (↑↓ by row), Space/Return open the viewer, grid refocuses on click and after viewer close
- [x] Elastic pinch: grid follows fingers as a damped transform, commits the zoom level on release, springs back when released near 1×
- [ ] Semantic video search via keyframes (deferred — "we'll later figure out video pipeline")
- [ ] Favorites, multi-select batch operations, drag-out/copy
- [ ] Settings: OCR accuracy, thumb size, indexing throttle, re-index library
- [ ] Stretch: duplicate detection (content hash), Spotlight donation

---

## Backlog
- Year/month scrubber rail on the right edge (deprioritized 2026-06-12 in favor of M2)

## Face model (one-time, user-run)

The face embedder is converted locally (downloads the VGGFace2 checkpoint from
facenet-pytorch's GitHub release and runs it through coremltools):

```bash
python3 -m venv /tmp/facevenv && /tmp/facevenv/bin/pip install torch facenet-pytorch coremltools
/tmp/facevenv/bin/python tools/convert_face_model.py
```

Writes `facenet_vggface2.mlpackage` into both Application Support model dirs.
The next index run (or ⌘R) picks it up and the People section appears.

## Build & run

```bash
# Core library + CLI + tests (no Xcode project needed)
cd Core && swift build && swift test

# The app
xcodegen generate          # regenerates ImageIndex.xcodeproj (gitignored)
xcodebuild -project ImageIndex.xcodeproj -scheme ImageIndex -configuration Debug build
# or: open ImageIndex.xcodeproj and ⌘R
```

## Risk ledger

1. **SwiftUI grid at 300k cells** — gate at M1 with Instruments on the real library; mitigation ladder: sectioned lazy grid (done) → time-windowed data source → NSCollectionView wrap.
2. **Full timeline reload during indexing** — debounced (1 s) snapshot reloads for now; move to incremental section updates if diffing hitches.
3. **MobileCLIP artifact churn** — verify URLs/names at M2; conversion fallbacks listed above.
4. **ArcFace license is non-commercial** — fine for personal use; MIT FaceNet-lineage alternative if this ever ships.
5. **EXIF timezone often missing** — day grouping falls back to current timezone; documented behavior.
6. **CLGeocoder throttling** — strict client-side rate limit + permanent cache + offline fallback ordering.
7. **Blocking I/O on the cooperative pool** (scan + sync GRDB writes in v1) — acceptable on 12 cores; move scanning to a dedicated thread if starvation shows in profiling.
