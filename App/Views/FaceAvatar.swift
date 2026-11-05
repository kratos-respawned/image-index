import SwiftUI
import ImageIndexCore

/// Circular face crop rendered from the asset's cached thumbnail and the
/// stored normalized face rect (top-left origin) — no separate face cache.
struct FaceAvatar: View {
    let summary: ClusterSummary
    let store: ThumbnailStore
    var diameter: CGFloat = 28

    @State private var face: CGImage?

    var body: some View {
        Group {
            if let face {
                Image(decorative: face, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .foregroundStyle(.quaternary)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .task(id: summary.id) {
            await load()
        }
    }

    private func load() async {
        let source = if let time = summary.coverTime {
            await store.videoFrame(relPath: summary.coverRelPath, at: time)
        } else {
            await store.thumbnail(assetID: summary.coverAssetID, relPath: summary.coverRelPath)
        }
        guard let thumb = source else { return }
        let rect = summary.coverRect
        // Pad the face box a little; CGImage cropping uses top-left pixels.
        let pad = 0.25
        let x = (rect.origin.x - rect.width * pad) * CGFloat(thumb.width)
        let y = (rect.origin.y - rect.height * pad) * CGFloat(thumb.height)
        let side = max(rect.width * CGFloat(thumb.width), rect.height * CGFloat(thumb.height)) * (1 + 2 * pad)
        let crop = CGRect(x: x, y: y, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: thumb.width, height: thumb.height))
        face = thumb.cropping(to: crop)
    }
}
