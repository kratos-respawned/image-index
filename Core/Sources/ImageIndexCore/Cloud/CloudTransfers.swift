import Foundation

/// Request body for an encrypted upload, produced while URLSession reads
/// it: a writer thread reads the file 1 MiB at a time, seals each chunk and
/// writes it into a bound stream pair, so memory stays constant and no
/// temporary copy exists. When URLSession asks for the body again (redirect,
/// retry) the new stream starts over from the first chunk with the same
/// salt, so the length stays the one the presigned URL signed.
final class SealedUploadBody: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let sealedSize: Int
    private let crypto: CloudCrypto
    private let fileURL: URL
    private let objectKey: String
    private let salt: Data
    private let writers = DispatchGroup()
    // Touched from URLSession's queue and the writer threads, always under `lock`.
    private let lock = NSLock()
    private var readEnds: [InputStream] = []
    private var writeFailure: (any Error)?

    private struct StreamClosed: Error {}

    init(crypto: CloudCrypto, fileURL: URL, objectKey: String, sealedSize: Int, salt: Data = CloudCrypto.randomSalt()) {
        self.crypto = crypto
        self.salt = salt
        self.fileURL = fileURL
        self.objectKey = objectKey
        self.sealedSize = sealedSize
    }

    /// A problem on the writing side (file unreadable or changed), as
    /// opposed to the network closing the stream.
    var failure: (any Error)? {
        lock.withLock { writeFailure }
    }

    func makeStream() -> InputStream {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 256 * 1024, inputStream: &input, outputStream: &output)
        nonisolated(unsafe) let writeEnd = output!
        let readEnd = input!
        lock.withLock { readEnds.append(readEnd) }
        writers.enter()
        Thread { [self] in
            defer { writers.leave() }
            write(to: writeEnd)
        }.start()
        return readEnd
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void
    ) {
        closeStreams()
        completionHandler(makeStream())
    }

    /// Closing the read ends unblocks any writer still waiting for space;
    /// returns once every writer has closed its file and stream.
    func finish() async {
        closeStreams()
        await withCheckedContinuation { continuation in
            writers.notify(queue: .global()) { continuation.resume() }
        }
    }

    private func closeStreams() {
        let streams = lock.withLock {
            defer { readEnds.removeAll() }
            return readEnds
        }
        for stream in streams {
            stream.close()
        }
    }

    private func write(to output: OutputStream) {
        output.open()
        defer { output.close() }
        var written = 0
        do {
            try crypto.writeSealed(fileAt: fileURL, objectKey: objectKey, salt: salt) { piece in
                written += piece.count
                guard written <= sealedSize else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path]) }
                try Self.writeAll(piece, to: output)
            }
            guard written == sealedSize else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: fileURL.path]) }
        } catch is StreamClosed {
        } catch {
            lock.withLock { writeFailure = writeFailure ?? error }
        }
    }

    private static func writeAll(_ data: Data, to output: OutputStream) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = output.write(base + offset, maxLength: raw.count - offset)
                guard count > 0 else { throw StreamClosed() }
                offset += count
            }
        }
    }
}

/// Receives one encrypted download and writes plaintext as each network
/// buffer arrives.
// URLSession calls one task's delegate a callback at a time, so the state needs no lock.
final class SealedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private var opener: BlobOpener
    private let output: FileHandle
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<Void, any Error>?

    init(opener: BlobOpener, output: FileHandle) {
        self.opener = opener
        self.output = output
    }

    func run(_ task: URLSessionDataTask) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                task.delegate = self
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            failure = CloudError.http(status: status, message: "download failed")
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            try output.write(contentsOf: opener.open(data))
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if failure == nil, let error {
            failure = error
        }
        if failure == nil {
            do { try output.write(contentsOf: opener.finish()) } catch { failure = error }
        }
        if let failure {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}
