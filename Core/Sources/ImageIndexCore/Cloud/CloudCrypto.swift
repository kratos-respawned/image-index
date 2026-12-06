import Foundation
import CryptoKit

/// Client-side encryption for everything that goes to the cloud drive, in
/// the shared R2E1 format (r2-drive-backend/docs/e2e-format.md): the server
/// only ever stores ciphertext, and the master key never leaves the device.
public struct CloudCrypto: Sendable {
    public static let chunkSize = 1_048_576
    static let headerSize = 36
    static let tagSize = 16
    static let sealedChunkSize = chunkSize + tagSize
    public static let maxNameBytes = 163
    private static let magic = Data("R2E1".utf8)
    private static let zeroSalt = Data(count: 32)
    private static let keyCheckText = Data("r2e1-key-check".utf8)
    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    public let masterKey: SymmetricKey
    let nameEncKey: SymmetricKey
    let nameMacKey: SymmetricKey
    let keyCheckKey: SymmetricKey

    public init(masterKey: SymmetricKey) {
        self.masterKey = masterKey
        nameEncKey = Self.derive(masterKey, salt: Self.zeroSalt, info: "r2e1/name/enc")
        nameMacKey = Self.derive(masterKey, salt: Self.zeroSalt, info: "r2e1/name/mac")
        keyCheckKey = Self.derive(masterKey, salt: Self.zeroSalt, info: "r2e1/check")
    }

    public static func newMasterKey() -> SymmetricKey {
        SymmetricKey(size: .bits256)
    }

    private static func derive(_ masterKey: SymmetricKey, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey, salt: salt, info: Data(info.utf8), outputByteCount: 32
        )
    }

    func fileKey(salt: Data, objectKey: String) -> SymmetricKey {
        Self.derive(masterKey, salt: salt, info: "r2e1/file/\(objectKey)")
    }

    // MARK: Recovery key

    public var recoveryKey: String {
        let bytes = masterKey.withUnsafeBytes { Array($0) }
        var text = ""
        var buffer = 0
        var bufferBits = 0
        for byte in bytes {
            buffer = ((buffer << 8) | Int(byte)) & 0xFFF
            bufferBits += 8
            while bufferBits >= 5 {
                bufferBits -= 5
                text.append(Self.base32Alphabet[(buffer >> bufferBits) & 31])
            }
        }
        if bufferBits > 0 {
            text.append(Self.base32Alphabet[(buffer << (5 - bufferBits)) & 31])
        }
        return stride(from: 0, to: text.count, by: 4)
            .map { String(text.dropFirst($0).prefix(4)) }
            .joined(separator: "-")
    }

    public static func masterKey(fromRecoveryKey text: String) throws -> SymmetricKey {
        let letters = text.uppercased().filter { base32Alphabet.contains($0) }
        guard letters.count == 52 else { throw CloudCryptoError.badRecoveryKey }
        var bytes: [UInt8] = []
        var buffer = 0
        var bufferBits = 0
        for letter in letters {
            buffer = ((buffer << 5) | base32Alphabet.firstIndex(of: letter)!) & 0xFFF
            bufferBits += 5
            if bufferBits >= 8 {
                bufferBits -= 8
                bytes.append(UInt8((buffer >> bufferBits) & 0xFF))
            }
        }
        return SymmetricKey(data: bytes.prefix(32))
    }

    // MARK: Key check

    public func makeKeyCheck() throws -> String {
        try makeKeyCheck(nonce: AES.GCM.Nonce())
    }

    func makeKeyCheck(nonce: AES.GCM.Nonce) throws -> String {
        let sealed = try AES.GCM.seal(Self.keyCheckText, using: keyCheckKey, nonce: nonce)
        return Self.base64URL(sealed.combined!)
    }

    public func verifies(_ keyCheck: String) -> Bool {
        guard let data = Self.data(base64URL: keyCheck),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: keyCheckKey)
        else { return false }
        return plain == Self.keyCheckText
    }

    // MARK: Names and paths

    public func encryptName(_ name: String) throws -> String {
        let plain = Data(name.utf8)
        guard plain.count <= Self.maxNameBytes else { throw CloudCryptoError.nameTooLong(name) }
        let mac = HMAC<SHA256>.authenticationCode(for: plain, using: nameMacKey)
        let nonce = try AES.GCM.Nonce(data: Data(mac).prefix(12))
        let sealed = try AES.GCM.seal(plain, using: nameEncKey, nonce: nonce)
        return Self.base64URL(sealed.combined!)
    }

    /// Anything that does not open as one of our names is a legacy
    /// plaintext name and comes back unchanged.
    public func decryptName(_ segment: String) -> String {
        guard let data = Self.data(base64URL: segment), data.count >= 28,
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: nameEncKey),
              let name = String(data: plain, encoding: .utf8)
        else { return segment }
        return name
    }

    public func encryptPath(_ path: String) throws -> String {
        guard !path.isEmpty, !Self.isSystemPath(path) else { return path }
        return try path.split(separator: "/", omittingEmptySubsequences: false)
            .map { try encryptName(String($0)) }
            .joined(separator: "/")
    }

    public func decryptPath(_ path: String) -> String {
        guard !path.isEmpty, !path.hasPrefix(".") else { return path }
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { decryptName(String($0)) }
            .joined(separator: "/")
    }

    /// Only the app's own `.imageindex` tree is sent in plaintext; the spec
    /// allows any dot path, but a dot-named user folder would leak every name in it.
    public static func isSystemPath(_ path: String) -> Bool {
        let root = SyncManifest.remoteRootFolder
        return path == root || path.hasPrefix(root + "/")
    }

    /// Whether every segment is short enough to be encrypted as a name.
    public static func namesFit(_ path: String) -> Bool {
        path.split(separator: "/").allSatisfy { $0.utf8.count <= maxNameBytes }
    }

    // MARK: Blobs

    public static func encryptedSize(plaintextSize: Int) -> Int {
        headerSize + plaintextSize + tagSize * chunkCount(plaintextSize: plaintextSize)
    }

    /// nil when the length cannot be a blob (body shorter than one tag).
    public static func plaintextSize(encryptedSize: Int) -> Int? {
        let body = encryptedSize - headerSize
        guard body >= tagSize else { return nil }
        let size = body - tagSize * ((body + sealedChunkSize - 1) / sealedChunkSize)
        return Self.encryptedSize(plaintextSize: size) == encryptedSize ? size : nil
    }

    static func chunkCount(plaintextSize: Int) -> Int {
        max(1, (plaintextSize + chunkSize - 1) / chunkSize)
    }

    /// The chunks holding a plaintext byte range (non-empty, inside the file).
    public static func chunks(covering range: Range<Int>, plaintextSize: Int) -> ClosedRange<Int> {
        (range.lowerBound / chunkSize)...((range.upperBound - 1) / chunkSize)
    }

    /// Where a chunk sits in the blob, and which plaintext bytes it holds.
    public static func chunkLocation(_ index: Int, plaintextSize: Int) -> (sealed: Range<Int>, plain: Range<Int>, isLast: Bool) {
        let plainStart = index * chunkSize
        let plainEnd = min(plainStart + chunkSize, plaintextSize)
        let sealedStart = headerSize + index * sealedChunkSize
        return (
            sealedStart..<sealedStart + (plainEnd - plainStart) + tagSize,
            plainStart..<plainEnd,
            index == chunkCount(plaintextSize: plaintextSize) - 1
        )
    }

    public func encrypt(_ data: Data, objectKey: String) throws -> Data {
        try encrypt(data, objectKey: objectKey, salt: Self.randomSalt())
    }

    func encrypt(_ data: Data, objectKey: String, salt: Data) throws -> Data {
        let key = fileKey(salt: salt, objectKey: objectKey)
        let count = Self.chunkCount(plaintextSize: data.count)
        var blob = Self.magic + salt
        for index in 0..<count {
            let start = data.startIndex + index * Self.chunkSize
            let end = min(start + Self.chunkSize, data.endIndex)
            blob += try Self.seal(data[start..<end], key: key, index: index, isLast: index == count - 1)
        }
        return blob
    }

    public func decrypt(_ blob: Data, objectKey: String) throws -> Data {
        var opener = BlobOpener(crypto: self, objectKey: objectKey)
        return try opener.open(blob) + opener.finish()
    }

    /// Hands out the blob for a file piece by piece (header, then one
    /// sealed chunk per 1 MiB read), so a file of any size stays out of memory.
    func writeSealed(fileAt source: URL, objectKey: String, salt: Data, to write: (Data) throws -> Void) throws {
        let key = fileKey(salt: salt, objectKey: objectKey)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try write(Self.magic + salt)
        var index = 0
        var chunk = try Self.read(Self.chunkSize, from: input)
        while true {
            let next = try Self.read(Self.chunkSize, from: input)
            try autoreleasepool {
                try write(Self.seal(chunk, key: key, index: index, isLast: next.isEmpty))
            }
            if next.isEmpty { break }
            chunk = next
            index += 1
        }
    }

    /// Any byte range of the blob a file encrypts to, made straight from
    /// the file: only the chunks the range touches are read and sealed. With
    /// the same salt the bytes are identical every time, so a multipart
    /// upload can cut parts anywhere and re-send one after a failure.
    func sealedSlice(
        _ range: Range<Int>, ofFileAt source: URL, plaintextSize: Int, objectKey: String, salt: Data
    ) throws -> Data {
        let header = Self.magic + salt
        var slice = Data(capacity: range.count)
        slice += header[range.clamped(to: 0..<Self.headerSize)]
        let body = range.clamped(to: Self.headerSize..<Self.encryptedSize(plaintextSize: plaintextSize))
        guard !body.isEmpty else { return slice }

        let key = fileKey(salt: salt, objectKey: objectKey)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let first = (body.lowerBound - Self.headerSize) / Self.sealedChunkSize
        let last = (body.upperBound - 1 - Self.headerSize) / Self.sealedChunkSize
        for index in first...last {
            let location = Self.chunkLocation(index, plaintextSize: plaintextSize)
            try input.seek(toOffset: UInt64(location.plain.lowerBound))
            let plain = try Self.read(location.plain.count, from: input)
            guard plain.count == location.plain.count else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: source.path])
            }
            let sealed = try autoreleasepool { try Self.seal(plain, key: key, index: index, isLast: location.isLast) }
            let wanted = body.clamped(to: location.sealed)
            let start = sealed.startIndex + wanted.lowerBound - location.sealed.lowerBound
            slice += sealed[start..<start + wanted.count]
        }
        return slice
    }

    static func randomSalt() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    fileprivate func fileKey(header: Data, objectKey: String) throws -> SymmetricKey {
        guard header.count >= Self.headerSize, header.prefix(4) == Self.magic else { throw CloudCryptoError.damaged }
        let base = header.startIndex
        return fileKey(salt: header[base + 4..<base + Self.headerSize], objectKey: objectKey)
    }

    private static func seal(_ chunk: Data, key: SymmetricKey, index: Int, isLast: Bool) throws -> Data {
        let box = try AES.GCM.seal(chunk, using: key, nonce: chunkNonce(index: index, isLast: isLast))
        return box.ciphertext + box.tag
    }

    fileprivate static func open(_ sealed: Data, key: SymmetricKey, index: Int, isLast: Bool) throws -> Data {
        guard sealed.count >= tagSize else { throw CloudCryptoError.damaged }
        do {
            let box = try AES.GCM.SealedBox(
                nonce: chunkNonce(index: index, isLast: isLast),
                ciphertext: sealed.dropLast(tagSize),
                tag: sealed.suffix(tagSize)
            )
            return try AES.GCM.open(box, using: key)
        } catch {
            throw CloudCryptoError.damaged
        }
    }

    private static func chunkNonce(index: Int, isLast: Bool) throws -> AES.GCM.Nonce {
        var bytes = Data(count: 3)
        withUnsafeBytes(of: UInt64(index).bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(isLast ? 1 : 0)
        return try AES.GCM.Nonce(data: bytes)
    }

    private static func read(_ count: Int, from handle: FileHandle) throws -> Data {
        var data = Data()
        while data.count < count, let part = try handle.read(upToCount: count - data.count), !part.isEmpty {
            data += part
        }
        return data
    }

    // MARK: base64url without padding

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func data(base64URL text: String) -> Data? {
        guard !text.contains(where: { $0 == "+" || $0 == "/" || $0 == "=" }) else { return nil }
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64)
    }
}

/// Decrypts a blob as its bytes arrive, in whatever buffer sizes the
/// network delivers. A chunk is opened only once more bytes follow it, so
/// whatever remains at `finish` is the last chunk and must carry the final flag.
public struct BlobOpener {
    private let crypto: CloudCrypto
    private let objectKey: String
    private var key: SymmetricKey?
    private var pending = Data()
    private var index = 0

    public init(crypto: CloudCrypto, objectKey: String) {
        self.crypto = crypto
        self.objectKey = objectKey
    }

    public mutating func open(_ bytes: Data) throws -> Data {
        pending += bytes
        if key == nil {
            guard pending.count >= CloudCrypto.headerSize else { return Data() }
            key = try crypto.fileKey(header: pending, objectKey: objectKey)
            pending = Data(pending.dropFirst(CloudCrypto.headerSize))
        }
        guard let key else { return Data() }
        var plain = Data()
        var offset = pending.startIndex
        while pending.endIndex - offset > CloudCrypto.sealedChunkSize {
            let end = offset + CloudCrypto.sealedChunkSize
            plain += try CloudCrypto.open(pending[offset..<end], key: key, index: index, isLast: false)
            offset = end
            index += 1
        }
        if offset != pending.startIndex {
            pending = Data(pending[offset...])
        }
        return plain
    }

    public mutating func finish() throws -> Data {
        guard let key else { throw CloudCryptoError.damaged }
        let last = pending
        pending = Data()
        return try CloudCrypto.open(last, key: key, index: index, isLast: true)
    }
}

/// Opens single chunks fetched by byte range (video playback). Needs the
/// blob's 36 byte header once, and its total length to know the last chunk.
public struct BlobChunkReader: Sendable {
    public let plaintextSize: Int
    private let key: SymmetricKey

    public init(crypto: CloudCrypto, objectKey: String, header: Data, encryptedSize: Int) throws {
        guard let size = CloudCrypto.plaintextSize(encryptedSize: encryptedSize) else { throw CloudCryptoError.damaged }
        plaintextSize = size
        key = try crypto.fileKey(header: header, objectKey: objectKey)
    }

    public func open(_ sealed: Data, chunk index: Int) throws -> Data {
        let location = CloudCrypto.chunkLocation(index, plaintextSize: plaintextSize)
        guard sealed.count == location.sealed.count else { throw CloudCryptoError.damaged }
        return try CloudCrypto.open(sealed, key: key, index: index, isLast: location.isLast)
    }
}

public enum CloudCryptoError: Error, LocalizedError, Equatable {
    case badRecoveryKey
    case nameTooLong(String)
    case damaged

    public var errorDescription: String? {
        switch self {
        case .badRecoveryKey:
            "That is not a recovery key. A recovery key has 52 letters and digits in groups of 4."
        case .nameTooLong(let name):
            "“\(name)” is too long to upload encrypted. Names can be at most 163 bytes."
        case .damaged:
            "A file from the cloud is damaged or was changed by someone else, so it was not opened."
        }
    }
}
