import Testing
import Foundation
@testable import ImageIndexCore

private func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "imageindex-drop-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ bytes: Int, at url: URL) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data(repeating: 0xAB, count: bytes).write(to: url)
}

private func exists(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

@Test func dropImportCopiesFilesAndFoldersAndMerges() async throws {
    let src = try makeTempDir()
    let root = try makeTempDir()
    defer {
        try? FileManager.default.removeItem(at: src)
        try? FileManager.default.removeItem(at: root)
    }

    let photo = src.appending(path: "a.jpg")
    try write(100, at: photo)
    let folder = src.appending(path: "Trip")
    try write(50, at: folder.appending(path: "b.jpg"))
    try write(70, at: folder.appending(path: "Day 1/c.png"))
    try write(10, at: folder.appending(path: ".hidden"))

    let first = await LocalImportEngine().run(items: [photo, folder], into: root, move: false)
    #expect(first.phase == .done)
    #expect(first.filesDone == 3)
    #expect(first.bytesDone == 220)
    #expect(exists(root.appending(path: "a.jpg")))
    #expect(exists(root.appending(path: "Trip/b.jpg")))
    #expect(exists(root.appending(path: "Trip/Day 1/c.png")))
    #expect(!exists(root.appending(path: "Trip/.hidden")))

    // Re-dropping the same items is a merge: identical files are skipped.
    let second = await LocalImportEngine().run(items: [photo, folder], into: root, move: false)
    #expect(second.phase == .done)
    #expect(second.filesDone == 0)
    #expect(second.skipped == 3)

    // Same name, different size → Finder-style suffix, original untouched.
    try write(200, at: photo)
    let third = await LocalImportEngine().run(items: [photo], into: root, move: false)
    #expect(third.filesDone == 1)
    #expect(exists(root.appending(path: "a 2.jpg")))
}

@Test func dropImportMoveRemovesCleanSourcesOnly() async throws {
    let src = try makeTempDir()
    let root = try makeTempDir()
    defer {
        try? FileManager.default.removeItem(at: src)
        try? FileManager.default.removeItem(at: root)
    }

    let folder = src.appending(path: "Roll")
    try write(40, at: folder.appending(path: "x.jpg"))
    let moved = await LocalImportEngine().run(items: [folder], into: root, move: true)
    #expect(moved.phase == .done)
    #expect(exists(root.appending(path: "Roll/x.jpg")))
    #expect(!exists(folder))

    // Moving something already present keeps the source (skip ≠ verified
    // identical content), and says so.
    let dupe = src.appending(path: "Roll")
    try write(40, at: dupe.appending(path: "x.jpg"))
    let kept = await LocalImportEngine().run(items: [dupe], into: root, move: true)
    #expect(kept.skipped == 1)
    #expect(exists(dupe.appending(path: "x.jpg")))
    #expect(kept.note?.contains("originals kept") == true)
}

@Test func dropImportRefusesSourcesInsideOrAboveLibrary() async throws {
    let parent = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: parent) }
    let root = parent.appending(path: "Library")
    let inside = root.appending(path: "already.jpg")
    try write(30, at: inside)

    // A file already in the library, the root itself, and an ancestor of
    // the root are all refused; nothing is copied.
    let result = await LocalImportEngine().run(items: [inside, root, parent], into: root, move: false)
    #expect(result.phase == .done)
    #expect(result.filesDone == 0)
    #expect(result.skipped == 3)
}

@Test func dropPlanRelativePathsAndDirectories() throws {
    let src = try makeTempDir()
    defer { try? FileManager.default.removeItem(at: src) }
    let folder = src.appending(path: "Trip")
    try write(1, at: folder.appending(path: "Day 1/c.png"))

    let (items, refused) = DropImportPlan.make(items: [folder], excludingSubtreesOf: nil)
    #expect(refused == 0)
    #expect(items.count == 1)
    #expect(items.first?.files.map(\.relPath) == ["Trip/Day 1/c.png"])
    #expect(DropImportPlan.directory(of: "Trip/Day 1/c.png") == "Trip/Day 1")
    #expect(DropImportPlan.directory(of: "c.png") == "")
}
