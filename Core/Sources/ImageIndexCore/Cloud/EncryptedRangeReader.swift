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
    private var chunkReader: BlobChunkReader?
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

    /// The 36 byte header is fetched once to derive the file key.
    private func reader() async throws -> BlobChunkReader {
        if let chunkReader { return chunkReader }
        let header = try await fetch(0..<CloudCrypto.headerSize)
        let made = try BlobChunkReader(
            crypto: try client.crypto(), objectKey: objectKey,
            header: header.data, encryptedSize: header.totalSize
        )
        chunkReader = made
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
