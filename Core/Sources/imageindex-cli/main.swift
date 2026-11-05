import Foundation
import ImageIndexCore

func usage() -> Never {
    print("""
    usage: imageindex-cli index <folder> [--sounds]  scan, read metadata, embed for search
           imageindex-cli search <folder> <query…>   semantic search ("blue sky yellow flowers")
           imageindex-cli stats <folder>             print index statistics
           imageindex-cli models                     download/verify the search models
    """)
    exit(64)
}

func openLibrary(_ path: String) throws -> (URL, LibraryDatabase) {
    let root = URL(filePath: path).standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        print("error: no such folder: \(root.path)")
        exit(66)
    }
    return (root, try LibraryDatabase.open(at: root))
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { usage() }

switch arguments[1] {
case "models":
    let store = try ModelStore()
    try await store.ensureModels { note in print(note) }
    print("models ready at \(store.directory.path)")

case "index":
    guard arguments.count >= 3 else { usage() }
    let (root, db) = try openLibrary(arguments[2])
    let rootID = try db.ensureRoot(pathHint: root.path)
    let indexer = Indexer(db: db, root: root, rootID: rootID)
    var options = IndexOptions()
    options.recognizesSounds = arguments.contains("--sounds")
    await indexer.setOptions(options)

    let store = try ModelStore()
    do {
        try await store.ensureModels { note in print(note) }
        await indexer.setEmbedder(try await store.loadImageEncoder())
    } catch {
        print("warning: search models unavailable (\(error.localizedDescription)) — indexing without embeddings")
    }

    let faceStore = FaceModelStore()
    if faceStore.isAvailable {
        await indexer.setFaceEncoder(try await faceStore.loadEncoder())
    }

    let started = Date()
    let progressTask = Task {
        for await p in await indexer.progressUpdates() {
            let line = "\(p.phase.rawValue)  files=\(p.discovered)  metadata=\(p.metaDone)/\(p.metaTotal)  embed=\(p.embedDone)/\(p.embedTotal)  video=\(p.videoDone)/\(p.videoTotal)"
            print("\r\(line)        ", terminator: "")
            fflush(stdout)
        }
    }
    try await indexer.run()
    progressTask.cancel()

    let elapsed = Date().timeIntervalSince(started)
    let c = try db.counts()
    print("\ndone in \(String(format: "%.1f", elapsed))s — photos=\(c.photos) videos=\(c.videos) metaDone=\(c.metaDone) metaFailed=\(c.metaFailed)")

case "search":
    guard arguments.count >= 4 else { usage() }
    let (_, db) = try openLibrary(arguments[2])
    let query = arguments[3...].joined(separator: " ")
    let store = try ModelStore()
    guard store.isDownloaded else {
        print("error: search models not downloaded — run `imageindex-cli models` first")
        exit(69)
    }
    let engine = SearchEngine(db: db, store: store)
    let started = Date()
    let response = try await engine.search(query, limit: 12)
    let elapsed = Int(Date().timeIntervalSince(started) * 1000)
    let indexed = try await engine.indexedCount()
    if let range = response.parsed.dayRange {
        print("parsed → freeText: \"\(response.parsed.freeText)\"  dates: \(range.start) … \(range.end)")
    }
    print("\"\(query)\" — \(response.hits.count) hits of \(indexed) embedded (\(elapsed) ms)")
    let stubs = try db.stubs(forIDs: response.hits.map(\.assetID))
    let stubsByID = Dictionary(uniqueKeysWithValues: stubs.map { ($0.id, $0) })
    for hit in response.hits {
        let path = stubsByID[hit.assetID]?.relPath ?? "asset #\(hit.assetID)"
        let time = hit.time.map { String(format: "  @%.1fs", $0) } ?? ""
        print(String(format: "  %.4f  %@%@", hit.score, path, time))
    }

case "stats":
    guard arguments.count == 3 else { usage() }
    let (_, db) = try openLibrary(arguments[2])
    let c = try db.counts()
    print("""
    total=\(c.total) photos=\(c.photos) videos=\(c.videos)
    metadata: pending=\(c.metaPending) done=\(c.metaDone) failed=\(c.metaFailed)
    missing=\(c.missing)
    """)

default:
    usage()
}
