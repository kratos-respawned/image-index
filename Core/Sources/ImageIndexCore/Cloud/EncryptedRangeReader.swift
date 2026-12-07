import Foundation

/// Plaintext byte ranges of one encrypted cloud file, for video playback:
/// only the chunks a range touches are fetched (HTTP Range), each is
/// verified before use, and the last few stay cached so sequential playback
/// and short seeks don't fetch again.
public actor EncryptedRangeReader {
    private static let cachedChunkCount = 4

    private let client: CloudClient
    private let id: Int64
    private var expectedKey: String?
    private var url: URL?
    private var objectKey = ""
    private var setup: Task<BlobChunkReader, any Error>?
    private var recentChunks: [(index: Int, plain: Data)] = []

    public init(client: CloudClient, id: Int64, expectedKey: String?) {
        self.client = client
        self.id = id
        self.expectedKey = expectedKey
    }

    public func plaintextSize() async throws -> Int {
        try await reader().plaintextSize
    }

    public func read(_ range: Range<Int>) async throws -> Data {
        let reader = try await reader()
        let range = range.clamped(to: 0..<reader.plaintextSize)
        guard !range.isEmpty else { return Data() }
        var result = Data()
        for index in CloudCrypto.chunks(covering: range, plaintextSize: reader.plaintextSize) {
            let chunkPlain = CloudCrypto.chunkLocation(index, plaintextSize: reader.plaintextSize).plain
            let plain = try await chunk(index, reader: reader)
            let wanted = range.clamped(to: chunkPlain)
            let start = plain.startIndex + wanted.lowerBound - chunkPlain.lowerBound
            result += plain[start..<start + wanted.count]
        }
        return result
    }

    private func chunk(_ index: Int, reader: BlobChunkReader) async throws -> Data {
        if let cached = recentChunks.first(where: { $0.index == index }) {
            return cached.plain
        }
        let sealed = try await fetch(CloudCrypto.chunkLocation(index, plaintextSize: reader.plaintextSize).sealed)
        let plain = try reader.open(sealed.data, chunk: index)
        recentChunks.append((index, plain))
        if recentChunks.count > Self.cachedChunkCount {
            recentChunks.removeFirst()
        }
        return plain
    }

    /// Runs once even when reads arrive together, and again only after a failure.
    private func reader() async throws -> BlobChunkReader {
        let pending = setup ?? Task { try await makeReader() }
        setup = pending
        do {
            return try await pending.value
        } catch {
            setup = nil
            throw error
        }
    }

    /// The 36 byte header gives the file key. The size comes from the
    /// server's Content-Range, so the last chunk is opened straight away:
    /// only the real last chunk carries the final flag, which proves the size.
    private func makeReader() async throws -> BlobChunkReader {
        let header = try await fetch(0..<CloudCrypto.headerSize)
        let made = try BlobChunkReader(
            crypto: try client.crypto(), objectKey: objectKey,
            header: header.data, encryptedSize: header.totalSize
        )
        let last = CloudCrypto.chunkCount(plaintextSize: made.plaintextSize) - 1
        _ = try await chunk(last, reader: made)
        return made
    }

    /// A presigned URL lasts an hour; on 403 a fresh one is asked for once.
    private func fetch(_ range: Range<Int>) async throws -> (data: Data, totalSize: Int) {
        if url == nil {
            try await refreshURL()
        }
        do {
            return try await client.fetch(url!, range: range)
        } catch CloudError.http(let status, _) where status == 403 {
            try await refreshURL()
            return try await client.fetch(url!, range: range)
        }
    }

    private func refreshURL() async throws {
        let object = try await client.downloadURL(forID: id, expectedKey: expectedKey)
        url = object.url
        objectKey = object.key
        expectedKey = object.key
    }
}
