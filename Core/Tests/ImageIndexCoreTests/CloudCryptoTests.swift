import Testing
import Foundation
import CryptoKit
@testable import ImageIndexCore

private struct Vectors: Decodable {
    struct KeyCheck: Decodable {
        let nonceHex: String
        let value: String
    }

    struct File: Decodable {
        let objectKey: String
        let saltHex: String
        let plaintextSize: Int
        let plaintextSha256: String
        let fileKeyHex: String
        let encryptedSize: Int
        let encryptedSha256: String
        let encryptedHex: String?
    }

    struct Pair: Decodable {
        let plain: String
        let encrypted: String
    }

    let masterKeyHex: String
    let recoveryKey: String
    let nameEncKeyHex: String
    let nameMacKeyHex: String
    let keyCheckKeyHex: String
    let keyCheck: KeyCheck
    let wrongMasterKeyHex: String
    let files: [File]
    let names: [Pair]
    let paths: [Pair]

    static func load() throws -> Vectors {
        let url = try #require(Bundle.module.url(forResource: "e2e-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }
}

private func hex(_ data: some DataProtocol) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

private func hex(_ key: SymmetricKey) -> String {
    key.withUnsafeBytes { hex(Data($0)) }
}

private func bytes(_ hex: String) -> Data {
    var data = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        data.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return data
}

func sha256(_ data: Data) -> String {
    hex(Data(SHA256.hash(data: data)))
}

func pattern(_ size: Int) -> Data {
    Data((0..<size).map { UInt8($0 % 251) })
}

func drain(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count > 0 else { break }
        data.append(buffer, count: count)
    }
    return data
}

func makeScratchDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "imageindex-crypto-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite struct CloudCryptoTests {
    @Test func matchesSharedVectors() async throws {
        let vectors = try Vectors.load()
        let crypto = CloudCrypto(masterKey: SymmetricKey(data: bytes(vectors.masterKeyHex)))

        #expect(hex(crypto.nameEncKey) == vectors.nameEncKeyHex)
        #expect(hex(crypto.nameMacKey) == vectors.nameMacKeyHex)
        #expect(hex(crypto.keyCheckKey) == vectors.keyCheckKeyHex)

        #expect(crypto.recoveryKey == vectors.recoveryKey)
        let parsed = try CloudCrypto.masterKey(fromRecoveryKey: vectors.recoveryKey.lowercased().replacingOccurrences(of: "-", with: " "))
        #expect(hex(parsed) == vectors.masterKeyHex)
        #expect(throws: CloudCryptoError.badRecoveryKey) {
            try CloudCrypto.masterKey(fromRecoveryKey: String(vectors.recoveryKey.dropLast()))
        }

        let nonce = try AES.GCM.Nonce(data: bytes(vectors.keyCheck.nonceHex))
        #expect(try crypto.makeKeyCheck(nonce: nonce) == vectors.keyCheck.value)
        #expect(crypto.verifies(vectors.keyCheck.value))
        #expect(crypto.verifies(try crypto.makeKeyCheck()))
        let wrong = CloudCrypto(masterKey: SymmetricKey(data: bytes(vectors.wrongMasterKeyHex)))
        #expect(!wrong.verifies(vectors.keyCheck.value))

        for name in vectors.names {
            #expect(try crypto.encryptName(name.plain) == name.encrypted)
            #expect(crypto.decryptName(name.encrypted) == name.plain)
        }
        for path in vectors.paths {
            #expect(try crypto.encryptPath(path.plain) == path.encrypted)
            #expect(crypto.decryptPath(path.encrypted) == path.plain)
        }
        #expect(crypto.decryptPath("Vacation 2024/IMG_0001.jpg") == "Vacation 2024/IMG_0001.jpg")
        let dotFolder = try crypto.encryptPath(".hidden/IMG_0001.jpg")
        #expect(!dotFolder.contains("hidden") && !dotFolder.contains("IMG"))
        #expect(try crypto.encryptPath(".imageindex") == ".imageindex")
        #expect(crypto.decryptPath(".hidden/IMG_0001.jpg") == ".hidden/IMG_0001.jpg")
        #expect(throws: CloudCryptoError.nameTooLong(String(repeating: "é", count: 82))) {
            try crypto.encryptName(String(repeating: "é", count: 82))
        }

        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for file in vectors.files {
            let salt = bytes(file.saltHex)
            let plain = pattern(file.plaintextSize)
            #expect(sha256(plain) == file.plaintextSha256)
            #expect(hex(crypto.fileKey(salt: salt, objectKey: file.objectKey)) == file.fileKeyHex)
            #expect(CloudCrypto.encryptedSize(plaintextSize: file.plaintextSize) == file.encryptedSize)

            let sealed = try crypto.encrypt(plain, objectKey: file.objectKey, salt: salt)
            #expect(sealed.count == file.encryptedSize)
            #expect(sha256(sealed) == file.encryptedSha256)
            if let encryptedHex = file.encryptedHex {
                #expect(hex(sealed) == encryptedHex)
            }
            #expect(try crypto.decrypt(sealed, objectKey: file.objectKey) == plain)

            let plainURL = dir.appending(path: "plain")
            try plain.write(to: plainURL)
            let body = SealedUploadBody(
                crypto: crypto, fileURL: plainURL, objectKey: file.objectKey,
                sealedSize: file.encryptedSize, salt: salt
            )
            let streamed = drain(body.makeStream())
            await body.finish()
            #expect(body.failure == nil)
            #expect(streamed == sealed)

            for partSize in [1000, CloudCrypto.chunkSize, CloudCrypto.sealedChunkSize + 7, 16 * CloudCrypto.chunkSize] {
                var joined = Data()
                for start in stride(from: 0, to: sealed.count, by: partSize) {
                    let part = start..<min(start + partSize, sealed.count)
                    joined += try crypto.sealedSlice(
                        part, ofFileAt: plainURL, plaintextSize: plain.count, objectKey: file.objectKey, salt: salt
                    )
                }
                #expect(joined == sealed, "part size \(partSize)")
                let middle = min(partSize, sealed.count / 2)..<min(2 * partSize, sealed.count)
                let resent = try crypto.sealedSlice(
                    middle, ofFileAt: plainURL, plaintextSize: plain.count, objectKey: file.objectKey, salt: salt
                )
                #expect(resent == sealed[middle])
            }

            var opener = BlobOpener(crypto: crypto, objectKey: file.objectKey)
            var opened = Data()
            for start in stride(from: 0, to: sealed.count, by: 7001) {
                opened += try opener.open(sealed[start..<min(start + 7001, sealed.count)])
            }
            opened += try opener.finish()
            #expect(sha256(opened) == file.plaintextSha256)

            let reader = try BlobChunkReader(
                crypto: crypto, objectKey: file.objectKey,
                header: sealed.prefix(CloudCrypto.headerSize), encryptedSize: sealed.count
            )
            #expect(reader.plaintextSize == file.plaintextSize)
            for index in 0..<CloudCrypto.chunkCount(plaintextSize: file.plaintextSize) {
                let location = CloudCrypto.chunkLocation(index, plaintextSize: file.plaintextSize)
                #expect(try reader.open(sealed[location.sealed], chunk: index) == plain[location.plain])
            }
        }
    }

    @Test func tamperedBlobsDoNotOpen() throws {
        let crypto = CloudCrypto(masterKey: CloudCrypto.newMasterKey())
        let objectKey = "44444444-4444-4444-8444-444444444444"
        let sealed = try crypto.encrypt(pattern(CloudCrypto.chunkSize + 1), objectKey: objectKey)

        var flipped = sealed
        flipped[100] ^= 1
        #expect(throws: CloudCryptoError.damaged) { try crypto.decrypt(flipped, objectKey: objectKey) }

        let lastChunkDropped = sealed.prefix(CloudCrypto.headerSize + CloudCrypto.sealedChunkSize)
        #expect(throws: CloudCryptoError.damaged) { try crypto.decrypt(lastChunkDropped, objectKey: objectKey) }
        #expect(throws: CloudCryptoError.damaged) { try crypto.decrypt(sealed.dropLast(), objectKey: objectKey) }

        #expect(throws: CloudCryptoError.damaged) { try crypto.decrypt(sealed, objectKey: "thumb/\(objectKey)") }

        var lastChunkFlipped = sealed
        lastChunkFlipped[lastChunkFlipped.count - 1] ^= 1
        var opener = BlobOpener(crypto: crypto, objectKey: objectKey)
        #expect(try opener.open(lastChunkFlipped).count == CloudCrypto.chunkSize)
        #expect(throws: CloudCryptoError.damaged) { try opener.finish() }

        let reader = try BlobChunkReader(
            crypto: crypto, objectKey: objectKey,
            header: sealed.prefix(CloudCrypto.headerSize), encryptedSize: sealed.count
        )
        let lastChunk = CloudCrypto.chunkLocation(1, plaintextSize: CloudCrypto.chunkSize + 1).sealed
        #expect(throws: CloudCryptoError.damaged) { try reader.open(lastChunkFlipped[lastChunk], chunk: 1) }
        #expect(throws: CloudCryptoError.damaged) { try reader.open(sealed[lastChunk], chunk: 0) }
    }

    @Test func byteRangesMapToChunks() {
        let chunk = CloudCrypto.chunkSize
        let sealedChunk = CloudCrypto.sealedChunkSize
        let size = 3 * chunk + 5

        #expect(CloudCrypto.chunks(covering: 0..<1, plaintextSize: size) == 0...0)
        #expect(CloudCrypto.chunks(covering: 10..<500, plaintextSize: size) == 0...0)
        #expect(CloudCrypto.chunks(covering: chunk - 1..<chunk + 1, plaintextSize: size) == 0...1)
        #expect(CloudCrypto.chunks(covering: 3 * chunk..<size, plaintextSize: size) == 3...3)
        #expect(CloudCrypto.chunks(covering: 0..<size, plaintextSize: size) == 0...3)

        let first = CloudCrypto.chunkLocation(0, plaintextSize: size)
        #expect(first.sealed == 36..<36 + sealedChunk && first.plain == 0..<chunk && !first.isLast)
        let second = CloudCrypto.chunkLocation(1, plaintextSize: size)
        #expect(second.sealed.lowerBound == 36 + sealedChunk && second.plain == chunk..<2 * chunk)
        let lastPartial = CloudCrypto.chunkLocation(3, plaintextSize: size)
        #expect(lastPartial.sealed == 36 + 3 * sealedChunk..<36 + 3 * sealedChunk + 5 + 16)
        #expect(lastPartial.plain == 3 * chunk..<size && lastPartial.isLast)
        #expect(lastPartial.sealed.upperBound == CloudCrypto.encryptedSize(plaintextSize: size))

        let exact = CloudCrypto.chunkLocation(1, plaintextSize: 2 * chunk)
        #expect(exact.isLast && exact.sealed.count == sealedChunk && exact.plain == chunk..<2 * chunk)
        #expect(!CloudCrypto.chunkLocation(0, plaintextSize: 2 * chunk).isLast)

        let single = CloudCrypto.chunkLocation(0, plaintextSize: 5)
        #expect(single.isLast && single.sealed == 36..<57 && single.plain == 0..<5)

        for plain in [0, 1, chunk - 1, chunk, chunk + 1, 3 * chunk, size] {
            #expect(CloudCrypto.plaintextSize(encryptedSize: CloudCrypto.encryptedSize(plaintextSize: plain)) == plain)
        }
        #expect(CloudCrypto.plaintextSize(encryptedSize: 36 + 15) == nil)
        #expect(CloudCrypto.plaintextSize(encryptedSize: 36 + sealedChunk + 3) == nil)
    }

    @Test func serverPathsCannotEscapeTheCache() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cacheRoot = dir.appending(path: "cache", directoryHint: .isDirectory)

        #expect(location(of: "2024/IMG_0001.jpg", inside: cacheRoot)?.path == cacheRoot.appending(path: "2024/IMG_0001.jpg").path)
        #expect(location(of: "../outside.jpg", inside: cacheRoot) == nil)
        #expect(location(of: "2024/../../outside.jpg", inside: cacheRoot) == nil)
        #expect(location(of: "..", inside: cacheRoot) == nil)
        #expect(location(of: "", inside: cacheRoot) == nil)

        let client = CloudClient(baseURL: URL(string: "http://127.0.0.1:9")!)
        let store = CloudLibraryStore(client: client, cacheRoot: cacheRoot)
        let manifest = SyncManifest(
            version: SyncManifest.currentVersion, libraryID: "../escaped", name: "Evil",
            rootHash: "", dirs: [:], indexDBHash: "", indexDBSizeBytes: 0, assetCount: 0, generatedAt: 0
        )
        await #expect(throws: CloudError.self) {
            try await store.materialize(RemoteLibrary(folderPath: ".imageindex/x", manifest: manifest))
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "escaped").path))

        let originals = RemoteOriginalSource(client: client, refs: ["1": RemoteObjectRef(id: 1, key: "k")])
        #expect(await originals.materialize(assetID: 1, relPath: "../../escaped.jpg", into: cacheRoot) == nil)
    }
}
