import SwiftUI
import MapKit
import AppKit
import ImageIndexCore

struct InspectorView: View {
    let session: LibrarySession

    @State private var detail: AssetDetail?
    @State private var thumb: CGImage?

    var body: some View {
        Group {
            if let detail {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let thumb {
                            Image(decorative: thumb, scale: 1)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }

                        Text(detail.fileName)
                            .font(.headline)
                            .textSelection(.enabled)

                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                            if let takenAt = detail.takenAt {
                                row("Taken", takenAt.formatted(date: .abbreviated, time: .shortened)
                                    + (detail.takenFromExif ? "" : " (file date)"))
                            }
                            if let width = detail.width, let height = detail.height {
                                row("Size", "\(width) × \(height) · \(detail.fileSize.formatted(.byteCount(style: .file)))")
                            }
                            if let camera = detail.camera {
                                row("Camera", camera)
                            }
                            if detail.kind == .video, let duration = detail.duration {
                                row("Duration", ThumbCell.timestamp(duration))
                            }
                            if let aesthetic = detail.aesthetic {
                                row("Quality", String(format: "%.2f", aesthetic))
                            }
                        }
                        .font(.callout)

                        if !detail.tags.isEmpty {
                            Text(detail.tags.map(\.label).joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let lat = detail.lat, let lon = detail.lon {
                            VStack(alignment: .leading, spacing: 6) {
                                if let place = detail.place {
                                    Label(place, systemImage: "mappin.and.ellipse")
                                        .font(.callout)
                                }
                                Map(initialPosition: .region(Self.region(lat: lat, lon: lon))) {
                                    Marker(detail.place ?? "Photo", coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
                                }
                                .frame(height: 180)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .id(detail.id)
                            }
                        } else {
                            Label("No location data", systemImage: "mappin.slash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let ocrText = detail.ocrText, !ocrText.isEmpty {
                            DisclosureGroup("Text in photo") {
                                Text(ocrText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .font(.callout)
                        }

                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([
                                session.root.appending(path: detail.relPath)
                            ])
                        }
                        .controlSize(.small)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView {
                    Label("No photo selected", systemImage: "info.circle")
                } description: {
                    Text("Click a photo to see its details.")
                }
            }
        }
        .task(id: session.timeline.inspectedID) {
            await load()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled)
        }
    }

    private static func region(lat: Double, lon: Double) -> MKCoordinateRegion {
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
            span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
        )
    }

    private func load() async {
        guard let id = session.timeline.inspectedID else {
            detail = nil
            thumb = nil
            return
        }
        let db = session.db
        detail = await Task.detached(priority: .userInitiated) {
            try? db.assetDetail(id: id)
        }.value
        if let detail {
            thumb = await session.thumbs.thumbnail(assetID: detail.id, relPath: detail.relPath, kind: detail.kind)
        }
    }
}
