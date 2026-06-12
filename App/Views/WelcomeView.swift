import SwiftUI

struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @State private var showPicker = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.stack")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("ImageIndex")
                .font(.largeTitle.bold())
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
        .padding(48)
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
}
