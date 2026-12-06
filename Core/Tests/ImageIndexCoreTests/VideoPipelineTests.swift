import Testing
import Foundation
@testable import ImageIndexCore

private func unit(_ angle: Float) -> [Float] { [cos(angle), sin(angle)] }

@Test func videoSplitsIntoScenesAndWeighsTagsByDuration() {
    var segmenter = VideoSegmenter()
    let slowPanThenCut: [(time: Double, vector: [Float], tag: String)] = [
        (0, unit(0), "beach"),
        (1, unit(0.3), ""),
        (2, unit(0.6), ""),
        (3, unit(0.9), "boat"),
        (4, unit(2.0), "cake"),
    ]
    for frame in slowPanThenCut where segmenter.startsNewSegment(time: frame.time, vector: frame.vector) {
        segmenter.describeLastSegment(tags: [TagScore(label: frame.tag, confidence: 1)], text: nil)
    }
    let segments = segmenter.finish(duration: 10)

    #expect(segments.map(\.start) == [0, 3, 4])
    #expect(segments.map(\.end) == [3, 4, 10])
    let tags = VideoSegmenter.videoTags(from: segments)
    #expect(tags.map(\.label) == ["cake", "beach", "boat"])
    #expect(abs(tags[0].confidence - 0.6) < 0.001)
}

@Test func faceTracksFollowOverlapAndKeepBestSightings() {
    typealias Tracks = VideoFaceTracks<Int>
    func sighting(_ x: CGFloat, time: Double, score: Float) -> Tracks.Sighting {
        .init(rect: CGRect(x: x, y: 0.2, width: 0.2, height: 0.2), time: time, score: score, face: Int(score))
    }
    var tracks = Tracks()
    tracks.add([
        sighting(0.1, time: 0, score: 1), sighting(0.6, time: 0, score: 9),
        sighting(0.12, time: 1, score: 5),
        sighting(0.14, time: 2, score: 2), sighting(0.62, time: 2, score: 8),
        sighting(0.16, time: 3, score: 3),
    ])
    tracks.add([sighting(0.16, time: 9, score: 4)])

    #expect(tracks.tracks.count == 3)
    #expect(tracks.tracks[0].best.map(\.face) == [5, 3, 2])
    #expect(tracks.tracks[1].best.map(\.face) == [9, 8])
}

@Test func storedVideoIsFoundAtItsBestSegment() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try LibraryDatabase.open(at: root)
    let rootID = try db.ensureRoot(pathHint: root.path)
    let scan = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered([
        DiscoveredFile(relPath: "clip.mov", dirPath: "", fileName: "clip.mov", ext: "mov", kind: .video, fileSize: 1, mtime: Date()),
    ], rootID: rootID, scanGen: scan)
    let id = try #require(db.timelineStubs().first?.id)

    let segments = [
        VideoSegment(start: 0, end: 4, vector: unit(0), tags: [TagScore(label: "beach", confidence: 0.9)], text: nil),
        VideoSegment(start: 4, end: 9, vector: unit(1.5), tags: [], text: "happy birthday"),
    ]
    try db.storeVideo(assetID: id, segments: segments, faces: nil, mlVersion: currentMLVersion)

    let engine = try SearchEngine(db: db, store: ModelStore(directory: root))
    let hits = try await engine.search(vector: unit(1.5))
    #expect(hits.count == 1)
    #expect(hits.first?.time == 4)
    #expect(try db.ftsMatches(in: .tags, query: "beach") == [id])
    #expect(try db.ftsMatches(in: .ocr, query: "birthday") == [id])
    #expect(try db.countPendingVideos(segments: true, faces: false, mlVersion: currentMLVersion) == 0)
}
