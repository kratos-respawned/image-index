import Foundation
import ImageIndexCore

func usage() -> Never {
    print("""
    usage: imageindex-cli index <folder> [--sounds]  scan, read metadata, embed for search
           imageindex-cli search <folder> <query…>   semantic search ("blue sky yellow flowers")
           imageindex-cli stats <folder>             print index statistics
           imageindex-cli models                     download/verify the search models

           cloud commands (server via IMAGEINDEX_SERVER, default http://localhost:8787;
           session cookie is kept by the URL session across invocations of the same process only,
           so login is combined with the action; sync, libs and pull also need the account's
           recovery key in IMAGEINDEX_RECOVERY_KEY):
           imageindex-cli cloud signup <name> <email> <password>
           imageindex-cli cloud sync <folder> <email> <password> [--replace-unencrypted]
                                                                     push index+thumbs to the drive;
                                                                     --replace-unencrypted agrees to delete the files
                                                                     this Mac uploaded before encryption and upload
                                                                     them again
           imageindex-cli cloud libs <email> <password>              list remote libraries
           imageindex-cli cloud pull <libraryID> <dest> <email> <password>  materialize into <dest>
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

case "cloud":
    guard arguments.count >= 3 else { usage() }
    let server = ProcessInfo.processInfo.environment["IMAGEINDEX_SERVER"] ?? "http://localhost:8787"
    guard let baseURL = URL(string: server) else {
        print("error: bad IMAGEINDEX_SERVER url: \(server)")
        exit(64)
    }
    let client = CloudClient(baseURL: baseURL)

    func signIn(_ email: String, _ password: String) async throws {
        let user = try await client.signIn(email: email, password: password)
        print("signed in as \(user.email)")
        guard let text = ProcessInfo.processInfo.environment["IMAGEINDEX_RECOVERY_KEY"] else {
            print("error: set IMAGEINDEX_RECOVERY_KEY to this account's recovery key")
            exit(64)
        }
        let crypto = CloudCrypto(masterKey: try CloudCrypto.masterKey(fromRecoveryKey: text))
        guard let check = try await client.keyCheck(), crypto.verifies(check) else {
            print("error: that recovery key does not match this account")
            exit(65)
        }
        client.unlock(with: crypto)
    }

    switch arguments[2] {
    case "signup":
        guard arguments.count == 6 else { usage() }
        try await client.signUp(name: arguments[3], email: arguments[4], password: arguments[5])
        print("account created — verify the email sent to \(arguments[4]), then sign in")

    case "sync":
        let replacingUnencryptedCopy = arguments.last == "--replace-unencrypted"
        guard arguments.count == (replacingUnencryptedCopy ? 7 : 6) else { usage() }
        let (root, db) = try openLibrary(arguments[3])
        if CloudSyncState.hasUnencryptedCopy(indexDirectory: db.indexDirectory), !replacingUnencryptedCopy {
            print("""
            error: this library was uploaded without encryption. Rerun with --replace-unencrypted to delete
            the unencrypted files this Mac uploaded, and folders that leaves empty, then upload the library
            again encrypted. Other files in those cloud folders are kept, and the originals stay here.
            """)
            exit(65)
        }
        try await signIn(arguments[4], arguments[5])
        let rootID = try db.ensureRoot(pathHint: root.path)
        let engine = CloudSyncEngine(
            client: client, db: db, root: root, rootID: rootID,
            libraryName: root.lastPathComponent
        )
        let progressTask = Task {
            for await p in await engine.progressUpdates() {
                let line: String
                switch p.phase {
                case .thumbnails: line = "thumbnails \(p.thumbsUploaded)/\(p.thumbsTotal)"
                case .originals: line = "files \(p.originalsUploaded)/\(p.originalsTotal)"
                default: line = p.phase.rawValue
                }
                print("\r\(line)          ", terminator: "")
                fflush(stdout)
            }
        }
        try await engine.sync(replacingUnencryptedCopy: replacingUnencryptedCopy)
        progressTask.cancel()
        print("\nsynced")
        for name in await engine.progressUpdates().first(where: { _ in true })?.skippedNames ?? [] {
            print("skipped, name too long to encrypt: \(name)")
        }

    case "libs":
        guard arguments.count == 5 else { usage() }
        try await signIn(arguments[3], arguments[4])
        let store = CloudLibraryStore(client: client, cacheRoot: try CloudLibraryStore.defaultCacheRoot())
        let libraries = try await store.remoteLibraries()
        guard !libraries.isEmpty else {
            print("no cloud libraries")
            break
        }
        for library in libraries {
            let m = library.manifest
            print("\(m.libraryID)  \(m.name)  assets=\(m.assetCount)  dbHash=\(m.indexDBHash.prefix(12))…  root=\(m.rootHash.prefix(12))…")
        }

    case "pull":
        guard arguments.count == 7 else { usage() }
        try await signIn(arguments[5], arguments[6])
        let dest = URL(filePath: arguments[4]).standardizedFileURL
        let store = CloudLibraryStore(client: client, cacheRoot: dest)
        let libraries = try await store.remoteLibraries()
        guard let library = libraries.first(where: { $0.manifest.libraryID == arguments[3] }) else {
            print("error: no library \(arguments[3]) — try `cloud libs`")
            exit(66)
        }
        let dir = try await store.materialize(library) { print($0) }
        print("materialized at \(dir.path)")
        let db = try LibraryDatabase.open(at: dir)
        let c = try db.counts()
        print("index: total=\(c.total) photos=\(c.photos) videos=\(c.videos)")

    default:
        usage()
    }

default:
    usage()
}
