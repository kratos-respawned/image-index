import Foundation

/// Typed client for r2-drive-backend. Auth is better-auth's cookie session
/// (`better-auth.session_token`): the URLSession cookie jar captures it at
/// sign-in and replays it on every later call — it also persists across app
/// launches in the sandbox container, so there is no token handling here.
///
/// File bytes never flow through the API server: uploads PUT directly to a
/// presigned R2 URL (exact Content-Type and Content-Length are part of the
/// signature), downloads GET from one.
public final class CloudClient: Sendable {
    public let baseURL: URL
    private let session: URLSession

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

    // MARK: Files (/api/files)

    public func list(path: String) async throws -> FileListing {
        let query = path.isEmpty ? [:] : ["path": path]
        let data = try await send("GET", "api/files", query: query)
        return try decode(FileListing.self, from: data)
    }

    /// `thumbnail` reserves a companion presigned PUT at `thumb/<key>` —
    /// the slot the web UI's grid previews are served from.
    public func requestUpload(
        name: String, contentType: String, sizeBytes: Int, parentPath: String,
        thumbnail: (sizeBytes: Int, contentType: String)? = nil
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
                name: name, contentType: contentType, size: sizeBytes, parentPath: parentPath,
                thumbnail: thumbnail.map { ThumbSpec(size: $0.sizeBytes, contentType: $0.contentType) }
            )
        )
        return try decode(UploadTicket.self, from: data)
    }

    public func startMultipart(
        name: String, contentType: String, sizeBytes: Int, parentPath: String,
        thumbnail: (sizeBytes: Int, contentType: String)? = nil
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
                name: name, contentType: contentType, size: sizeBytes, parentPath: parentPath,
                thumbnail: thumbnail.map { ThumbSpec(size: $0.sizeBytes, contentType: $0.contentType) }
            )
        )
        return try decode(MultipartTicket.self, from: data)
    }

    /// Asking for URLs also tells the server the upload is still alive, so
    /// fetch them just before sending rather than all up front.
    public func partURLs(key: String, partNumbers: [Int]) async throws -> [Int: String] {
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
        return Dictionary(uniqueKeysWithValues: reply.urls.map { ($0.partNumber, $0.url) })
    }

    /// Joins the parts in R2. The file still needs `commitFile` to appear.
    public func completeMultipart(key: String, parts: [UploadedPart]) async throws {
        struct Body: Encodable { let parts: [UploadedPart] }
        _ = try await send("POST", "api/files/multipart/\(key)/complete", body: Body(parts: parts))
    }

    /// Frees the quota and any parts already sent for an unfinished upload.
    public func cancelUpload(key: String) async throws {
        _ = try await send("DELETE", "api/files/upload-url/\(key)")
    }

    /// Step 3 of an upload: make the object visible after the presigned PUT.
    public func commitFile(
        key: String, name: String, contentType: String, sizeBytes: Int, parentPath: String
    ) async throws -> RemoteFile {
        struct Body: Encodable {
            let key, name, contentType: String
            let size: Int
            let parentPath: String
        }
        let data = try await send(
            "POST", "api/files",
            body: Body(key: key, name: name, contentType: contentType, size: sizeBytes, parentPath: parentPath)
        )
        return try decode(RemoteFile.self, from: data)
    }

    /// Idempotent: an existing folder at the same path counts as success
    /// (returns nil). On creation, returns the server's actual `path` for
    /// the folder when the response carries the created row — the backend
    /// may normalize folder names (lowercase, spaces/hyphens → `_`), so the
    /// requested name and the stored path can differ.
    @discardableResult
    public func createFolder(name: String, parentPath: String) async throws -> String? {
        struct Body: Encodable { let name, parentPath: String }
        struct Created: Decodable { let path: String? }
        do {
            let data = try await send("POST", "api/files/folder", body: Body(name: name, parentPath: parentPath))
            return (try? JSONDecoder().decode(Created.self, from: data))?.path
        } catch let error as CloudError where error.isAlreadyExists {
            return nil
        }
    }

    /// Deletes a file, or a folder with everything below it.
    public func deleteObject(id: Int64) async throws {
        _ = try await send("DELETE", "api/files/\(id)")
    }

    /// Short-lived (1 h) presigned GET for the object's bytes.
    public func downloadURL(forID id: Int64) async throws -> URL {
        struct Reply: Decodable { let url: String }
        let data = try await send("GET", "api/files/\(id)")
        let reply = try decode(Reply.self, from: data)
        guard let url = URL(string: reply.url) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        return url
    }

    // MARK: Direct R2 transfer (presigned, no cookies involved)

    public func putPresigned(_ urlString: String, data: Data, contentType: String) async throws {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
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

    /// Streaming PUT from disk — originals can be gigabytes; never buffer
    /// them in memory.
    public func putPresignedFile(_ urlString: String, fileURL: URL, contentType: String) async throws {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (body, response) = try await session.upload(for: request, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw CloudError.http(
                status: status,
                message: "storage upload failed: \(String(data: body.prefix(300), encoding: .utf8) ?? "")"
            )
        }
    }

    /// Sends one slice of a file and returns the ETag R2 gave it. Only one
    /// part is held in memory, never the whole file.
    public func putPresignedPart(
        _ urlString: String, fileURL: URL, offset: UInt64, length: Int
    ) async throws -> String {
        guard let url = URL(string: urlString) else {
            throw CloudError.invalidResponse("bad presigned URL")
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        guard let part = try handle.read(upToCount: length), part.count == length else {
            throw CloudError.invalidResponse("file changed while uploading")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        let (body, response) = try await session.upload(for: request, from: part)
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

    /// Streaming download to disk (originals); moves into place atomically.
    public func download(_ url: URL, to destination: URL) async throws {
        let (temp, response) = try await session.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: temp)
            throw CloudError.http(status: (response as? HTTPURLResponse)?.statusCode ?? -1, message: "download failed")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: temp, to: destination)
    }

    public func fetch(_ url: URL) async throws -> Data {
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
