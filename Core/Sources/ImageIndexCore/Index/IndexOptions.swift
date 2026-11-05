import Foundation

/// Which analysis passes run. Turning one on later only processes what it missed.
public struct IndexOptions: Codable, Sendable, Equatable {
    public var readsText = true
    public var findsPeople = true
    public var analyzesVideos = true
    public var recognizesSounds = false

    public init() {}
}
