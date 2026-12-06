import Foundation
import SwiftUI
import LocalAuthentication
import ImageIndexCore

/// App-global cloud account: which server, who is signed in, and what
/// libraries exist remotely. The session itself is a better-auth cookie
/// held by the URLSession cookie jar — this model only tracks the answer
/// to "who am I" and surfaces auth calls to the UI.
///
/// After sign-in it also sets up the encryption key: cloud files are
/// encrypted on this Mac, and nothing is synced or browsed until the key
/// in the Keychain (or a typed recovery key) matches the account's key check.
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

    enum KeyState: Equatable {
        case checking
        case needsSetup
        case needsRecoveryKey
        case ready
        case failed(String)
    }

    static let serverURLKey = "cloudServerURL"
    static let defaultServerURL = "http://localhost:8787"

    private(set) var serverURLString: String
    private(set) var client: CloudClient?
    private(set) var state: AuthState = .checking
    private(set) var libraries: [RemoteLibrary] = []
    private(set) var librariesLoading = false
    private(set) var keyState: KeyState = .checking
    /// Shown once per account, until the person confirms they saved it.
    var newRecoveryKey: String?
    var revealedRecoveryKey: String?
    private var crypto: CloudCrypto?
    private var serverKeyCheck: String?
    var busy = false
    var errorMessage: String?
    var infoMessage: String?

    init() {
        serverURLString = UserDefaults.standard.string(forKey: Self.serverURLKey)
            ?? Self.defaultServerURL
        rebuildClient()
    }

    var isSignedIn: Bool { state.user != nil }
    var isReady: Bool { isSignedIn && keyState == .ready }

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
        forgetKey()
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
                await setUpKey()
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
            await setUpKey()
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
        forgetKey()
    }

    private func forgetKey() {
        client?.lock()
        crypto = nil
        serverKeyCheck = nil
        keyState = .checking
        newRecoveryKey = nil
        revealedRecoveryKey = nil
    }

    // MARK: Encryption key

    /// Later devices use the Keychain copy if it matches the account's
    /// check, or ask for the recovery key. An account with no check yet
    /// gets one only after the person picks "set up" or enters a key.
    func setUpKey() async {
        guard let client, let user = state.user else { return }
        keyState = .checking
        do {
            let check = try await client.keyCheck()
            let stored = try CloudKeychain.load(userID: user.id)
            guard let check else {
                if let stored {
                    try await publish(CloudCrypto(masterKey: stored), for: user)
                } else {
                    keyState = .needsSetup
                }
                return
            }
            serverKeyCheck = check
            if let stored, CloudCrypto(masterKey: stored).verifies(check) {
                unlock(with: CloudCrypto(masterKey: stored), for: user)
            } else {
                keyState = .needsRecoveryKey
            }
        } catch {
            keyState = .failed("Could not set up encryption: \(error.localizedDescription)")
        }
    }

    func createKey() async {
        guard let user = state.user else { return }
        do {
            try await publish(CloudCrypto(masterKey: CloudCrypto.newMasterKey()), for: user)
        } catch {
            keyState = .failed("Could not set up encryption: \(error.localizedDescription)")
        }
    }

    func enterRecoveryKey(_ text: String) async {
        guard let user = state.user else { return }
        errorMessage = nil
        do {
            let crypto = CloudCrypto(masterKey: try CloudCrypto.masterKey(fromRecoveryKey: text))
            guard let serverKeyCheck else {
                markRecoveryKeyShown(for: user)
                try await publish(crypto, for: user)
                await loadLibraries()
                return
            }
            guard crypto.verifies(serverKeyCheck) else {
                errorMessage = "That recovery key does not belong to this account."
                return
            }
            markRecoveryKeyShown(for: user)
            unlock(with: crypto, for: user)
            do {
                try CloudKeychain.save(crypto.masterKey, userID: user.id)
            } catch {
                errorMessage = "Unlocked, but the key could not be saved in the Keychain, so you will be asked again next time: \(error.localizedDescription)"
            }
            await loadLibraries()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The key goes into the Keychain before its check goes to the server,
    /// so a lost response can never leave the account with a key nobody has.
    private func publish(_ crypto: CloudCrypto, for user: CloudUser) async throws {
        guard let client else { return }
        try CloudKeychain.save(crypto.masterKey, userID: user.id)
        do {
            try await client.setKeyCheck(crypto.makeKeyCheck())
        } catch CloudError.http(let status, _) where status == 409 {
            let check = try await client.keyCheck()
            guard let check, crypto.verifies(check) else {
                serverKeyCheck = check
                keyState = .needsRecoveryKey
                errorMessage = "Another device set up encryption for this account first. Enter that device's recovery key."
                return
            }
        }
        unlock(with: crypto, for: user)
    }

    func confirmRecoveryKeySaved() {
        if let user = state.user {
            markRecoveryKeyShown(for: user)
        }
        newRecoveryKey = nil
    }

    private func markRecoveryKeyShown(for user: CloudUser) {
        UserDefaults.standard.set(true, forKey: Self.recoveryKeyShownKey(for: user))
    }

    private static func recoveryKeyShownKey(for user: CloudUser) -> String {
        "cloudRecoveryKeyShown.\(user.id)"
    }

    func revealRecoveryKey() async {
        guard let crypto else { return }
        do {
            let allowed = try await LAContext().evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: "show your cloud recovery key"
            )
            if allowed { revealedRecoveryKey = crypto.recoveryKey }
        } catch {
            if (error as? LAError)?.code != .userCancel {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Shows the one-time recovery key sheet until the person confirms it,
    /// even if the app quit before they saw it.
    private func unlock(with crypto: CloudCrypto, for user: CloudUser) {
        client?.unlock(with: crypto)
        self.crypto = crypto
        keyState = .ready
        if !UserDefaults.standard.bool(forKey: Self.recoveryKeyShownKey(for: user)) {
            newRecoveryKey = crypto.recoveryKey
        }
    }

    func loadLibraries() async {
        guard client != nil, isReady else { return }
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
