import Testing
import Foundation
import GRDB
@testable import ImageIndexCore

// MARK: - Tokenizer

@Test func tokenizerMatchesReferenceVector() throws {
    let tokenizer = try CLIPTokenizer()
    // Canonical CLIP reference: "a photo of a cat"
    let tokens = tokenizer.encode("a photo of a cat")
    #expect(tokens.count == CLIPTokenizer.contextLength)
    #expect(Array(tokens.prefix(7)) == [49406, 320, 1125, 539, 320, 2368, 49407])
    #expect(tokens[7...].allSatisfy { $0 == 0 })
}

@Test func tokenizerIsCaseAndWhitespaceInsensitive() throws {
    let tokenizer = try CLIPTokenizer()
    #expect(tokenizer.encode("A  Photo of a CAT ") == tokenizer.encode("a photo of a cat"))
}

@Test func tokenizerHandlesEmptyAndLongInput() throws {
    let tokenizer = try CLIPTokenizer()
    let empty = tokenizer.encode("")
    #expect(empty[0] == 49406 && empty[1] == 49407)

    let long = tokenizer.encode(Array(repeating: "flower", count: 200).joined(separator: " "))
    #expect(long.count == CLIPTokenizer.contextLength)
    #expect(long.last == 49407 || long[CLIPTokenizer.contextLength - 1] == 49407)
}

// MARK: - Embedding math

@Test func embeddingNormalizationAndFloat16RoundTrip() {
    let vector: [Float] = [3, 4, 0, 0]
    let normalized = EmbeddingMath.normalized(vector)
    #expect(abs(normalized[0] - 0.6) < 1e-5)
    #expect(abs(normalized[1] - 0.8) < 1e-5)

    let data = EmbeddingMath.float16Data(normalized)
    #expect(data.count == 8)
    let restored = EmbeddingMath.floatsFromFloat16Data(data)
    #expect(abs(restored[0] - 0.6) < 1e-3)
    #expect(abs(restored[1] - 0.8) < 1e-3)
}

// MARK: - Vector search over the database

@Test func searchEngineRanksByCosine() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iisearch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)

    // Three fake assets with hand-made embeddings along different axes.
    let files = (1...3).map { i in
        DiscoveredFile(relPath: "p\(i).jpg", dirPath: "", fileName: "p\(i).jpg", ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())
    }
    let gen = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered(files, rootID: rootID, scanGen: gen)
    try db.finishScan(rootID: rootID, scanGen: gen)
    let stubs = try db.timelineStubs()
    #expect(stubs.count == 3)

    func axis(_ index: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 512)
        v[index] = 1
        return v
    }
    let rows = zip(stubs, [axis(0), axis(1), axis(2)]).map { stub, vector in
        (assetID: stub.id, clip: EmbeddingMath.float16Data(vector))
    }
    try db.storeEmbeddings(rows, mlVersion: currentMLVersion)
    #expect(try db.countPendingML(mlVersion: currentMLVersion) == 0)

    let store = try ModelStore(directory: dir.appending(path: "models"))
    let engine = SearchEngine(db: db, store: store)

    // Query along axis 1 with a bit of axis-0 noise: stub[1] must win.
    var query = [Float](repeating: 0, count: 512)
    query[1] = 0.9
    query[0] = 0.1
    let hits = try await engine.search(vector: EmbeddingMath.normalized(query), limit: 5)
    #expect(hits.first?.assetID == stubs[1].id)
    #expect(hits.first!.score > 0.9)
}

// MARK: - FTS & hybrid ranking

@Test func ftsQuerySanitization() {
    #expect(LibraryDatabase.ftsQuery(from: "blue sky!") == "\"blue\" OR \"sky\"")
    #expect(LibraryDatabase.ftsQuery(from: "a I") == nil) // single chars dropped
    #expect(LibraryDatabase.ftsQuery(from: "NEAR(\"xy\")") == "\"near\" OR \"xy\"") // operators neutralized
}

@Test func imagesWithoutTextSkipOCRButOthersStayQueued() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iiocr-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered(
        ["beach.jpg", "invoice.jpg"].map {
            DiscoveredFile(relPath: $0, dirPath: "", fileName: $0, ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())
        },
        rootID: rootID, scanGen: gen
    )
    try db.finishScan(rootID: rootID, scanGen: gen)
    let stubs = try db.timelineStubs()
    let beach = try #require(stubs.first { $0.relPath == "beach.jpg" })
    let invoice = try #require(stubs.first { $0.relPath == "invoice.jpg" })

    var noText = MLResult(assetID: beach.id)
    noText.mayHaveText = false
    try db.applyMLResults([noText, MLResult(assetID: invoice.id)], mlVersion: currentMLVersion)

    #expect(try db.pendingOCRBatch(limit: 10).map(\.id) == [invoice.id])
}

@Test func tagsAndOCRBecomeSearchable() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iifts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered(
        [DiscoveredFile(relPath: "dog-park.jpg", dirPath: "", fileName: "dog-park.jpg", ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())],
        rootID: rootID, scanGen: gen
    )
    try db.finishScan(rootID: rootID, scanGen: gen)
    let assetID = try db.timelineStubs()[0].id

    var result = MLResult(assetID: assetID)
    result.tags = [TagScore(label: "dog", confidence: 0.9), TagScore(label: "grass", confidence: 0.5)]
    result.aesthetic = 0.4
    try db.applyMLResults([result], mlVersion: currentMLVersion)

    #expect(try db.ftsMatches(in: .tags, query: "dog") == [assetID])
    #expect(try db.ftsMatches(in: .tags, query: "park") == [assetID]) // filename words indexed too
    #expect(try db.ftsMatches(in: .tags, query: "cat").isEmpty)

    try db.storeOCR([(assetID: assetID, text: "Invoice #42 PagarBook")], failedIDs: [])
    #expect(try db.ftsMatches(in: .ocr, query: "pagarbook") == [assetID])
    #expect(try db.countPendingOCR() == 0)
}

@Test func rrfFusionPrefersMultiListAgreement() {
    let fused = SearchEngine.fuse(
        lists: [
            (ids: [1, 2, 3], weight: 1.0),
            (ids: [3, 4], weight: 0.5),
            (ids: [3], weight: 0.7),
        ],
        limit: 10
    )
    // 3 appears on all lists → must beat 1, which only tops one list.
    #expect(fused.first?.id == 3)
    #expect(Set(fused.map(\.id)) == Set([1, 2, 3, 4]))
}

// MARK: - Query parsing fallback

@Test func fallbackParseExtractsYearAndMonth() {
    let now = DayKey.date(from: "2026-06-12")!

    let yearOnly = QueryParser.fallbackParse("beach 2023", now: now)
    #expect(yearOnly.dayRange == DayRange(start: "2023-01-01", end: "2023-12-31"))
    #expect(yearOnly.freeText == "beach")

    let monthYear = QueryParser.fallbackParse("snow december 2024", now: now)
    #expect(monthYear.dayRange == DayRange(start: "2024-12-01", end: "2024-12-31"))
    #expect(monthYear.freeText == "snow")

    // Bare month later than the current one resolves to last year.
    let bareMonth = QueryParser.fallbackParse("flowers in november", now: now)
    #expect(bareMonth.dayRange == DayRange(start: "2025-11-01", end: "2025-11-30"))
    #expect(bareMonth.freeText == "flowers")
}

@Test func dayKeyValidationRejectsGarbage() {
    #expect(QueryParser.validDayKey("2024-12-01") == "2024-12-01")
    #expect(QueryParser.validDayKey("2024-13-01") == nil)
    #expect(QueryParser.validDayKey("not-a-date") == nil)
}

// MARK: - Places

@Test func offlineGeocoderFindsNearestCity() {
    let cities = """
    Panaji\t15.4989\t73.8278\tIN\t33
    Bengaluru\t12.9719\t77.5937\tIN\t19
    Margao\t15.2832\t73.9862\tIN\t33
    """
    let admin1 = "IN.33\tGoa\nIN.19\tKarnataka"
    let geocoder = OfflineGeocoder(citiesTSV: cities, admin1TSV: admin1)

    // A beach near Panaji resolves to Panaji, Goa — not Margao or Bengaluru.
    let place = geocoder.nearest(lat: 15.55, lon: 73.75)
    #expect(place?.city == "Panaji")
    #expect(place?.admin == "Goa")
    #expect(place?.country != nil)

    let blr = geocoder.nearest(lat: 12.90, lon: 77.60)
    #expect(blr?.city == "Bengaluru")
    #expect(blr?.admin == "Karnataka")
}

@Test func bundledGeocoderLoadsAndResolves() throws {
    let geocoder = try OfflineGeocoder()
    let goa = geocoder.nearest(lat: 15.4989, lon: 73.8278)
    #expect(goa?.city != nil)
    #expect(goa?.country != nil)
}

@Test func placeAssignmentMakesPlaceSearchable() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iigeo-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered(
        [DiscoveredFile(relPath: "beach.jpg", dirPath: "", fileName: "beach.jpg", ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())],
        rootID: rootID, scanGen: gen
    )
    try db.finishScan(rootID: rootID, scanGen: gen)
    let assetID = try db.timelineStubs()[0].id

    // Simulate the metadata pass having found GPS.
    var meta = MetadataUpdate(assetID: assetID)
    meta.lat = 15.4989
    meta.lon = 73.8278
    try db.applyMetadata([meta])
    #expect(try db.countPendingGeocode() == 1)

    let pending = try db.pendingGeocodeBatch(limit: 10)
    try db.assignPlaces(pending.map { ($0, PlaceName(city: "Panaji", admin: "Goa", country: "India")) })

    #expect(try db.countPendingGeocode() == 0)
    #expect(try db.ftsMatches(in: .tags, query: "goa") == [assetID])

    let summaries = try db.placeSummaries()
    #expect(summaries.count == 1)
    #expect(summaries[0].name == "Panaji")
    #expect(summaries[0].count == 1)
    #expect(try db.stubs(forPlaceID: summaries[0].id).count == 1)

    // Refinement rewrites names and keeps search labels consistent.
    try db.applyRefinedPlace(id: summaries[0].id, name: PlaceName(city: "Panjim", admin: "Goa", country: "India"))
    #expect(try db.ftsMatches(in: .tags, query: "panjim") == [assetID])
    #expect(try db.placesToRefine(limit: 5).isEmpty)

    let detail = try db.assetDetail(id: assetID)
    #expect(detail?.place == "Panjim, Goa, India")
}

// MARK: - Person-aware search

@Test func personNameExtractionIsWordBoundedAndComposable() {
    let people: [(id: Int64, name: String)] = [(1, "Gaurav"), (2, "Pallab"), (3, "Gaurav Bhandari")]

    let single = SearchEngine.extractPersons(from: "gaurav at the beach", people: people)
    #expect(single.ids == [1])
    #expect(single.remaining == "at the beach")

    let pair = SearchEngine.extractPersons(from: "Javed with Gaurav and Pallab", people: people)
    #expect(pair.ids == [1, 2])
    #expect(pair.remaining == "javed")

    // Longest name wins; no partial-word matches.
    let full = SearchEngine.extractPersons(from: "gaurav bhandari 's desk", people: people)
    #expect(full.ids == [3])
    let partial = SearchEngine.extractPersons(from: "gauravs desk", people: people)
    #expect(partial.ids.isEmpty)

    let untouched = SearchEngine.extractPersons(from: "black and white", people: people)
    #expect(untouched.ids.isEmpty)
    #expect(untouched.remaining == "black and white")
}

@Test func personFilterRequiresAllPeopleInPhoto() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iipeople-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    let files = ["g-alone.jpg", "p-alone.jpg", "both.jpg"].map {
        DiscoveredFile(relPath: $0, dirPath: "", fileName: $0, ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())
    }
    try db.upsertDiscovered(files, rootID: rootID, scanGen: gen)
    try db.finishScan(rootID: rootID, scanGen: gen)
    let stubs = try db.timelineStubs()
    let byName = Dictionary(uniqueKeysWithValues: stubs.map { ($0.relPath, $0.id) })

    func vector(_ axis: Int) -> Data {
        var v = [Float](repeating: 0, count: 512)
        v[axis] = 1
        return EmbeddingMath.float16Data(v)
    }
    let rect = CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.3)
    try db.storeFaces([
        (byName["g-alone.jpg"]!, rect, 0.9, vector(0)),
        (byName["both.jpg"]!, rect, 0.8, vector(0)),
        (byName["p-alone.jpg"]!, rect, 0.9, vector(1)),
        (byName["both.jpg"]!, rect, 0.7, vector(1)),
    ], doneAssetIDs: stubs.map(\.id), failedAssetIDs: [])

    // Cluster axis-0 faces together and axis-1 faces together.
    let gCluster = try db.createCluster(centroid: vector(0))
    let pCluster = try db.createCluster(centroid: vector(1))
    let faces = try db.unassignedFaces(limit: 10)
    var assignments: [(faceID: Int64, clusterID: Int64)] = []
    for face in faces {
        let v = EmbeddingMath.floatsFromFloat16Data(face.embedding)
        assignments.append((face.id, v[0] > 0.5 ? gCluster : pCluster))
    }
    try db.assignFaces(assignments, centroids: [
        (gCluster, vector(0), 2), (pCluster, vector(1), 2),
    ])
    try db.assignPersonName(clusterID: gCluster, name: "Gaurav")
    try db.assignPersonName(clusterID: pCluster, name: "Pallab")

    let people = try db.allPeople()
    let gauravID = people.first { $0.name == "Gaurav" }!.id
    let pallabID = people.first { $0.name == "Pallab" }!.id

    // "gaurav" → only photos with his face; pallab-alone excluded.
    let gauravAssets = try db.assetIDs(withAllPersons: [gauravID])
    #expect(gauravAssets == Set([byName["g-alone.jpg"]!, byName["both.jpg"]!]))

    // "gaurav with pallab" → only the photo containing BOTH faces.
    let bothAssets = try db.assetIDs(withAllPersons: [gauravID, pallabID])
    #expect(bothAssets == Set([byName["both.jpg"]!]))

    // Browse ordering helper returns only live candidates.
    let ordered = try db.newestFirst(ids: gauravAssets, limit: 10)
    #expect(Set(ordered) == gauravAssets)
}

@Test func mlPendingRespectsVersionAndFailure() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iiml-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    try db.upsertDiscovered(
        [DiscoveredFile(relPath: "a.jpg", dirPath: "", fileName: "a.jpg", ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())],
        rootID: rootID, scanGen: gen
    )
    try db.finishScan(rootID: rootID, scanGen: gen)

    #expect(try db.countPendingML(mlVersion: 1) == 1)
    let pending = try db.pendingMLBatch(limit: 10, mlVersion: 1)
    #expect(pending.count == 1)

    try db.markMLFailed(pending.map(\.id))
    #expect(try db.countPendingML(mlVersion: 1) == 0)
}

@Test func namesSurviveFaceModelChange() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "iinames-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let db = try LibraryDatabase.open(at: dir)
    let rootID = try db.ensureRoot(pathHint: dir.path)
    let gen = try db.beginScan(rootID: rootID)
    let files = ["one.jpg", "two.jpg", "later.jpg"].map {
        DiscoveredFile(relPath: $0, dirPath: "", fileName: $0, ext: "jpg", kind: .photo, fileSize: 1, mtime: Date())
    }
    try db.upsertDiscovered(files, rootID: rootID, scanGen: gen)
    try db.finishScan(rootID: rootID, scanGen: gen)
    let ids = Dictionary(uniqueKeysWithValues: try db.timelineStubs().map { ($0.relPath, $0.id) })

    let left = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
    let right = CGRect(x: 0.6, y: 0.1, width: 0.2, height: 0.2)
    let shiftedLeft = left.offsetBy(dx: 0.02, dy: 0.02)
    let embedding = EmbeddingMath.float16Data([Float](repeating: 0, count: 128))

    try db.storeFaces([
        (ids["one.jpg"]!, shiftedLeft, 0.9, embedding),
        (ids["one.jpg"]!, right, 0.5, embedding),
        (ids["two.jpg"]!, shiftedLeft, 0.9, embedding),
    ], doneAssetIDs: [ids["one.jpg"]!, ids["two.jpg"]!], failedAssetIDs: [])
    let faces = try db.unassignedFaces(limit: 10)
    let namedCluster = try db.createCluster(centroid: embedding)
    let strangerCluster = try db.createCluster(centroid: embedding)
    try db.assignFaces(faces.map { ($0.id, $0.quality < 0.7 ? strangerCluster : namedCluster) }, centroids: [
        (namedCluster, embedding, 2), (strangerCluster, embedding, 1),
    ])
    try db.refreshClusterCovers()

    try db.pool.write { sql in
        try sql.execute(literal: "INSERT INTO people (id, name) VALUES (7, 'Gaurav')")
        for name in ["one.jpg", "two.jpg", "later.jpg"] {
            try sql.execute(literal: """
                INSERT INTO named_faces (asset_id, x, y, w, h, person_id)
                VALUES (\(ids[name]!), \(left.minX), \(left.minY), \(left.width), \(left.height), 7)
                """)
        }
    }

    try db.restoreClusterNames()

    let summaries = try db.clusterSummaries(minFaces: 1)
    #expect(summaries.first { $0.id == namedCluster }?.personName == "Gaurav")
    #expect(summaries.first { $0.id == strangerCluster }?.personName == nil)
    #expect(Set(try db.ftsMatches(in: .tags, query: "gaurav")) == [ids["one.jpg"]!, ids["two.jpg"]!])
    let waiting = try db.pool.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM named_faces") }
    #expect(waiting == 1)
}
