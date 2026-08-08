import SwiftUI
import ImageIndexCore

/// Full-window highlight while files hover over an open library, saying
/// exactly what letting go will do.
struct DropTargetOverlay: View {
    let session: LibrarySession

    private var title: String {
        switch session.source {
        case .local: "Add to “\(session.displayName)”"
        case .cloud: "Upload to “\(session.displayName)”"
        }
    }

    private var subtitle: String {
        switch session.source {
        case .local where session.isManagedCloudFolder:
            "Indexes on this Mac, then uploads to your cloud drive — hold ⌥ to move instead of copy"
        case .local: "Copies into the library folder — hold ⌥ to move instead"
        case .cloud: "Uploads to this library's folder on your cloud drive"
        }
    }

    private var icon: String {
        switch session.source {
        case .local: "square.and.arrow.down.on.square"
        case .cloud: "icloud.and.arrow.up"
        }
    }

    var body: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor).opacity(0.55)
            RoundedRectangle(cornerRadius: 20)
                .fill(.tint.opacity(0.06))
                .strokeBorder(.tint, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                .padding(24)
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(.tint)
                Text(title)
                    .font(.title2.weight(.semibold))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(28)
        }
        .allowsHitTesting(false)
    }
}

/// Compact drag-and-drop import state for the sidebar footer, mirroring
/// SyncStatusView.
struct ImportStatusView: View {
    let progress: DropImportProgress
    let isCloud: Bool

    var body: some View {
        if let text = statusText {
            Label(text, systemImage: icon)
                .font(.caption)
                .foregroundStyle(progress.phase == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
        }
    }

    private var statusText: String? {
        switch progress.phase {
        case .idle: nil
        case .preparing: "Preparing import…"
        case .copying:
            "\(progress.moving ? "Moving" : "Copying") \(processed)/\(progress.filesTotal)…"
        case .uploading:
            "Uploading \(processed)/\(progress.filesTotal) to cloud…"
        case .done: doneText
        case .failed: progress.errorMessage ?? "Import failed"
        }
    }

    /// Skips count toward the x/y so a merge-drop still walks to 100%.
    private var processed: Int {
        min(progress.filesDone + progress.skipped, progress.filesTotal)
    }

    private var doneText: String {
        let files = "\(progress.filesDone) file\(progress.filesDone == 1 ? "" : "s")"
        var text = isCloud
            ? "Uploaded \(files) — appears here after the next library sync"
            : "Imported \(files)"
        if let note = progress.note {
            text += " (\(note))"
        }
        return text
    }

    private var icon: String {
        switch progress.phase {
        case .done: isCloud ? "checkmark.icloud" : "checkmark.circle"
        case .failed: isCloud ? "exclamationmark.icloud" : "exclamationmark.triangle"
        default: isCloud ? "icloud.and.arrow.up" : "square.and.arrow.down"
        }
    }
}
