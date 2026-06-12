import Foundation
import SwiftUI
import ImageIndexCore

/// A previously opened library, restorable via its security-scoped bookmark.
struct LibraryRef: Codable, Identifiable, Hashable {
    var path: String
    var bookmark: Data

    var id: String { path }
    var displayName: String { URL(filePath: path).lastPathComponent }

    private static let defaultsKey = "recentLibraries"

    static func load() -> [LibraryRef] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let refs = try? JSONDecoder().decode([LibraryRef].self, from: data)
        else { return [] }
        return refs
    }

    static func remember(path: String, bookmark: Data) {
        var refs = load().filter { $0.path != path }
        refs.insert(LibraryRef(path: path, bookmark: bookmark), at: 0)
        refs = Array(refs.prefix(8))
        if let data = try? JSONEncoder().encode(refs) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

@MainActor
@Observable
final class AppModel {
    var session: LibrarySession?
    var recents: [LibraryRef] = LibraryRef.load()
    var lastError: String?

    /// `url` must come from the open panel or a resolved security-scoped bookmark.
    func openFolder(_ url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        do {
            let newSession = try LibrarySession(root: url)
            session?.shutdown()
            session = newSession
            newSession.start()

            if let bookmark = try? url.bookmarkData(options: [.withSecurityScope]) {
                LibraryRef.remember(path: url.path, bookmark: bookmark)
                recents = LibraryRef.load()
            }
        } catch {
            if accessing { url.stopAccessingSecurityScopedResource() }
            lastError = "Could not open this folder as a library: \(error.localizedDescription)"
        }
    }

    func openRecent(_ ref: LibraryRef) {
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: ref.bookmark,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) else {
            lastError = "“\(ref.displayName)” is unavailable. Is the drive connected?"
            return
        }
        openFolder(url)
    }
}
