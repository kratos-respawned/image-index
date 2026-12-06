import SwiftUI

/// ⌘, — cloud drive server + account. The URL is applied on submit (not
/// per keystroke) because changing it swaps the API client and re-checks
/// the session.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var serverURLDraft = ""

    var body: some View {
        Form {
            IndexingSettings()

            Section("Cloud Drive") {
                TextField("Server URL", text: $serverURLDraft, prompt: Text(CloudAccountModel.defaultServerURL))
                    .onSubmit { model.cloud.applyServerURL(serverURLDraft) }
                    .help("The r2-drive-backend endpoint, e.g. https://r2-drive-backend.example.workers.dev")
                if serverURLDraft != model.cloud.serverURLString {
                    Button("Apply Server URL") {
                        model.cloud.applyServerURL(serverURLDraft)
                    }
                    .controlSize(.small)
                }
            }

            Section("Account") {
                switch model.cloud.state {
                case .checking:
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking session…").foregroundStyle(.secondary)
                    }
                case .signedOut:
                    Text("Not signed in — use the Cloud tab on the Welcome screen.")
                        .foregroundStyle(.secondary)
                case .signedIn(let user):
                    LabeledContent("Signed in as", value: user.email)
                    if let used = user.storageUsed, let allocated = user.storageAllocated, allocated > 0 {
                        LabeledContent("Storage") {
                            Text("\(Self.kb(used)) of \(Self.kb(allocated))")
                        }
                        ProgressView(value: Double(used), total: Double(allocated))
                    }
                    if model.cloud.keyState != .ready {
                        CloudKeyPane()
                    } else if let recoveryKey = model.cloud.revealedRecoveryKey {
                        LabeledContent("Recovery key") {
                            RecoveryKeyView(recoveryKey: recoveryKey)
                        }
                    } else {
                        Button("Show Recovery Key") {
                            Task { await model.cloud.revealRecoveryKey() }
                        }
                        .help("Asks for your Mac password or Touch ID first")
                        if let error = model.cloud.errorMessage {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                    Button("Sign Out", role: .destructive) {
                        Task { await model.cloud.signOut() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { serverURLDraft = model.cloud.serverURLString }
        .onDisappear { model.cloud.revealedRecoveryKey = nil }
    }

    private static func kb(_ kilobytes: Int) -> String {
        ByteCountFormatter.string(
            fromByteCount: Int64(kilobytes) * 1024, countStyle: .file
        )
    }
}
