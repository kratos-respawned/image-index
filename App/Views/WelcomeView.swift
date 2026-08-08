import SwiftUI

/// The adapter fork: browse a folder on this Mac (everything local, as
/// before) or sign in to the cloud drive and open a library some machine
/// pushed there. Same app, same browsing UI behind both doors.
struct WelcomeView: View {
    enum SourceMode: String, CaseIterable, Identifiable {
        case local = "This Mac"
        case cloud = "Cloud"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @State private var mode: SourceMode = .local
    @State private var showPicker = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: mode == .local ? "photo.stack" : "icloud")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
                .frame(height: 64)
            Text("ImageIndex")
                .font(.largeTitle.bold())

            Picker("Source", selection: $mode) {
                ForEach(SourceMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 260)
            .padding(.bottom, 6)

            switch mode {
            case .local: localPane
            case .cloud: CloudWelcomePane()
            }
        }
        .padding(48)
        .frame(maxWidth: 520)
        .fileImporter(
            isPresented: $showPicker,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                model.openFolder(url)
            }
        }
        .fileDialogMessage("Choose a folder or drive to index and browse")
        .fileDialogConfirmationLabel("Open Library")
    }

    @ViewBuilder
    private var localPane: some View {
        Text("Browse and search a folder or drive full of photos — entirely on this Mac.")
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

        Button("Open Folder…") {
            showPicker = true
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.extraLarge)
        .keyboardShortcut("o")
        .padding(.top, 8)

        if !model.recents.isEmpty {
            Divider().frame(maxWidth: 280).padding(.vertical, 8)
            ForEach(model.recents.prefix(5)) { ref in
                Button {
                    model.openRecent(ref)
                } label: {
                    Label(ref.displayName, systemImage: "externaldrive")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
            }
        }
    }
}
