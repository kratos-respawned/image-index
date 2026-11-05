import Foundation
import AVFoundation
import SoundAnalysis

/// Sounds heard in a video, as search words ("dog bark", "applause").
public enum VideoSounds {
    static let minConfidence = 0.6
    static let minWindows = 2

    public static func labels(in url: URL) async throws -> [String] {
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return [] }

        let analyzer = try SNAudioFileAnalyzer(url: url)
        let listener = SoundListener()
        try analyzer.add(SNClassifySoundRequest(classifierIdentifier: .version1), withObserver: listener)
        await analyzer.analyze()
        if let failure = listener.failure { throw failure }

        return listener.windowsHeard
            .filter { $0.value >= minWindows }
            .keys.sorted()
            .map { $0.replacingOccurrences(of: "_", with: " ") }
    }
}

private final class SoundListener: NSObject, SNResultsObserving {
    var windowsHeard: [String: Int] = [:]
    var failure: Error?

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        for sound in result.classifications where sound.confidence >= VideoSounds.minConfidence {
            windowsHeard[sound.identifier, default: 0] += 1
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        failure = error
    }
}
