import SwiftUI
import ImageIndexCore

/// Cloud side of the welcome screen: auth when signed out, the remote
/// library list when signed in.
struct CloudWelcomePane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.cloud.state {
        case .checking:
            ProgressView("Contacting \(model.cloud.serverURLString)…")
                .controlSize(.small)
                .padding(.top, 12)
        case .signedOut:
            CloudAuthForm()
        case .signedIn(let user):
            if model.cloud.keyState == .ready {
                CloudLibraryList(user: user)
            } else {
                VStack(spacing: 10) {
                    CloudKeyPane()
                    Button("Sign Out", role: .destructive) {
                        Task { await model.cloud.signOut() }
                    }
                    .controlSize(.small)
                }
            }
        }
    }
}

/// Shown while signed in without a verified key: nothing is synced or
/// browsed until this Mac holds the account's encryption key.
struct CloudKeyPane: View {
    @Environment(AppModel.self) private var model
    @State private var recoveryKey = ""
    @State private var repeatedKey = ""
    @State private var hasRecoveryKey = false

    var body: some View {
        VStack(spacing: 10) {
            switch model.cloud.keyState {
            case .checking, .ready:
                ProgressView("Checking your encryption key…").controlSize(.small)
            case .needsSetup where !hasRecoveryKey:
                Text("Cloud files are encrypted on this Mac before upload. Set up encryption for this account, or enter the recovery key you already have.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button("Set Up Encryption on This Account") {
                    Task { await model.cloud.createKey() }
                }
                .buttonStyle(.borderedProminent)
                Button("I Already Have a Recovery Key") {
                    hasRecoveryKey = true
                }
            case .needsSetup, .needsRecoveryKey:
                Text("Your cloud files are encrypted. Enter your recovery key to open them on this Mac.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                SecureField("XXXX-XXXX-XXXX-…", text: $recoveryKey)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 320)
                    .onSubmit(unlock)
                if needsRepeat {
                    Text("This account has no key yet, so the one you enter becomes its key. Type it again to make sure it is right.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                    SecureField("Recovery key again", text: $repeatedKey)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                        .onSubmit(unlock)
                }
                Button("Unlock", action: unlock)
                    .buttonStyle(.borderedProminent)
                    .disabled(recoveryKey.isEmpty || (needsRepeat && repeatedKey.isEmpty))
            case .failed(let message):
                Text(message)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button("Try Again") {
                    Task { await model.cloud.setUpKey() }
                }
            }

            if let error = model.cloud.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
    }

    private var needsRepeat: Bool { model.cloud.keyState == .needsSetup }

    private func unlock() {
        let text = recoveryKey
        let repeated = needsRepeat ? repeatedKey : nil
        let cloud = model.cloud
        Task { await cloud.enterRecoveryKey(text, repeated: repeated) }
    }
}

/// The recovery key with a copy button, for the one-time sheet and Settings.
struct RecoveryKeyView: View {
    let recoveryKey: String

    var body: some View {
        HStack {
            Text(recoveryKey)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
            Button {
                let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
                let pasteboard = NSPasteboard.general
                pasteboard.declareTypes([.string, concealed], owner: nil)
                pasteboard.setString(recoveryKey, forType: .string)
                pasteboard.setData(Data(), forType: concealed)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }
        }
    }
}

/// Shown once after this Mac creates the account's key. Losing the key
/// means losing the cloud copy, since the server cannot decrypt anything.
struct NewRecoveryKeySheet: View {
    let recoveryKey: String
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save your recovery key")
                .font(.title2.bold())
            Text("Your photos are encrypted on this Mac before they are uploaded. This key is the only way to open them on another device or after reinstalling. The server cannot recover it for you.")
            RecoveryKeyView(recoveryKey: recoveryKey)
            Text("Copy it into your password manager now. You can see it again later in Settings after confirming it's you.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("I Saved It", action: done)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }
}

/// Email/password sign-in and sign-up against the drive backend
/// (better-auth). New accounts must click the emailed verification link
/// before their first sign-in — the server insists.
struct CloudAuthForm: View {
    @Environment(AppModel.self) private var model

    @State private var signingUp = false
    @State private var name = ""
    @State private var email = ""
    @State private var password = ""

    private var canSubmit: Bool {
        !email.isEmpty && password.count >= 8 && (!signingUp || !name.isEmpty)
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(signingUp
                 ? "Create an account to keep your photo index in the cloud."
                 : "Sign in to browse and sync your cloud libraries.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            VStack(spacing: 8) {
                if signingUp {
                    TextField("Name", text: $name)
                }
                TextField("Email", text: $email)
                    .textContentType(.username)
                SecureField("Password (8+ characters)", text: $password)
                    .textContentType(signingUp ? .newPassword : .password)
                    .onSubmit { if canSubmit { submit() } }
            }
            .textFieldStyle(.roundedBorder)
            .frame(width: 280)
            .disabled(model.cloud.busy)

            if let error = model.cloud.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }
            if let info = model.cloud.infoMessage {
                Text(info)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            Button(signingUp ? "Create Account" : "Sign In") {
                submit()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canSubmit || model.cloud.busy)

            if model.cloud.busy {
                ProgressView().controlSize(.small)
            }

            Button(signingUp ? "Have an account? Sign in" : "New here? Create an account") {
                signingUp.toggle()
                model.cloud.errorMessage = nil
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.tint)

            Text("Server: \(model.cloud.serverURLString) — change in Settings (⌘,)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 6)
        }
    }

    private func submit() {
        let cloud = model.cloud
        Task {
            if signingUp {
                await cloud.signUp(name: name, email: email, password: password)
            } else {
                await cloud.signIn(email: email, password: password)
            }
        }
    }
}

/// Libraries other machines (or this one) pushed under `imageindex/` on
/// the drive. Opening one downloads its index snapshot if needed and
/// browses it with the normal timeline/search UI.
struct CloudLibraryList: View {
    let user: CloudUser
    @Environment(AppModel.self) private var model

    @State private var newFolderName = ""

    /// A library that this Mac drives as a direct folder is opened through
    /// its writable row below, not as a read-only snapshot of itself.
    private var remoteLibraries: [RemoteLibrary] {
        model.cloud.libraries.filter { library in
            !model.directLibraries.contains { $0.name == library.displayName }
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            if remoteLibraries.isEmpty && model.directLibraries.isEmpty && !model.cloud.librariesLoading {
                Text("No cloud libraries yet.\nOpen a local folder and use “Sync to Cloud” to push its index here — or create a cloud folder below and drop photos straight into it.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            if model.cloud.librariesLoading {
                ProgressView("Loading libraries…").controlSize(.small)
            }

            ForEach(model.directLibraries) { ref in
                Button {
                    model.openDirectLibrary(ref)
                } label: {
                    HStack {
                        Image(systemName: "icloud.and.arrow.up")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(ref.name)
                            Text("Direct cloud folder — drop photos to index & upload")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(8)
                    .frame(width: 320)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(model.openingCloudLibrary)
            }

            ForEach(remoteLibraries) { library in
                Button {
                    model.openCloudLibrary(library)
                } label: {
                    HStack {
                        Image(systemName: "externaldrive.badge.icloud")
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(library.displayName)
                            Text("\(library.manifest.assetCount.formatted()) items · updated \(Self.updated(library))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(8)
                    .frame(width: 320)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(model.openingCloudLibrary)
            }

            HStack(spacing: 6) {
                TextField("New cloud folder name", text: $newFolderName)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { createFolder() }
                Button {
                    createFolder()
                } label: {
                    Label("Create", systemImage: "folder.badge.plus")
                }
                .disabled(!canCreate)
                .help("Create a folder on your cloud drive — no local folder needed, just drop photos in and this Mac indexes and uploads them")
            }
            .frame(width: 320)
            .disabled(model.creatingDirectFolder)

            if model.creatingDirectFolder {
                ProgressView("Creating cloud folder…").controlSize(.small)
            }

            if model.openingCloudLibrary {
                ProgressView("Fetching library index…").controlSize(.small)
            }

            if let error = model.cloud.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 300)
            }

            HStack(spacing: 12) {
                Button {
                    Task { await model.cloud.loadLibraries() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.cloud.librariesLoading)

                Button("Sign Out", role: .destructive) {
                    Task { await model.cloud.signOut() }
                }
            }
            .controlSize(.small)
            .padding(.top, 4)

            Text(user.email)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .task {
            await model.cloud.loadLibraries()
        }
    }

    private var canCreate: Bool {
        !newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !model.creatingDirectFolder
    }

    private func createFolder() {
        guard canCreate else { return }
        let name = newFolderName
        let model = self.model
        Task {
            await model.createDirectCloudFolder(named: name)
        }
        newFolderName = ""
    }

    private static func updated(_ library: RemoteLibrary) -> String {
        let date = Date(timeIntervalSince1970: library.manifest.generatedAt)
        return date.formatted(.relative(presentation: .named))
    }
}

/// Compact sync state for the sidebar footer, mirroring IndexProgressView.
struct SyncStatusView: View {
    let progress: CloudSyncEngine.Progress

    var body: some View {
        if let text = statusText {
            Label(text, systemImage: icon)
                .font(.caption)
                .foregroundStyle(progress.phase == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
                .help(progress.skippedNames.joined(separator: "\n"))
        }
    }

    private var statusText: String? {
        switch progress.phase {
        case .idle: nil
        case .preparing: "Preparing cloud sync…"
        case .thumbnails: "Uploading thumbnails \(progress.thumbsUploaded)/\(progress.thumbsTotal)"
        case .originals: "Uploading files \(progress.originalsUploaded)/\(progress.originalsTotal)"
        case .index: "Uploading search index…"
        case .manifest: "Publishing manifest…"
        case .done where !progress.skippedNames.isEmpty:
            "Synced to cloud · \(progress.skippedNames.count) skipped, names too long to encrypt"
        case .done: "Synced to cloud"
        case .failed: progress.errorMessage ?? "Sync failed"
        }
    }

    private var icon: String {
        switch progress.phase {
        case .done: "checkmark.icloud"
        case .failed: "exclamationmark.icloud"
        default: "icloud.and.arrow.up"
        }
    }
}
