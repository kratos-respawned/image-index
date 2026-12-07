import AVFoundation
import UniformTypeIdentifiers
import ImageIndexCore

/// Plays an encrypted cloud video without downloading it first: AVPlayer
/// asks for byte ranges of a custom-scheme URL, and each is answered with
/// plaintext decrypted from just the chunks that range needs.
final class EncryptedVideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let scheme = "imageindex-encrypted"

    let asset: AVURLAsset
    private let reader: EncryptedRangeReader
    private let contentType: String
    private let queue = DispatchQueue(label: "encrypted-video-loader")
    // Only touched on `queue`, where AVFoundation calls this delegate.
    private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(reader: EncryptedRangeReader, fileExtension: String) {
        self.reader = reader
        contentType = UTType(filenameExtension: fileExtension.lowercased())?.identifier ?? UTType.movie.identifier
        asset = AVURLAsset(url: URL(string: "\(Self.scheme)://video.\(fileExtension)")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        nonisolated(unsafe) let request = loadingRequest
        loads[id] = Task { [reader, contentType, queue] in
            await Self.answer(request, reader: reader, contentType: contentType)
            queue.async { [weak self] in self?.loads[id] = nil }
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        loads.removeValue(forKey: ObjectIdentifier(loadingRequest))?.cancel()
    }

    /// Answers chunk by chunk, so playback can start before a long range is done.
    private static func answer(_ request: AVAssetResourceLoadingRequest, reader: EncryptedRangeReader, contentType: String) async {
        do {
            let size = try await reader.plaintextSize()
            if let info = request.contentInformationRequest {
                info.contentType = contentType
                info.contentLength = Int64(size)
                info.isByteRangeAccessSupported = true
            }
            if let data = request.dataRequest {
                let start = Int(data.currentOffset)
                let end = data.requestsAllDataToEndOfResource
                    ? size
                    : min(size, Int(data.requestedOffset) + data.requestedLength)
                var offset = start
                while offset < end {
                    try Task.checkCancellation()
                    let next = min(end, (offset / CloudCrypto.chunkSize + 1) * CloudCrypto.chunkSize)
                    let plain = try await reader.read(offset..<next)
                    data.respond(with: plain)
                    offset = next
                }
            }
            guard !Task.isCancelled, !request.isCancelled else { return }
            request.finishLoading()
        } catch {
            guard !Task.isCancelled, !request.isCancelled else { return }
            request.finishLoading(with: error)
        }
    }
}
