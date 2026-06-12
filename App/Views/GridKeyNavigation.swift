import SwiftUI
import ImageIndexCore

/// Row width estimate for adaptive grids (min cell 160 + 2 spacing), so ↑/↓
/// jump roughly one visual row.
func estimatedGridColumns(for width: CGFloat) -> Int {
    max(1, Int(width / 162))
}

/// Photos-style keyboard control for any stub grid: arrows move the selection
/// ring (←→ linear, ↑↓ by a row), Space/Return open the viewer scoped to this
/// grid's items. The grid grabs focus on appear, on any click inside it, and
/// again when the viewer closes.
struct GridKeyNavigation: ViewModifier {
    let session: LibrarySession
    let items: [AssetStub]
    let columns: Int
    /// Timeline anchors at the bottom (newest), so a fresh arrow press starts
    /// from the last item there; scoped grids start from the first.
    let selectLastWhenEmpty: Bool
    let scrollTo: (Int64) -> Void

    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .simultaneousGesture(TapGesture().onEnded { focused = true })
            .onChange(of: session.timeline.viewerIndex == nil) { _, closed in
                if closed { focused = true }
            }
            .onKeyPress(.leftArrow) { move(-1) }
            .onKeyPress(.rightArrow) { move(1) }
            .onKeyPress(.upArrow) { move(-max(columns, 1)) }
            .onKeyPress(.downArrow) { move(max(columns, 1)) }
            .onKeyPress(.space) { openCurrent() }
            .onKeyPress(.return) { openCurrent() }
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        let timeline = session.timeline
        let currentIndex = timeline.inspectedID.flatMap { id in
            items.firstIndex { $0.id == id }
        }
        let next: Int
        if let currentIndex {
            next = min(max(0, currentIndex + delta), items.count - 1)
        } else {
            next = selectLastWhenEmpty ? items.count - 1 : 0
        }
        let id = items[next].id
        timeline.inspectedID = id
        scrollTo(id)
        return .handled
    }

    private func openCurrent() -> KeyPress.Result {
        guard let id = session.timeline.inspectedID,
              items.contains(where: { $0.id == id })
        else { return .ignored }
        session.timeline.openViewer(stubID: id, in: items)
        return .handled
    }
}
