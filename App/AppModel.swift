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

/// A "direct" cloud folder: created on the drive first, backed locally only
/// by an app-managed root under Application Support. The app is purely the
/// indexing interface — drop files in, they index here and sync up.
struct DirectLibraryRef: Codable, Identifiable, Hashable {
    var name: String

    var id: String { name }

    private static let defaultsKey = "directCloudFolders"

    static func load() -> [DirectLibraryRef] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let refs = try? JSONDecoder().decode([DirectLibraryRef].self, from: data)
        else { return [] }
        return refs
    }

    static func save(_ refs: [DirectLibraryRef]) {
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
    var directLibraries: [DirectLibraryRef] = DirectLibraryRef.load()
    var lastError: String?
    let cloud = CloudAccountModel()
    var openingCloudLibrary = false
    var creatingDirectFolder = false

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

    /// Back to the Welcome screen, releasing the open library entirely so
    /// another folder or cloud library can be opened.
    func closeLibrary() {
        session?.shutdown()
        session = nil
        recents = LibraryRef.load()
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

    // MARK: Direct cloud folders

    static func directLibrariesRoot() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        return base.appending(path: "ImageIndex/direct", directoryHint: .isDirectory)
    }

    /// Create the folder on the drive via the API (so it exists and the
    /// name is claimed immediately), then open its managed local root as a
    /// regular indexing session.
    func createDirectCloudFolder(named rawName: String) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        guard !name.contains("/"), !name.hasPrefix(".") else {
            cloud.errorMessage = "Folder names can't contain “/” or start with “.”"
            return
        }
        guard let client = cloud.client, cloud.isReady else {
            cloud.errorMessage = "Sign in and enter your recovery key first to create a cloud folder."
            return
        }
        creatingDirectFolder = true
        defer { creatingDirectFolder = false }
        do {
            // Idempotent server-side: an existing folder of this name is
            // simply adopted, exactly like the sync engine does.
            _ = try await client.createFolder(name: name, parentPath: "")
            let dir = try Self.directLibrariesRoot().appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if !directLibraries.contains(where: { $0.name == name }) {
                directLibraries.insert(DirectLibraryRef(name: name), at: 0)
                DirectLibraryRef.save(directLibraries)
            }
            cloud.errorMessage = nil
            openManagedLibrary(at: dir)
        } catch {
            cloud.errorMessage = "Could not create cloud folder: \(error.localizedDescription)"
        }
    }

    func openDirectLibrary(_ ref: DirectLibraryRef) {
        do {
            let dir = try Self.directLibrariesRoot().appending(path: ref.name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            openManagedLibrary(at: dir)
        } catch {
            lastError = "Could not open “\(ref.name)”: \(error.localizedDescription)"
        }
    }

    /// App-managed root: no security scope, no Finder recents entry, and
    /// pushes to the drive by itself once dropped files finish indexing.
    private func openManagedLibrary(at url: URL) {
        do {
            let newSession = try LibrarySession(root: url)
            newSession.isManagedCloudFolder = true
            newSession.autoSyncClient = cloud.client
            session?.shutdown()
            session = newSession
            newSession.start()
        } catch {
            lastError = "Could not open this folder as a library: \(error.localizedDescription)"
        }
    }

    /// Cloud adapter path: materialize the remote library into the local
    /// cache (index.db downloads only when its hash changed) and browse it
    /// with the regular session machinery.
    func openCloudLibrary(_ library: RemoteLibrary) {
        guard !openingCloudLibrary else { return }
        guard cloud.isReady else {
            lastError = CloudError.locked.localizedDescription
            return
        }
        openingCloudLibrary = true
        Task {
            defer { openingCloudLibrary = false }
            do {
                let store = try cloud.libraryStore()
                let cacheDir = try await store.materialize(library)
                let thumbSource = await store.thumbnailSource(for: library)
                let originalSource = await store.originalSource(for: library)
                let newSession = try LibrarySession(
                    cloudLibrary: library, cacheDir: cacheDir,
                    thumbSource: thumbSource, originalSource: originalSource
                )
                session?.shutdown()
                session = newSession
                newSession.start()
            } catch {
                lastError = "Could not open cloud library: \(error.localizedDescription)"
            }
        }
    }

    /// Re-check the remote manifest for the currently open cloud library
    /// and reopen it if a newer snapshot was pushed.
    func refreshCloudLibrary() {
        guard let session, case .cloud(let library) = session.source else { return }
        Task {
            do {
                let store = try cloud.libraryStore()
                let libraries = try await store.remoteLibraries()
                guard let updated = libraries.first(where: { $0.id == library.id }) else {
                    lastError = "This library no longer exists in the cloud."
                    return
                }
                openCloudLibrary(updated)
            } catch {
                lastError = "Could not refresh: \(error.localizedDescription)"
            }
        }
    }
}
