import SwiftUI
import AppKit
import AVKit
import ImageIndexCore

struct ViewerOverlay: View {
    let session: LibrarySession
    @Binding var showInspector: Bool

    @State private var image: CGImage?
    @State private var player: AVPlayer?
    @State private var keyMonitor: Any?
    @FocusState private var focused: Bool

    private var stub: AssetStub? { session.timeline.viewerStub }

    var body: some View {
        ZStack {
            Color.black.opacity(0.96).ignoresSafeArea()

            HStack(spacing: 0) {
                mediaArea
                if showInspector {
                    Divider()
                    InspectorView(session: session)
                        .frame(width: 300)
                        .background(.regularMaterial)
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear {
            focused = true
            installKeyMonitor()
        }
        .onExitCommand {
            session.timeline.closeViewer()
        }
        .onDisappear {
            player?.pause()
            removeKeyMonitor()
        }
        .task(id: stub?.id) {
            await loadMedia()
        }
    }

    /// Focus-based key handling breaks whenever AVPlayerView (or the docked
    /// inspector) grabs first responder — a window-level monitor handles
    /// Esc/←/→ no matter what has focus while the viewer is up.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                switch event.keyCode {
                case 53: // esc
                    session.timeline.closeViewer()
                    return true
                case 123: // ←
                    session.timeline.step(-1)
                    return true
                case 124: // →
                    session.timeline.step(1)
                    return true
                default:
                    return false
                }
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    private var mediaArea: some View {
        ZStack {
            if let stub, stub.kind == .video {
                if let player {
                    PlayerContainerView(player: player)
                        .padding(24)
                } else {
                    ProgressView().controlSize(.large)
                }
            } else if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(24)
            } else {
                ProgressView().controlSize(.large)
            }

            VStack {
                HStack {
                    Button {
                        player?.pause()
                        session.timeline.closeViewer()
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.title)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.8))

                    Spacer()

                    if let stub {
                        Text(stub.relPath)
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    Button {
                        withAnimation(.snappy(duration: 0.25)) {
                            showInspector.toggle()
                        }
                    } label: {
                        Image(systemName: showInspector ? "info.circle.fill" : "info.circle").font(.title)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.white.opacity(0.8))
                }
                .padding()

                Spacer()

                HStack {
                    Button { session.timeline.step(-1) } label: {
                        Image(systemName: "chevron.left.circle.fill").font(.largeTitle)
                    }
                    Spacer()
                    Button { session.timeline.step(1) } label: {
                        Image(systemName: "chevron.right.circle.fill").font(.largeTitle)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(0.6))
                .padding(.horizontal, 16)

                Spacer()
            }
        }
    }

    private func loadMedia() async {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        image = nil
        guard let stub else { return }
        switch stub.kind {
        case .video:
            // Cloud sessions stream off a presigned URL; local plays the file.
            if let url = await session.viewerVideoURL(for: stub) {
                let opened = AVPlayer(url: url)
                if let time = session.searchModel.results?.first(where: { $0.id == stub.id })?.time {
                    await opened.seek(
                        to: CMTime(seconds: time, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
                player = opened
            }
        case .photo:
            // Cloud sessions download the original once into the cache;
            // until (or unless) that succeeds, the 512px thumb fills in.
            if let url = await session.viewerPhotoURL(for: stub) {
                image = await Task.detached(priority: .userInitiated) {
                    ImageDecoder.downsampled(at: url, maxPixel: 4096)
                }.value
            }
            if image == nil {
                image = await session.thumbs.thumbnail(assetID: stub.id, relPath: stub.relPath, kind: stub.kind)
            }
        }
    }
}

/// AppKit AVPlayerView: SwiftUI's VideoPlayer is unreliable on macOS inside
/// animated overlay hierarchies.
private struct PlayerContainerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
