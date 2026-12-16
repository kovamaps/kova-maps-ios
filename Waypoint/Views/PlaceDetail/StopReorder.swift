import SwiftUI
import UIKit

/// Where a dragged stop can land: on the origin row (it becomes the first stop), on another stop
/// (it takes that stop's place), or on the destination row (it becomes the last stop).
enum StopDropTarget: Hashable {
    case first
    case stop(UUID)
    case last
}

/// One change to the stop order, as `Array.move(fromOffsets:toOffset:)` takes it.
struct StopMove: Equatable {
    let from: Int
    let offset: Int

    /// The row under `point`. Stops are checked first, and only the ones still in `ids`, so a
    /// removed stop's stale frame never takes a drop.
    static func target(at point: CGPoint, ids: [UUID], frames: [StopDropTarget: CGRect]) -> StopDropTarget? {
        let candidates = ids.map(StopDropTarget.stop) + [.first, .last]
        return candidates.first { frames[$0]?.contains(point) == true }
    }

    /// Nil when there's nothing to move: an unknown stop, a stop dropped on itself, or a drop that
    /// leaves the order as it was (the first stop onto the origin), so no recalculation follows.
    static func resolve(_ source: UUID, onto target: StopDropTarget, in ids: [UUID]) -> Self? {
        guard let from = ids.firstIndex(of: source) else { return nil }
        let offset: Int
        switch target {
        case .first: offset = 0
        case .last: offset = ids.count
        case .stop(let id):
            guard let to = ids.firstIndex(of: id) else { return nil }
            // `Array.move` takes an insertion offset in the original collection.
            offset = to > from ? to + 1 : to
        }
        guard offset != from, offset != from + 1 else { return nil }
        return Self(from: from, offset: offset)
    }

    static func up(_ source: UUID, in ids: [UUID]) -> Self? {
        guard let index = ids.firstIndex(of: source), index > 0 else { return nil }
        return resolve(source, onto: .stop(ids[index - 1]), in: ids)
    }

    static func down(_ source: UUID, in ids: [UUID]) -> Self? {
        guard let index = ids.firstIndex(of: source), index + 1 < ids.count else { return nil }
        return resolve(source, onto: .stop(ids[index + 1]), in: ids)
    }

    func apply(_ move: (IndexSet, Int) -> Void) {
        move(IndexSet(integer: from), offset)
    }
}

/// The origin row, the trip's stops and the destination row. A stop is dragged by its grip onto
/// any of them; Move Up and Move Down are in each stop's context menu and its VoiceOver actions.
struct StopRows<Item: Identifiable, First: View, Last: View, Row: View>: View where Item.ID == UUID {
    let items: [Item]
    let title: (Item) -> String
    let move: (IndexSet, Int) -> Void
    let first: First
    let last: Last
    let row: (Item, StopGrip?) -> Row

    init(
        items: [Item],
        title: @escaping (Item) -> String,
        move: @escaping (IndexSet, Int) -> Void,
        @ViewBuilder first: () -> First,
        @ViewBuilder last: () -> Last,
        @ViewBuilder row: @escaping (Item, StopGrip?) -> Row
    ) {
        self.items = items
        self.title = title
        self.move = move
        self.first = first()
        self.last = last()
        self.row = row
    }

    @Namespace private var space
    @Environment(\.stopGripRegion) private var region
    @State private var frames: [StopDropTarget: CGRect] = [:]
    /// Each grip's touch area, in this list's space.
    @State private var gripFrames: [UUID: CGRect] = [:]
    /// Where this list sits in the inline card's content, whose pull reports the finger there.
    @State private var origin: CGPoint = .zero
    @State private var regionOwner = UUID()
    /// The stop being dragged and the finger, in this list's coordinate space. Nothing in the
    /// model changes until the finger lifts.
    @State private var drag: (source: UUID, location: CGPoint)?
    private var ids: [UUID] { items.map(\.id) }

    /// The row a drop at the finger would land on, only when it would change the order.
    private var hovered: StopDropTarget? {
        guard let drag, let target = StopMove.target(at: drag.location, ids: ids, frames: frames),
              StopMove.resolve(drag.source, onto: target, in: ids) != nil else { return nil }
        return target
    }

    private func commit(_ change: StopMove?) {
        change?.apply(move)
    }

    var body: some View {
        let hovered = hovered
        VStack(spacing: 0) {
            measured(first, as: .first, hovered: hovered)
            ForEach(items) { item in
                Divider().padding(.leading, 44)
                measured(row(item, grip(for: item)), as: .stop(item.id), hovered: hovered)
                    .opacity(drag?.source == item.id ? 0.55 : 1)
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 12))
                    .contextMenu {
                        if items.count > 1 {
                            Button("Move Up", systemImage: "arrow.up") { commit(StopMove.up(item.id, in: ids)) }
                                .disabled(StopMove.up(item.id, in: ids) == nil)
                            Button("Move Down", systemImage: "arrow.down") { commit(StopMove.down(item.id, in: ids)) }
                                .disabled(StopMove.down(item.id, in: ids) == nil)
                        }
                    }
            }
            Divider().padding(.leading, 44)
            measured(last, as: .last, hovered: hovered)
        }
        .coordinateSpace(.named(space))
        .onGeometryChange(for: CGPoint.self) {
            $0.frame(in: .named(RouteSwipeRegion.coordinateSpace)).origin
        } action: { origin = $0 }
        .onAppear(perform: claimRegion)
        .onDisappear { region?.release(owner: regionOwner) }
        .onChange(of: ids) { _, current in
            frames = frames.filter { key, _ in
                if case .stop(let id) = key { return current.contains(id) }
                return true
            }
            gripFrames = gripFrames.filter { current.contains($0.key) }
            // The dragged stop removed under the finger: nothing left to drop.
            if let drag, !current.contains(drag.source) { self.drag = nil }
            claimRegion()
        }
    }

    /// Hands the inline card a way to find a grip under a pull and to drive its drag, since the
    /// card's own pull takes every touch below full height. Points arrive in the card's space.
    private func claimRegion() {
        guard let region, items.count > 1 else {
            region?.release(owner: regionOwner)
            return
        }
        let ids = ids
        func local(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - origin.x, y: point.y - origin.y) }
        region.claim(owner: regionOwner, handler: StopGripRegion.Handler(
            grip: { point in
                let point = local(point)
                return ids.first { gripFrames[$0]?.contains(point) == true }
            },
            drag: { id, point in drag = (id, local(point)) },
            drop: { id, point in finish(id, at: point.map(local)) }
        ))
    }

    /// The finger lifted at `location` (nil: the drag was cancelled).
    private func finish(_ id: UUID, at location: CGPoint?) {
        drag = nil
        guard let location, let target = StopMove.target(at: location, ids: ids, frames: frames) else { return }
        commit(StopMove.resolve(id, onto: target, in: ids))
    }

    private func measured(_ content: some View, as target: StopDropTarget, hovered: StopDropTarget?) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { [space] proxy in
                proxy.frame(in: .named(space))
            } action: { frames[target] = $0 }
            .background {
                if hovered == target {
                    RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.18))
                }
            }
    }

    private func grip(for item: Item) -> StopGrip? {
        guard items.count > 1 else { return nil }
        let id = item.id
        return StopGrip(
            title: title(item),
            up: StopMove.up(id, in: ids).map { change in { commit(change) } },
            down: StopMove.down(id, in: ids).map { change in { commit(change) } },
            drag: StopDragRecognizer(
                space: .named(space),
                began: { Haptics.tap() },
                changed: { drag = (id, $0) },
                ended: { finish(id, at: $0) }
            ),
            measured: { gripFrames[id] = $0 }
        )
    }
}

/// A stop's grip: a plain handle that only drags. Its VoiceOver actions move the stop one place.
struct StopGrip: View {
    let title: String
    let up: (() -> Void)?
    let down: (() -> Void)?
    fileprivate let drag: StopDragRecognizer
    /// The grip's touch area, in the list's space.
    fileprivate let measured: (CGRect) -> Void

    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(width: 36, height: 28)
            // A bigger target than the glyph, without making the row any taller.
            .contentShape(Rectangle().inset(by: -8))
            .onGeometryChange(for: CGRect.self) { [space = drag.space] in
                $0.frame(in: space).insetBy(dx: -8, dy: -8)
            } action: { measured($0) }
            .gesture(drag)
            .accessibilityElement()
            .accessibilityLabel("Reorder \(title)")
            .accessibilityActions {
                if let up { Button("Move Up", action: up) }
                if let down { Button("Move Down", action: down) }
            }
    }
}

/// The stop grips in the closed iPhone Duo's inline card. Below full height that card's pull is a
/// high-priority gesture over everything in it, so a grip's own pan never gets the touch; the card
/// asks this whether a pull began on a grip and, when it did, drives the stop instead of moving.
/// Not observed: the list writes it, and only a pull reads it.
@MainActor
final class StopGripRegion {
    struct Handler {
        /// The stop whose grip is under a point in the card's content.
        let grip: (CGPoint) -> UUID?
        let drag: (UUID, CGPoint) -> Void
        /// The finger lifted there, or nil when the pull was cancelled.
        let drop: (UUID, CGPoint?) -> Void
    }

    private var owner: UUID?
    private var handler: Handler?
    /// The pull being handled: where it began, and the grip it began on (nil: not a grip's).
    private var pull: (start: CGPoint, source: UUID?)?

    func claim(owner: UUID, handler: Handler) {
        self.owner = owner
        self.handler = handler
    }

    func release(owner: UUID) {
        guard self.owner == owner else { return }
        cancel()
        self.owner = nil
        handler = nil
    }

    private func source(forPullFrom start: CGPoint) -> UUID? {
        if let pull, pull.start == start { return pull.source }
        let source = handler?.grip(start)
        pull = (start, source)
        if source != nil { Haptics.tap() }
        return source
    }

    /// A pull that began at `start` is now at `location`. True when it belongs to a grip, and the
    /// card should stay where it is.
    func pullChanged(start: CGPoint, location: CGPoint) -> Bool {
        guard let source = source(forPullFrom: start) else { return false }
        handler?.drag(source, location)
        return true
    }

    /// The pull ended at `location`. True when it was a grip's, which drops the stop there.
    func pullEnded(start: CGPoint, location: CGPoint) -> Bool {
        defer { pull = nil }
        guard let source = source(forPullFrom: start) else { return false }
        handler?.drop(source, location)
        return true
    }

    /// The pull stopped without ending (the card's gesture was cancelled).
    func cancel() {
        if let source = pull?.source { handler?.drop(source, nil) }
        pull = nil
    }
}

private struct StopGripRegionKey: EnvironmentKey {
    static let defaultValue: StopGripRegion? = nil
}

extension EnvironmentValues {
    var stopGripRegion: StopGripRegion? {
        get { self[StopGripRegionKey.self] }
        set { self[StopGripRegionKey.self] = newValue }
    }
}

/// A UIKit pan, not a SwiftUI drag, so the sheet's own pan (and the card's scroll view, at full
/// height) can be made to wait for it: a drag that starts on a grip moves the stop and never the
/// sheet, while a drag anywhere else still resizes the sheet. Near the top or bottom of a
/// scrolling card it scrolls the card along.
fileprivate struct StopDragRecognizer: UIGestureRecognizerRepresentable {
    let space: NamedCoordinateSpace
    let began: () -> Void
    let changed: (CGPoint) -> Void
    /// The finger where it lifted, or nil when the drag was cancelled.
    let ended: (CGPoint?) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> AutoScroller { AutoScroller() }

    func makeUIGestureRecognizer(context: Context) -> GripPanRecognizer {
        GripPanRecognizer()
    }

    func handleUIGestureRecognizerAction(_ recognizer: GripPanRecognizer, context: Context) {
        let scroller = context.coordinator
        switch recognizer.state {
        case .began:
            began()
            scroller.start(recognizer) { [changed] shift in
                scroller.location.y += shift
                changed(scroller.location)
            }
            scroller.location = context.converter.location(in: space)
            changed(scroller.location)
        case .changed:
            scroller.location = context.converter.location(in: space)
            changed(scroller.location)
        case .ended:
            scroller.stop()
            ended(context.converter.location(in: space))
        default:
            scroller.stop()
            ended(nil)
        }
    }
}

/// Begins the moment it moves, and holds every other pan on the same touch (the sheet's, the
/// card's scroll view's) until it fails, so a grip drag is never taken over.
fileprivate final class GripPanRecognizer: UIPanGestureRecognizer {
    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer || super.shouldBeRequiredToFail(by: other)
    }
}

/// Scrolls the card's scroll view while the finger rests near its top or bottom edge, and
/// reports how far, so the drop point keeps tracking the row under the finger.
@MainActor
fileprivate final class AutoScroller: NSObject {
    var location: CGPoint = .zero
    private weak var recognizer: UIGestureRecognizer?
    private weak var scrollView: UIScrollView?
    private var link: CADisplayLink?
    private var scrolled: ((CGFloat) -> Void)?

    private static let edge: CGFloat = 56
    private static let fastest: CGFloat = 700

    func start(_ recognizer: UIGestureRecognizer, scrolled: @escaping (CGFloat) -> Void) {
        stop()
        guard let view = recognizer.view else { return }
        let hit = view.hitTest(recognizer.location(in: view), with: nil) ?? view
        // The nearest scroll view that scrolls vertically; none at the resting height.
        guard let scrollView = sequence(first: hit, next: \.superview)
            .compactMap({ $0 as? UIScrollView })
            .first(where: { $0.isScrollEnabled && $0.contentSize.height > $0.bounds.height - $0.adjustedContentInset.top - $0.adjustedContentInset.bottom })
        else { return }
        self.recognizer = recognizer
        self.scrollView = scrollView
        self.scrolled = scrolled
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        scrolled = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let scrollView, let recognizer, let scrolled else { return stop() }
        let insets = scrollView.adjustedContentInset
        let y = recognizer.location(in: scrollView).y - scrollView.contentOffset.y
        let top = insets.top + Self.edge
        let bottom = scrollView.bounds.height - insets.bottom - Self.edge
        let depth = y < top ? y - top : y > bottom ? y - bottom : 0
        guard depth != 0 else { return }
        let speed = max(-1, min(1, depth / Self.edge)) * Self.fastest
        let lowest = -insets.top
        let highest = max(lowest, scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
        let current = scrollView.contentOffset.y
        let next = max(lowest, min(highest, current + speed * CGFloat(link.targetTimestamp - link.timestamp)))
        guard next != current else { return }
        scrollView.contentOffset.y = next
        scrolled(next - current)
    }
}
