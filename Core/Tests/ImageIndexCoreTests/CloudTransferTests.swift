import Testing
import Foundation
import CryptoKit
@testable import ImageIndexCore

/// The encrypted upload body, streaming download and range reader run
/// through URLSession against a local stand-in for the API and R2.
private final class FakeDrive: @unchecked Sendable {
    let objectKey = "55555555-5555-4555-8555-555555555555"
    private let lock = NSLock()
    private var blob = Data()
    private var urlGeneration = 1
    private var rejectUploads = false
    private var holdUploads = false
    private var parts: [Int: Data] = [:]
    private var multipartSize = 0
    private var partsToFailOnce: Set<Int> = []
    private(set) var server: TestHTTPServer!

    init() throws {
        server = try TestHTTPServer(answerEarly: { [unowned self] request in
            guard request.method == "PUT" else { return nil }
            return lock.withLock {
                if holdUploads { return .init(status: 0) }
                return rejectUploads ? .init(status: 403) : nil
            }
        }, handle: { [unowned self] request in
            lock.withLock { respond(to: request) }
        })
    }

    func serve(_ blob: Data) { lock.withLock { self.blob = blob } }
    func expireURLs() { lock.withLock { urlGeneration += 1 } }
    func rejectUploadsEarly() { lock.withLock { rejectUploads = true } }
    func holdUploadsForever() { lock.withLock { holdUploads = true } }
    func failFirstAttempt(ofPart number: Int) { lock.withLock { _ = partsToFailOnce.insert(number) } }

    func requests(_ path: String) -> [TestHTTPServer.Request] {
        server.requests.filter { $0.path == path }
    }

    private func respond(to request: TestHTTPServer.Request) -> TestHTTPServer.Response {
        let r2 = "http://127.0.0.1:\(server.port)/r2/object"
        switch (request.method, request.path) {
        case ("POST", "/api/files/upload-url"):
            return json(["url": r2, "key": objectKey])
        case ("PUT", "/r2/object"):
            blob = request.body
            return .init(status: 200)
        case ("POST", "/api/files/multipart"):
            let fields = try! JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            multipartSize = fields["size"] as! Int
            let partSize = max(16 * 1024 * 1024, (multipartSize + 9_999) / 10_000)
            return json(["key": objectKey, "partSize": partSize, "partCount": (multipartSize + partSize - 1) / partSize])
        case ("POST", "/api/files/multipart/\(objectKey)/part-urls"):
            let fields = try! JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            let numbers = fields["partNumbers"] as! [Int]
            return json(["urls": numbers.map { ["partNumber": $0, "url": "http://127.0.0.1:\(server.port)/r2/part?n=\($0)"] }])
        case ("PUT", "/r2/part"):
            let number = Int(request.target.split(separator: "=").last!)!
            if partsToFailOnce.remove(number) != nil {
                return .init(status: 500)
            }
            parts[number] = request.body
            return .init(status: 200, headers: ["ETag": "\"etag-\(number)\""])
        case ("POST", "/api/files/multipart/\(objectKey)/complete"):
            let fields = try! JSONSerialization.jsonObject(with: request.body) as! [String: Any]
            let numbers = (fields["parts"] as! [[String: Any]]).map { $0["partNumber"] as! Int }
            blob = numbers.reduce(into: Data()) { $0 += parts[$1]! }
            return blob.count == multipartSize ? json(["key": objectKey]) : .init(status: 400)
        case ("POST", "/api/files"):
            return json(["id": 9, "name": "x", "path": "x", "key": objectKey, "size": 1, "contentType": "application/octet-stream"])
        case ("GET", "/api/files/9"):
            return json(["url": "\(r2)?g=\(urlGeneration)", "key": objectKey, "enc": 1])
        case ("GET", "/r2/object"):
            guard request.target.hasSuffix("g=\(urlGeneration)") else { return .init(status: 403) }
            guard let range = request.headers["range"]?.dropFirst("bytes=".count).split(separator: "-"),
                  let first = Int(range[0]), let last = Int(range[1])
            else { return .init(status: 200, body: blob) }
            return .init(
                status: 206,
                headers: ["Content-Range": "bytes \(first)-\(last)/\(blob.count)"],
                body: blob[first...min(last, blob.count - 1)]
            )
        default:
            return .init(status: 404)
        }
    }

    private func json(_ object: [String: Any]) -> TestHTTPServer.Response {
        .init(status: 200, headers: ["Content-Type": "application/json"], body: try! JSONSerialization.data(withJSONObject: object))
    }
}

@Suite(.timeLimit(.minutes(1))) struct CloudTransferTests {
    private let crypto = CloudCrypto(masterKey: CloudCrypto.newMasterKey())

    private func client(for drive: FakeDrive) -> CloudClient {
        let client = CloudClient(baseURL: drive.server.url(""))
        client.unlock(with: crypto)
        return client
    }

    @Test func uploadStreamsAFixedLengthEncryptedBody() async throws {
        let drive = try FakeDrive()
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = pattern(2 * CloudCrypto.chunkSize + 123)
        let file = dir.appending(path: "IMG_0001.mov")
        try plain.write(to: file)

        let uploaded = try await client(for: drive).upload(fileAt: file, name: "IMG_0001.mov", parentPath: "Trip", thumbnail: nil)

        #expect(uploaded.name == "IMG_0001.mov")
        let put = try #require(drive.requests("/r2/object").first)
        #expect(put.headers["content-length"] == "\(CloudCrypto.encryptedSize(plaintextSize: plain.count))")
        #expect(put.headers["transfer-encoding"] == nil)
        #expect(put.body.count == CloudCrypto.encryptedSize(plaintextSize: plain.count))
        #expect(try crypto.decrypt(put.body, objectKey: drive.objectKey) == plain)

        let commit = try #require(drive.requests("/api/files").first)
        let fields = try #require(try JSONSerialization.jsonObject(with: commit.body) as? [String: Any])
        #expect(fields["enc"] as? Int == 1)
        #expect(fields["name"] as? String != "IMG_0001.mov")
        #expect(fields["contentType"] as? String == "application/octet-stream")
    }

    @Test func uploadStopsCleanlyWhenStorageRejectsOrTheTaskIsCancelled() async throws {
        let drive = try FakeDrive()
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "big.mov")
        try pattern(8 * CloudCrypto.chunkSize).write(to: file)

        drive.rejectUploadsEarly()
        await #expect(throws: (any Error).self) {
            try await client(for: drive).upload(fileAt: file, name: "big.mov", parentPath: "", thumbnail: nil)
        }
        #expect(drive.requests("/api/files").isEmpty)

        let held = try FakeDrive()
        held.holdUploadsForever()
        let upload = Task { [client = client(for: held)] in
            try await client.upload(fileAt: file, name: "big.mov", parentPath: "", thumbnail: nil)
        }
        try await Task.sleep(for: .milliseconds(300))
        upload.cancel()
        await #expect(throws: (any Error).self) { try await upload.value }
    }

    @Test func largeFilesGoUpAsEncryptedPartsThatRetryWithTheSameBytes() async throws {
        let drive = try FakeDrive()
        drive.failFirstAttempt(ofPart: 3)
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "long.mov")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let writer = try FileHandle(forWritingTo: file)
        let block = pattern(CloudCrypto.chunkSize - 1)
        for _ in 0..<102 { try writer.write(contentsOf: block) }
        try writer.close()

        _ = try await client(for: drive).upload(fileAt: file, name: "long.mov", parentPath: "", thumbnail: nil)

        let start = try #require(drive.requests("/api/files/multipart").first)
        let fields = try #require(try JSONSerialization.jsonObject(with: start.body) as? [String: Any])
        #expect(fields["size"] as? Int == CloudCrypto.encryptedSize(plaintextSize: 102 * block.count))
        #expect(fields["contentType"] as? String == "application/octet-stream")
        #expect(fields["name"] as? String != "long.mov")
        #expect(drive.requests("/r2/part").count == 8)
        #expect(drive.requests("/r2/object").isEmpty)

        let commit = try #require(drive.requests("/api/files").first)
        let committed = try #require(try JSONSerialization.jsonObject(with: commit.body) as? [String: Any])
        #expect(committed["enc"] as? Int == 1)
        let destination = dir.appending(path: "back.mov")
        try await client(for: drive).download(id: 9, expectedKey: drive.objectKey, to: destination)
        #expect(sha256(try Data(contentsOf: destination)) == sha256(try Data(contentsOf: file)))
    }

    @Test func downloadDecryptsAsItArrivesAndLeavesNothingOnFailure() async throws {
        let drive = try FakeDrive()
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let plain = pattern(2 * CloudCrypto.chunkSize + 7)
        let sealed = try crypto.encrypt(plain, objectKey: drive.objectKey)
        let destination = dir.appending(path: "2024/IMG_0001.mov")

        drive.serve(sealed)
        try await client(for: drive).download(id: 9, expectedKey: drive.objectKey, to: destination)
        #expect(try Data(contentsOf: destination) == plain)
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path) == ["IMG_0001.mov"])

        try FileManager.default.removeItem(at: destination)
        var tampered = sealed
        tampered[tampered.count - 1] ^= 1
        drive.serve(tampered)
        await #expect(throws: CloudCryptoError.damaged) {
            try await client(for: drive).download(id: 9, expectedKey: drive.objectKey, to: destination)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.deletingLastPathComponent().path).isEmpty)

        await #expect(throws: CloudError.self) {
            try await client(for: drive).download(id: 9, expectedKey: "someone-elses-key", to: destination)
        }
    }

    @Test func rangeReaderFetchesOnlyTheChunksItNeeds() async throws {
        let drive = try FakeDrive()
        let plain = pattern(3 * CloudCrypto.chunkSize + 5)
        drive.serve(try crypto.encrypt(plain, objectKey: drive.objectKey))
        let reader = EncryptedRangeReader(client: client(for: drive), id: 9, expectedKey: drive.objectKey)
        let chunk = CloudCrypto.chunkSize

        #expect(try await reader.plaintextSize() == plain.count)
        #expect(try await reader.read(0..<2) == plain[0..<2])
        #expect(try await reader.read(100..<200) == plain[100..<200])
        #expect(drive.requests("/r2/object").count == 2)

        #expect(try await reader.read(chunk - 3..<chunk + 3) == plain[chunk - 3..<chunk + 3])
        #expect(try await reader.read(3 * chunk..<plain.count) == plain[3 * chunk..<plain.count])
        #expect(try await reader.read(3 * chunk + 1..<plain.count + 50) == plain[3 * chunk + 1..<plain.count])
        #expect(drive.requests("/r2/object").count == 4)

        drive.expireURLs()
        #expect(try await reader.read(2 * chunk..<2 * chunk + 10) == plain[2 * chunk..<2 * chunk + 10])
        #expect(drive.requests("/api/files/9").count == 2)
        #expect(try await reader.read(0..<plain.count) == plain)
    }
}
