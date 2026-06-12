import SwiftUI
import AppKit
import ImageIndexCore

struct ThumbCell: View {
    let stub: AssetStub
    let store: ThumbnailStore
    let fileURL: URL
    let isInspected: Bool
    let onInspect: () -> Void
    let onOpen: () -> Void

    @State private var image: CGImage?

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if stub.kind == .video {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill").font(.system(size: 8))
                        if let duration = stub.duration {
                            Text(Self.timestamp(duration))
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(4)
                }
            }
            .overlay {
                if isInspected {
                    Rectangle().strokeBorder(.tint, lineWidth: 3)
                }
            }
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded { onOpen() })
            .simultaneousGesture(TapGesture().onEnded { onInspect() })
            .contextMenu {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
            }
            .task(id: stub.id) {
                if image == nil {
                    image = await store.thumbnail(assetID: stub.id, relPath: stub.relPath, kind: stub.kind)
                }
            }
            .accessibilityLabel(stub.relPath)
    }

    static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 360_000 else { return "0:00" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}
