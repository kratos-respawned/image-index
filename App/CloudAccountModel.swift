import Foundation
import SwiftUI
import ImageIndexCore

/// App-global cloud account: which server, who is signed in, and what
/// libraries exist remotely. The session itself is a better-auth cookie
/// held by the URLSession cookie jar — this model only tracks the answer
/// to "who am I" and surfaces auth calls to the UI.
@MainActor
@Observable
final class CloudAccountModel {
    enum AuthState: Equatable {
        case checking
        case signedOut
        case signedIn(CloudUser)

        var user: CloudUser? {
            if case .signedIn(let user) = self { return user }
            return nil
        }
    }

    static let serverURLKey = "cloudServerURL"
    static let defaultServerURL = "http://localhost:8787"

    private(set) var serverURLString: String
    private(set) var client: CloudClient?
    private(set) var state: AuthState = .checking
    private(set) var libraries: [RemoteLibrary] = []
    private(set) var librariesLoading = false
    var busy = false
    var errorMessage: String?
    var infoMessage: String?

    init() {
        serverURLString = UserDefaults.standard.string(forKey: Self.serverURLKey)
            ?? Self.defaultServerURL
        rebuildClient()
    }

    var isSignedIn: Bool { state.user != nil }

    /// Explicit apply (not a didSet) so typing in a text field doesn't
    /// re-create clients and fire session checks per keystroke.
    func applyServerURL(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != serverURLString else { return }
        serverURLString = trimmed
        UserDefaults.standard.set(trimmed, forKey: Self.serverURLKey)
        rebuildClient()
    }

    private func rebuildClient() {
        if let url = URL(string: serverURLString), url.scheme != nil {
            client = CloudClient(baseURL: url)
        } else {
            client = nil
        }
        libraries = []
        state = .checking
        Task { await refreshSession() }
    }

    func refreshSession() async {
        guard let client else {
            state = .signedOut
            return
        }
        do {
            if let user = try await client.currentUser() {
                state = .signedIn(user)
            } else {
                state = .signedOut
            }
        } catch {
            state = .signedOut
        }
    }

    func signIn(email: String, password: String) async {
        guard let client else {
            errorMessage = "Set a valid server URL first (Settings)."
            return
        }
        busy = true
        defer { busy = false }
        errorMessage = nil
        infoMessage = nil
        do {
            let user = try await client.signIn(email: email, password: password)
            state = .signedIn(user)
            await loadLibraries()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signUp(name: String, email: String, password: String) async {
        guard let client else {
            errorMessage = "Set a valid server URL first (Settings)."
            return
        }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            try await client.signUp(name: name, email: email, password: password)
            infoMessage = "Account created — click the verification link sent to \(email), then sign in."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        await client?.signOut()
        state = .signedOut
        libraries = []
    }

    func loadLibraries() async {
        guard client != nil, isSignedIn else { return }
        librariesLoading = true
        defer { librariesLoading = false }
        do {
            libraries = try await libraryStore().remoteLibraries()
        } catch {
            errorMessage = "Could not load cloud libraries: \(error.localizedDescription)"
        }
    }

    func libraryStore() throws -> CloudLibraryStore {
        guard let client else { throw CloudError.invalidResponse("no server configured") }
        return CloudLibraryStore(client: client, cacheRoot: try CloudLibraryStore.defaultCacheRoot())
    }
}
