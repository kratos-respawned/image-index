import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import ImageIndexCore

// MARK: - Fixtures

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "imageindex-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func solidImage(width: Int, height: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

private func writeImage(_ image: CGImage, to url: URL, type: UTType, properties: [CFString: Any]? = nil) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
    #expect(CGImageDestinationFinalize(destination))
}

// MARK: - DayKey & EXIF parsing

@Test func dayKeyFromExifDate() {
    let tz = TimeZone(secondsFromGMT: 19800)! // +05:30
    let date = MetadataReader.parseExifDate("2023:08:15 14:30:00", timeZone: tz)
    #expect(date != nil)
    #expect(DayKey.make(from: date!, timeZone: tz) == "2023-08-15")
    #expect(DayKey.date(from: "2023-08-15", timeZone: tz) != nil)
    #expect(DayKey.date(from: "0000-00-00") == nil)
}

@Test func exifOffsetParsing() {
    #expect(MetadataReader.timeZone(fromOffset: "+05:30")?.secondsFromGMT() == 19800)
    #expect(MetadataReader.timeZone(fromOffset: "-08:00")?.secondsFromGMT() == -28800)
    #expect(MetadataReader.timeZone(fromOffset: "Z")?.secondsFromGMT() == 0)
    #expect(MetadataReader.timeZone(fromOffset: "garbage") == nil)
}

@Test func exifDateRejectsGarbage() {
    #expect(MetadataReader.parseExifDate("    :  :     :  :  ", timeZone: .current) == nil)
    #expect(MetadataReader.parseExifDate("not a date", timeZone: .current) == nil)
}

// MARK: - Scanner

@Test func scannerFindsImagesOnly() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let image = solidImage(width: 40, height: 30)
    try writeImage(image, to: dir.appending(path: "a.png"), type: .png)
    try FileManager.default.createDirectory(at: dir.appending(path: "sub"), withIntermediateDirectories: true)
    try writeImage(image, to: dir.appending(path: "sub/b.jpg"), type: .jpeg)
    try Data("hello".utf8).write(to: dir.appending(path: "notes.txt"))
    try Data("export const x = 1".utf8).write(to: dir.appending(path: "module.ts")) // TypeScript, not MPEG-TS
    try writeImage(image, to: dir.appending(path: ".hidden.png"), type: .png)

    var found: [String] = []
    var dirs: [String: String] = [:]
    let total = try FileScanner.scanTree(root: dir, onDirectory: { scanned in
        found.append(contentsOf: scanned.files.map(\.relPath))
        dirs[scanned.relPath] = scanned.fingerprint
    })

    #expect(total == 2)
    #expect(Set(found) == Set(["a.png", "sub/b.jpg"]))
    #expect(Set(dirs.keys) == Set(["", "sub"]))
    #expect(found.allSatisfy { rel in
        rel.contains("/") ? rel.hasPrefix("sub/") : true
    })

    // Fingerprints are stable across identical rescans…
    let again = try FileScanner.scanDirectory(root: dir, relPath: "sub")
    #expect(again.fingerprint == dirs["sub"])
    // …and change when content changes.
    try writeImage(image, to: dir.appending(path: "sub/c.jpg"), type: .jpeg)
    let changed = try FileScanner.scanDirectory(root: dir, relPath: "sub")
    #expect(changed.fingerprint != dirs["sub"])
}

// MARK: - Metadata

@Test func metadataReadsExifAndGPS() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appending(path: "exif.jpg")
    let properties: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2023:08:15 14:30:00",
            kCGImagePropertyExifOffsetTimeOriginal: "+05:30",
        ],
        kCGImagePropertyGPSDictionary: [
            kCGImagePropertyGPSLatitude: 15.4989,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 73.8278,
            kCGImagePropertyGPSLongitudeRef: "E",
        ],
    ]
    try writeImage(solidImage(width: 64, height: 48), to: url, type: .jpeg, properties: properties)

    let update = MetadataReader.read(assetID: 1, fileURL: url)
    #expect(update.failed == false)
    #expect(update.width == 64)
    #expect(update.height == 48)
    #expect(update.dayKey == "2023-08-15")
    #expect(update.tzOffsetMinutes == 330)
    #expect(abs((update.lat ?? 0) - 15.4989) < 0.01)
    #expect(abs((update.lon ?? 0) - 73.8278) < 0.01)
}

// MARK: - Database & indexer

@Test func indexerEndToEnd() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let image = solidImage(width: 32, height: 32)
    for i in 0..<5 {
        try writeImage(image, to: dir.appending(path: "p\(i).jpg"), type: .jpeg)
    }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let indexer = Indexer(db: db, root: dir, rootID: rootID)
    try await indexer.run()

    let counts = try db.counts()
    #expect(counts.photos == 5)
    #expect(counts.metaDone == 5)
    #expect(counts.metaPending == 0)

    let stubs = try db.timelineStubs()
    #expect(stubs.count == 5)
    let sorted = stubs.sorted { ($0.dayKey, $0.takenAt, $0.id) < ($1.dayKey, $1.takenAt, $1.id) }
    #expect(stubs == sorted)
}

/// Replicates the indexer's merkle walk for tests; returns dirs (checked, changed).
@discardableResult
private func merkleScan(db: LibraryDatabase, root: URL, rootID: Int64) throws -> (checked: Int, changed: Int) {
    let gen = try db.beginScan(rootID: rootID)
    let stored = try db.dirFingerprints(rootID: rootID)
    var checked = 0
    var changed = 0
    try FileScanner.scanTree(root: root, onDirectory: { scanned in
        checked += 1
        if stored[scanned.relPath] == scanned.fingerprint {
            try db.touchDirectory(rootID: rootID, relPath: scanned.relPath, scanGen: gen)
        } else {
            changed += 1
            try db.upsertDiscovered(scanned.files, rootID: rootID, scanGen: gen)
            try db.upsertDirectory(rootID: rootID, relPath: scanned.relPath, fingerprint: scanned.fingerprint, scanGen: gen)
            try db.markMissingInDirectory(rootID: rootID, dirPath: scanned.relPath, scanGen: gen)
        }
    })
    changed += try db.removeUnseenDirectories(rootID: rootID, scanGen: gen)
    try db.finishScan(rootID: rootID, scanGen: gen)
    return (checked, changed)
}

@Test func merkleRescanSkipsUnchangedAndMarksMissing() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let image = solidImage(width: 32, height: 32)
    try FileManager.default.createDirectory(at: dir.appending(path: "stable"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dir.appending(path: "busy"), withIntermediateDirectories: true)
    try writeImage(image, to: dir.appending(path: "stable/keep.jpg"), type: .jpeg)
    try writeImage(image, to: dir.appending(path: "busy/gone.jpg"), type: .jpeg)

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)

    let first = try merkleScan(db: db, root: dir, rootID: rootID)
    #expect(first.changed == first.checked) // everything is new
    #expect(try db.counts().total == 2)

    // Nothing changed → every node verifies, none re-upserts.
    let second = try merkleScan(db: db, root: dir, rootID: rootID)
    #expect(second.checked == 3)
    #expect(second.changed == 0)
    #expect(try db.counts().total == 2)

    // Mark the stable file's metadata done; delete the other file.
    var update = MetadataUpdate(assetID: try db.pendingMetadataBatch(limit: 1)[0].id)
    update.width = 32
    try db.applyMetadata([update])
    try FileManager.default.removeItem(at: dir.appending(path: "busy/gone.jpg"))

    let third = try merkleScan(db: db, root: dir, rootID: rootID)
    #expect(third.changed == 1) // only "busy" was touched

    let counts = try db.counts()
    #expect(counts.total == 1)
    #expect(counts.missing == 1)
    #expect(try db.timelineStubs().count == 1)
}

@Test func deletedDirectoryMarksWholeSubtreeMissing() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let image = solidImage(width: 32, height: 32)
    try FileManager.default.createDirectory(at: dir.appending(path: "trip/day1"), withIntermediateDirectories: true)
    try writeImage(image, to: dir.appending(path: "trip/day1/a.jpg"), type: .jpeg)
    try writeImage(image, to: dir.appending(path: "trip/day1/b.jpg"), type: .jpeg)

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    try merkleScan(db: db, root: dir, rootID: rootID)
    #expect(try db.counts().total == 2)

    try FileManager.default.removeItem(at: dir.appending(path: "trip"))
    try merkleScan(db: db, root: dir, rootID: rootID)
    #expect(try db.counts().total == 0)
    #expect(try db.counts().missing == 2)
}

@Test func contentHashDedupAdoptsDerivedWork() throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    try writeImage(solidImage(width: 64, height: 64), to: dir.appending(path: "original.jpg"), type: .jpeg)
    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    try merkleScan(db: db, root: dir, rootID: rootID)

    // Metadata + ML done for the original.
    let originalID = try db.pendingMetadataBatch(limit: 1)[0].id
    var meta = MetadataReader.read(assetID: originalID, fileURL: dir.appending(path: "original.jpg"))
    #expect(meta.contentHash != nil)
    try db.applyMetadata([meta])
    var ml = MLResult(assetID: originalID)
    ml.clip = EmbeddingMath.float16Data([Float](repeating: 0.044, count: 512))
    ml.tags = [TagScore(label: "square", confidence: 0.9)]
    try db.applyMLResults([ml], mlVersion: currentMLVersion)
    try db.storeOCR([(assetID: originalID, text: "hello dedup")], failedIDs: [])

    // A byte-identical copy appears under a new name.
    try FileManager.default.copyItem(
        at: dir.appending(path: "original.jpg"),
        to: dir.appending(path: "renamed-copy.jpg")
    )
    try merkleScan(db: db, root: dir, rootID: rootID)
    let pending = try db.pendingMetadataBatch(limit: 10)
    #expect(pending.count == 1)
    let copyID = pending[0].id
    meta = MetadataReader.read(assetID: copyID, fileURL: dir.appending(path: "renamed-copy.jpg"))
    try db.applyMetadata([meta])

    let adopted = try db.adoptDerivedWork(forAssets: [copyID])
    #expect(adopted.count == 1)
    #expect(adopted[0].donorID == originalID)

    // The copy is fully indexed without any ML work.
    #expect(try db.countPendingML(mlVersion: currentMLVersion) == 0)
    #expect(try db.countPendingOCR() == 0)
    #expect(Set(try db.ftsMatches(in: .tags, query: "square")) == Set([originalID, copyID]))
    #expect(Set(try db.ftsMatches(in: .ocr, query: "dedup")) == Set([originalID, copyID]))
}

@Test func iso6709LocationParsing() {
    let goa = VideoMetadataReader.parseISO6709("+15.4989+073.8278+007.000/")
    #expect(goa != nil)
    #expect(abs((goa?.lat ?? 0) - 15.4989) < 0.001)
    #expect(abs((goa?.lon ?? 0) - 73.8278) < 0.001)

    let negative = VideoMetadataReader.parseISO6709("-33.8688+151.2093/")
    #expect(negative?.lat == -33.8688)
    #expect(VideoMetadataReader.parseISO6709("garbage") == nil)
    #expect(VideoMetadataReader.parseISO6709("+0.0+0.0/") == nil)
}

@Test func thumbnailStoreGeneratesAndCaches() async throws {
    let dir = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    try writeImage(solidImage(width: 800, height: 600), to: dir.appending(path: "big.jpg"), type: .jpeg)
    let db = try LibraryDatabase.open(at: dir)
    let store = ThumbnailStore(root: dir, thumbsDir: db.thumbsDirectory)

    let thumb = await store.thumbnail(assetID: 42, relPath: "big.jpg")
    #expect(thumb != nil)
    #expect(max(thumb!.width, thumb!.height) <= Int(ThumbnailStore.maxPixel))

    // Disk layer must now exist.
    let diskURL = ThumbnailStore.diskURL(thumbsDir: db.thumbsDirectory, assetID: 42)
    #expect(FileManager.default.fileExists(atPath: diskURL.path))
}
