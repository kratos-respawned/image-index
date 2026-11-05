import SwiftUI
import ImageIndexCore

struct IndexProgressView: View {
    let progress: Indexer.Progress

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch progress.phase {
            case .idle:
                EmptyView()
            case .discovering:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(progress.dirsChanged == 0
                        ? "Verifying \(progress.dirsChecked.formatted()) folders…"
                        : "\(progress.dirsChanged.formatted()) folders changed · \(progress.discovered.formatted()) files")
                        .font(.caption)
                }
            case .metadata:
                ProgressView(
                    value: Double(progress.metaDone),
                    total: Double(max(progress.metaTotal, 1))
                )
                .controlSize(.small)
                Text("Reading metadata \(progress.metaDone.formatted()) / \(progress.metaTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .geocoding:
                ProgressView(
                    value: Double(progress.geoDone),
                    total: Double(max(progress.geoTotal, 1))
                )
                .controlSize(.small)
                Text("Locating photos \(progress.geoDone.formatted()) / \(progress.geoTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .embedding:
                ProgressView(
                    value: Double(progress.embedDone),
                    total: Double(max(progress.embedTotal, 1))
                )
                .controlSize(.small)
                Text("Indexing for search \(progress.embedDone.formatted()) / \(progress.embedTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .faces:
                ProgressView(
                    value: Double(progress.faceDone),
                    total: Double(max(progress.faceTotal, 1))
                )
                .controlSize(.small)
                Text("Finding people \(progress.faceDone.formatted()) / \(progress.faceTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ocr:
                ProgressView(
                    value: Double(progress.ocrDone),
                    total: Double(max(progress.ocrTotal, 1))
                )
                .controlSize(.small)
                Text("Reading text in photos \(progress.ocrDone.formatted()) / \(progress.ocrTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .video:
                ProgressView(
                    value: Double(progress.videoDone),
                    total: Double(max(progress.videoTotal, 1))
                )
                .controlSize(.small)
                Text("Watching videos \(progress.videoDone.formatted()) / \(progress.videoTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .sounds:
                ProgressView(
                    value: Double(progress.soundDone),
                    total: Double(max(progress.soundTotal, 1))
                )
                .controlSize(.small)
                Text("Listening to videos \(progress.soundDone.formatted()) / \(progress.soundTotal.formatted())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .done:
                Label("Indexed \(progress.discovered.formatted()) files", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed:
                Label("Indexing failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                if let message = progress.errorMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .opacity(progress.phase == .idle ? 0 : 1)
    }
}
