import Foundation
import Synchronization

/// Typed client for r2-drive-backend. Auth is better-auth's cookie session
/// (`better-auth.session_token`): the URLSession cookie jar captures it at
/// sign-in and replays it on every later call — it also persists across app
/// launches in the sandbox container, so there is no token handling here.
///
/// File bytes never flow through the API server: uploads PUT directly to a
/// presigned R2 URL (exact Content-Type and Content-Length are part of the
/// signature), downloads GET from one.
///
/// Encryption happens here, so callers work with plaintext names, paths and
/// bytes: names and paths are encrypted per segment on the way out and
/// decrypted on the way in, and every uploaded blob is sealed with the
/// account key before it leaves the Mac.
public final class CloudClient: Sendable {
    public let baseURL: URL
    private let session: URLSession
    private let unlocked = Mutex<CloudCrypto?>(nil)

    public init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: config)
    }

    // MARK: Auth (better-auth endpoints under /api/auth)

    /// The backend requires email verification, so a fresh account can't
    /// sign in until the emailed link is clicked.
    public func signUp(name: String, email: String, password: String) async throws {
        struct Body: Encodable { let name, email, password: String }
        _ = try await send("POST", "api/auth/sign-up/email", body: Body(name: name, email: email, password: password))
    }

    public func signIn(email: String, password: String) async throws -> CloudUser {
        struct Body: Encodable {
            let email, password: String
            let rememberMe = true
        }
        struct Reply: Decodable { let user: CloudUser }
        let data = try await send("POST", "api/auth/sign-in/email", body: Body(email: email, password: password))
        return try decode(Reply.self, from: data).user
    }

    public func signOut() async {
        struct Empty: Encodable {}
        _ = try? await send("POST", "api/auth/sign-out", body: Empty())
    }

    /// nil when there is no live session (better-auth answers `null`).
    public func currentUser() async throws -> CloudUser? {
        struct Reply: Decodable { let user: CloudUser }
        let data = try await send("GET", "api/auth/get-session")
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, !text.isEmpty, text != "null" else { return nil }
        return try decode(Reply.self, from: data).user
    }

    // MARK: Encryption key

    /// Every file call needs the verified key; until then they throw `.locked`.
    public func unlock(with crypto: CloudCrypto) {
        unlocked.withLock { $0 = crypto }
    }

    public func lock() {
        unlocked.withLock { $0 = nil }
    }

    func crypto() throws -> CloudCrypto {
        guard let crypto = unlocked.withLock({ $0 }) else { throw CloudError.locked }
        return crypto
    }

    /// The account's opaque key check, nil until the first device sets it.
    public func keyCheck() async throws -> String? {
        struct Reply: Decodable { let check: String? }
        return try decode(Reply.self, from: try await send("GET", "api/keys/check")).check
    }

    /// Set-once: the server answers 409 when another device got there first.
    public func setKeyCheck(_ check: String) async throws {
        struct Body: Encodable { let check: String }
        _ = try await send("PUT", "api/keys/check", body: Body(check: check))
    }

    // MARK: Files (/api/files)

    /// Paths in the result are built here from `path` and each decrypted
    /// name, never taken from the server, so a reply can't move a later
    /// request into the plaintext `.imageindex` namespace.
    public func list(path: String) async throws -> FileListing {
        let crypto = try crypto()
        let remotePath = try crypto.encryptPath(path)
        let query = remotePath.isEmpty ? [:] : ["path": remotePath]
        var listing = try decode(FileListing.self, from: try await send("GET", "api/files", query: query))
        guard listing.currentPath == remotePath else {
            throw CloudError.invalidResponse("the server listed a different folder than asked")
        }
        listing.currentPath = path
        listing.parentPath = path.isEmpty ? nil : path.split(separator: "/").dropLast().joined(separator: "/")
        listing.items = try listing.items.map { item in
            var item = item
            let name = CloudCrypto.isSystemPath(path.isEmpty ? item.name : path) ? item.name : crypto.decryptName(item.name)
            guard !name.isEmpty, !name.contains("/"), item.path == Self.join(remotePath, item.name) else {
                throw CloudError.invalidResponse("the server listed an item outside the folder asked for")
            }
            item.name = name
            item.path = Self.join(path, name)
            item.parentPath = path
            return item
        }
        return listing
    }

    private static func join(_ parent: String, _ name: String) -> String {
        parent.isEmpty ? name : "\(parent)/\(name)"
    }

    /// Small payloads (thumbnails, manifest): encrypted in memory, then
    /// presign, PUT and commit.
    public func upload(_ data: Data, name: String, parentPath: String) async throws -> RemoteFile {
        let crypto = try crypto()
        let ticket = try await requestUpload(
            name: name, sizeBytes: CloudCrypto.encryptedSize(plaintextSize: data.count),
            parentPath: parentPath, thumbnailBytes: nil, crypto: crypto
        )
        let sealed = try crypto.encrypt(data, objectKey: ticket.key)
        try await putPresigned(ticket.url, data: sealed)
        return try await commitFile(key: ticket.key, name: name, sizeBytes: sealed.count, parentPath: parentPath, crypto: crypto)
    }

    /// Originals can be gigabytes, so they are encrypted 1 MiB at a time
    /// while the request body is sent: no temporary copy, constant memory.
    /// `thumbnail` fills the companion slot at `thumb/<key>` the web UI's
    /// grid previews are served from.
    public func upload(fileAt fileURL: URL, name: String, parentPath: String, thumbnail: Data?) async throws -> RemoteFile {
        let crypto = try crypto()
        let stamp = try FileStamp(of: fileURL)
        let sealedSize = CloudCrypto.encryptedSize(plaintextSize: stamp.size)
        if sealedSize > Self.multipartThreshold {
            return try await uploadInParts(
                fileAt: fileURL, stamp: stamp, sealedSize: sealedSize, name: name,
                parentPath: parentPath, thumbnail: thumbnail, crypto: crypto
            )
        }
        let ticket = try await requestUpload(
            name: name, sizeBytes: sealedSize, parentPath: parentPath,
            thumbnailBytes: thumbnail.map { CloudCrypto.encryptedSize(plaintextSize: $0.count) },
            crypto: crypto
        )
        return try await cancellingOnFailure(ticket.key) {
            if let thumbnail, let thumbURL = ticket.thumbnailUrl {
                try await putPresigned(thumbURL, data: crypto.encrypt(thumbnail, objectKey: "thumb/\(ticket.key)"))
            }
            let body = SealedUploadBody(
                crypto: crypto, fileURL: fileURL, objectKey: ticket.key, sealedSize: sealedSize
            )
            try await putSealed(ticket.url, body: body)
            try stamp.check(fileURL)
            return try await commitFile(key: ticket.key, name: name, sizeBytes: sealedSize, parentPath: parentPath, crypto: crypto)
        }
    }

    /// Size and modification time when an upload starts; a file that
    /// differs before the upload is committed fails it.
    private struct FileStamp: Equatable {
        let size: Int
        let modified: Date

        init(of url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            modified = attributes[.modificationDate] as? Date ?? .distantPast
        }

        func check(_ url: URL) throws {
            guard (try? FileStamp(of: url)) == self else { throw CloudError.fileChanged(url.lastPathComponent) }
        }
    }

    /// Frees the reserved quota and any bytes already sent when an upload
    /// fails; detached so a cancelled sync still does it.
    private func cancellingOnFailure(_ key: String, _ upload: () async throws -> RemoteFile) async throws -> RemoteFile {
        do {
            return try await upload()
        } catch {
            await Task.detached { [self] in try? await cancelUpload(key: key) }.value
            throw error
        }
    }

    private func requestUpload(
        name: String, sizeBytes: Int, parentPath: String, thumbnailBytes: Int?, crypto: CloudCrypto
    ) async throws -> UploadTicket {
        struct ThumbSpec: Encodable {
            let size: Int
            let contentType: String
        }
        struct Body: Encodable {
            let name, contentType: String
            let size: Int
            let parentPath: String
            let thumbnail: ThumbSpec?
        }
        let data = try await send(
            "POST", "api/files/upload-url",
            body: Body(
                name: try remoteName(name, in: parentPath, crypto: crypto),
                contentType: Self.sealedContentType, size: sizeBytes,
                parentPath: try crypto.encryptPath(parentPath),
                thumbnail: thumbnailBytes.map { ThumbSpec(size: $0, contentType: Self.sealedContentType) }
            )
        )
        return try decode(UploadTicket.self, from: data)
    }

    private static let multipartThreshold = 100 * 1024 * 1024
    private static let parallelParts = 4
    private static let partAttempts = 3

    /// Parts are byte slices of the encrypted blob, sealed from the file as
    /// each is sent. The salt is fixed for the upload so a retried part has
    /// the same bytes; nothing resumes across runs, a failed upload frees its parts.
    private func uploadInParts(
        fileAt fileURL: URL, stamp: FileStamp, sealedSize: Int, name: String, parentPath: String,
        thumbnail: Data?, crypto: CloudCrypto
    ) async throws -> RemoteFile {
        let ticket = try await startMultipart(
            name: name, sizeBytes: sealedSize, parentPath: parentPath,
            thumbnailBytes: thumbnail.map { CloudCrypto.encryptedSize(plaintextSize: $0.count) },
            crypto: crypto
        )
        return try await cancellingOnFailure(ticket.key) {
            if let thumbnail, let thumbURL = ticket.thumbnailUrl {
                try await putPresigned(thumbURL, data: crypto.encrypt(thumbnail, objectKey: "thumb/\(ticket.key)"))
            }
            let salt = CloudCrypto.randomSalt()
            let parts = try await sendParts(of: sealedSize, ticket: ticket) { range in
                try crypto.sealedSlice(range, ofFileAt: fileURL, plaintextSize: stamp.size, objectKey: ticket.key, salt: salt)
            }
            try stamp.check(fileURL)
            try await completeMultipart(key: ticket.key, parts: parts)
            return try await commitFile(key: ticket.key, name: name, sizeBytes: sealedSize, parentPath: parentPath, crypto: crypto)
        }
    }

    /// The backend's rule from `getPartLayout`, worked out here so a server
    /// can't ask for one part the size of the whole file.
    static func partLayout(size: Int) -> (partSize: Int, partCount: Int) {
        let partSize = max(16 * 1024 * 1024, (size + 9_999) / 10_000)
        return (partSize, (size + partSize - 1) / partSize)
    }

    private func sendParts(
        of sealedSize: Int, ticket: MultipartTicket, part: @escaping @Sendable (Range<Int>) throws -> Data
    ) async throws -> [UploadedPart] {
        guard Self.partLayout(size: sealedSize) == (ticket.partSize, ticket.partCount) else {
            throw CloudError.invalidResponse("part layout does not match the upload size")
        }
        var parts: [UploadedPart] = []
        for firstPart in stride(from: 1, through: ticket.partCount, by: Self.parallelParts) {
            let partNumbers = Array(firstPart...min(firstPart + Self.parallelParts - 1, ticket.partCount))
            let urls = try await partURLs(key: ticket.key, partNumbers: partNumbers)
            try await withThrowingTaskGroup(of: UploadedPart.self) { group in
                for partNumber in partNumbers {
                    guard let url = urls[partNumber] else {
                        throw CloudError.invalidResponse("no URL for part \(partNumber)")
                    }
                    let start = (partNumber - 1) * ticket.partSize
                    let range = start..<min(start + ticket.partSize, sealedSize)
                    group.addTask {
                        UploadedPart(partNumber: partNumber, etag: try await self.sendPart(url: url, bytes: part(range)))
                    }
                }
                for try await part in group { parts.append(part) }
            }
        }
        return parts.sorted { $0.partNumber < $1.partNumber }
    }

    private func sendPart(url: String, bytes: Data) async throws -> String {
        var attempt = 1
        while true {
            do {
                return try await putPart(url, data: bytes)
            } catch {
                if Task.isCancelled || attempt == Self.partAttempts { throw error }
                attempt += 1
            }
        }
    }

    private func startMultipart(
        name: String, sizeBytes: Int, parentPath: String, thumbnailBytes: Int?, crypto: CloudCrypto
    ) async throws -> MultipartTicket {
        struct ThumbSpec: Encodable {
            let size: Int
            let contentType: String
        }
        struct Body: Encodable {
            let name, contentType: String
            let size: Int
            let parentPath: String
            let thumbnail: ThumbSpec?
        }
        let data = try await send(
            "POST", "api/files/multipart",
            body: Body(
                name: try remoteName(name, in: parentPath, crypto: crypto),
                contentType: Self.sealedContentType, size: sizeBytes,
                parentPath: try crypto.encryptPath(parentPath),
                thumbnail: thumbnailBytes.map { ThumbSpec(size: $0, contentType: Self.sealedContentType) }
            )
        )
        return try decode(MultipartTicket.self, from: data)
    }

    /// Asking for URLs also tells the server the upload is still alive, so
    /// fetch them just before sending rather than all up front.
    private func partURLs(key: String, partNumbers: [Int]) async throws -> [Int: String] {
        struct Body: Encodable { let partNumbers: [Int] }
        struct PartURL: Decodable {
            let partNumber: Int
            let url: String
        }
        struct Reply: Decodable { let urls: [PartURL] }
        let data = try await send(
            "POST", "api/files/multipart/\(key)/part-urls", body: Body(partNumbers: partNumbers)
        )
        let reply = try decode(Reply.self, from: data)
        return Dictionary(reply.urls.map { ($0.partNumber, $0.url) }, uniquingKeysWith: { first, _ in first })
    }

    /// Joins the parts in R2. The file still needs `commitFile` to appear.
    private func completeMultipart(key: String, parts: [UploadedPart]) async throws {
        struct Body: Encodable { let parts: [UploadedPart] }
        _ = try await send("POST", "api/files/multipart/\(key)/complete", body: Body(parts: parts))
    }

    /// Frees the quota and any parts already sent for an unfinished upload.
    private func cancelUpload(key: String) async throws {
        _ = try await send("DELETE", "api/files/upload-url/\(key)")
    }

    /// Makes the object visible after the presigned PUT.
    private func commitFile(
        key: String, name: String, sizeBytes: Int, parentPath: String, crypto: CloudCrypto
    ) async throws -> RemoteFile {
        struct Body: Encodable {
            let key, name, contentType: String
            let size: Int
            let parentPath: String
            let enc = 1
        }
        let data = try await send(
            "POST", "api/files",
            body: Body(
                key: key, name: try remoteName(name, in: parentPath, crypto: crypto),
                contentType: Self.sealedContentType, size: sizeBytes,
                parentPath: try crypto.encryptPath(parentPath)
            )
        )
        var file = try decode(RemoteFile.self, from: data)
        file.name = name
        file.path = Self.join(parentPath, name)
        file.parentPath = parentPath
        return file
    }

    /// Idempotent: an existing folder at the same path counts as success.
    /// Returns the folder's path, built here from parent and name; the
    /// server's reply must name exactly that folder.
    @discardableResult
    public func createFolder(name: String, parentPath: String) async throws -> String {
        struct Body: Encodable { let name, parentPath: String }
        struct Created: Decodable { let path: String }
        guard !name.isEmpty, !name.contains("/") else {
            throw CloudError.invalidResponse("folder name “\(name)” is not a single path segment")
        }
        let crypto = try crypto()
        let path = Self.join(parentPath, name)
        let body = Body(name: try remoteName(name, in: parentPath, crypto: crypto), parentPath: try crypto.encryptPath(parentPath))
        do {
            let data = try await send("POST", "api/files/folder", body: body)
            guard try decode(Created.self, from: data).path == crypto.encryptPath(path) else {
                throw CloudError.invalidResponse("the server created a different folder than asked")
            }
        } catch let error as CloudError where error.isAlreadyExists {}
        return path
    }

    /// Deletes a file, or a folder with everything below it.
    public func deleteObject(id: Int64) async throws {
        _ = try await send("DELETE", "api/files/\(id)")
    }

    /// A folder from before encryption, listed by its stored plaintext path,
    /// which must not be encrypted on the way out. Only for removing an
    /// unencrypted copy the user agreed to replace. Items whose path is not
    /// exactly `path` plus their name are left out.
    public func unencryptedListing(path: String) async throws -> [RemoteFile] {
        let query = path.isEmpty ? [:] : ["path": path]
        let listing = try decode(FileListing.self, from: try await send("GET", "api/files", query: query))
        guard listing.currentPath == path else {
            throw CloudError.invalidResponse("the server listed a different folder than asked")
        }
        return listing.items.filter { !$0.name.contains("/") && $0.path == Self.join(path, $0.name) }
    }

    /// nil when the file no longer exists.
    public func isEncrypted(id: Int64) async throws -> Bool? {
        struct Reply: Decodable { let enc: Int? }
        do {
            return try decode(Reply.self, from: try await send("GET", "api/files/\(id)")).enc == 1
        } catch let error as CloudError where error.isNotFound {
            return nil
        }
    }

    /// Small objects (manifest, thumbnails), decrypted in memory.
    public func data(forID id: Int64) async throws -> Data {
        let crypto = try crypto()
        let object = try await downloadURL(forID: id, expectedKey: nil)
        return try crypto.decrypt(try await fetch(object.url), objectKey: object.key)
    }

    /// Decrypts as the bytes arrive into a partial file next to
    /// `destination`, which takes its place only once the last chunk
    /// verifies. `expectedKey` is the storage key the library recorded, so
    /// the server can't swap in another of this account's files.
    public func download(id: Int64, expectedKey: String?, to destination: URL) async throws {
        let crypto = try crypto()
        let object = try await downloadURL(forID: id, expectedKey: expectedKey)
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = destination.deletingLastPathComponent()
            .appending(path: ".\(destination.lastPathComponent).\(UUID().uuidString).partial")
        guard fm.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path])
        }
        defer { try? fm.removeItem(at: partial) }
        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }

        let receiver = SealedDownload(opener: BlobOpener(crypto: crypto, objectKey: object.key), output: output)
        try await receiver.run(session.dataTask(with: object.url))
        try output.close()
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: partial, to: destination)
    }

    /// One byte range of an object, and the object's total size from
    /// `Content-Range`. 403 means the presigned URL expired.
    func fetch(_ url: URL, range: Range<Int>) async throws -> (data: Data, totalSize: Int) {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse("not an HTTP response")
        }
        guard http.statusCode == 206 else {
            throw CloudError.http(status: http.statusCode, message: "range download failed")
        }
        guard let total = (http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last).flatMap({ Int($0) }),
              data.count == range.count
        else { throw CloudError.invalidResponse("storage did not return the requested byte range") }
        return (data, total)
    }

    /// Short-lived (1 h) presigned GET plus the storage key to decrypt it
    /// with. Unencrypted objects are refused: a hostile server could forge them.
    func downloadURL(forID id: Int64, expectedKey: String?) async throws -> (url: URL, key: String) {
        struct Reply: Decodable {
            let url: String
            let key: String?
            let enc: Int?
        }
        let reply = try decode(Reply.self, from: try await send("GET", "api/files/\(id)"))
        guard reply.enc == 1 else { throw CloudError.unencrypted }
        guard let key = reply.key, !key.isEmpty, expectedKey == nil || expectedKey == key else {
            throw CloudError.invalidResponse("the server returned a different file than the library expects")
        }
        guard let url = URL(string: reply.url) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        return (url, key)
    }

    /// Names inside the `.imageindex` system namespace stay in plaintext.
    private func remoteName(_ name: String, in parentPath: String, crypto: CloudCrypto) throws -> String {
        CloudCrypto.isSystemPath(parentPath.isEmpty ? name : parentPath) ? name : try crypto.encryptName(name)
    }

    // MARK: Direct R2 transfer (presigned, no cookies involved)

    private static let sealedContentType = "application/octet-stream"

    private func putPresigned(_ urlString: String, data: Data) async throws {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(Self.sealedContentType, forHTTPHeaderField: "Content-Type")
        let (body, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse("not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.http(
                status: http.statusCode,
                message: "storage upload failed: \(String(data: body.prefix(300), encoding: .utf8) ?? "")"
            )
        }
    }

    /// The presigned PUT signs the length, so it is set explicitly and the
    /// body goes out fixed-length, never chunked.
    private func putSealed(_ urlString: String, body: SealedUploadBody) async throws {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(Self.sealedContentType, forHTTPHeaderField: "Content-Type")
        request.setValue("\(body.sealedSize)", forHTTPHeaderField: "Content-Length")
        request.httpBodyStream = body.makeStream()
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request, delegate: body)
        } catch {
            await body.finish()
            throw body.failure ?? error
        }
        await body.finish()
        if let failure = body.failure { throw failure }
        guard let http = result.1 as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (result.1 as? HTTPURLResponse)?.statusCode ?? -1
            throw CloudError.http(
                status: status,
                message: "storage upload failed: \(String(data: result.0.prefix(300), encoding: .utf8) ?? "")"
            )
        }
    }

    /// Sends one part of an encrypted blob and returns the ETag R2 gave it.
    private func putPart(_ urlString: String, data: Data) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        let (body, response) = try await session.upload(for: request, from: data)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CloudError.http(
                status: status,
                message: "storage upload failed: \(String(data: body.prefix(300), encoding: .utf8) ?? "")"
            )
        }
        guard let etag = http.value(forHTTPHeaderField: "ETag") else {
            throw CloudError.invalidResponse("storage reply has no ETag")
        }
        return etag
    }

    private func fetch(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse("not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.http(status: http.statusCode, message: "download failed")
        }
        return data
    }

    // MARK: Transport

    private func send(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        body: (some Encodable)? = Optional<Int>.none
    ) async throws -> Data {
        guard var components = URLComponents(
            url: baseURL.appending(path: path), resolvingAgainstBaseURL: false
        ) else { throw CloudError.invalidResponse("bad request URL") }
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw CloudError.invalidResponse("bad request URL") }

        var request = URLRequest(url: url)
        request.httpMethod = method
        // better-auth's CSRF check rejects cookie-bearing requests with a
        // missing Origin; a server's own base URL is always trusted, so
        // native clients (which have no browser origin) present that.
        request.setValue(Self.originValue(of: baseURL), forHTTPHeaderField: "Origin")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudError.invalidResponse("not an HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw CloudError.notSignedIn }
            throw CloudError.http(status: http.statusCode, message: Self.errorMessage(in: data))
        }
        return data
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw CloudError.invalidResponse(String(describing: error))
        }
    }

    private static func originValue(of url: URL) -> String {
        var origin = "\(url.scheme ?? "https")://\(url.host ?? "")"
        if let port = url.port { origin += ":\(port)" }
        return origin
    }

    private static func errorMessage(in data: Data) -> String {
        struct Err: Decodable {
            let error: String?
            let message: String?
        }
        if let err = try? JSONDecoder().decode(Err.self, from: data),
           let message = err.error ?? err.message {
            return message
        }
        return String(data: data.prefix(200), encoding: .utf8) ?? "request failed"
    }
}
