import OSLog
import SwiftUI

extension View {
    /// On iPhone Duo's closed screen iOS stacks the clock and status icons in a vertical rail
    /// down the right edge, which eats the corner every card wants for its buttons. Apps can
    /// ask for the ordinary horizontal bar instead (TikTok does, for its full-screen feed); the
    /// sheet and the search page do the same, so their corners are theirs again.
    @ViewBuilder
    func horizontalStatusBarOnDuo(_ enabled: Bool) -> some View {
        if #available(iOS 27.1, *) {
            toolbarVerticalBehavior(enabled ? .disabled : .automatic)
        } else {
            self
        }
    }

    /// Lets a photo run edge to edge across a card whose content is inset for iPhone Duo's
    /// status-bar column. The safe area reserves that whole right edge though the status bar
    /// only sits in the top corner, so a card that honours it everywhere framed its photos with
    /// a dead strip; with photos bleeding through it, the inset reads as margin around text.
    func bleedsThroughHorizontalSafeArea() -> some View {
        modifier(BleedsThroughHorizontalSafeArea())
    }

    /// Pads the trailing edge just enough to clear any reserved region this view overlaps, and
    /// not at all when it doesn't. For controls that must never sit under the clock.
    func clearsReservedRegions() -> some View {
        modifier(ClearsReservedRegions())
    }

    /// The same, switched on and off without changing the view's identity.
    @ViewBuilder
    func clearsReservedRegions(_ enabled: Bool) -> some View {
        modifier(ClearsReservedRegions(isEnabled: enabled))
    }
}

/// The card's own safe-area insets, measured once at its root and handed down, so a bled section
/// never measures itself. The first version did: it padded by its measured insets, which moved
/// its frame into the reserved column, which changed the insets it measured, which changed the
/// padding. On iPhone Duo's closed screen that loop never settled and the main thread spun in
/// layout until the app was killed.
private struct HorizontalSafeAreaInsetsKey: EnvironmentKey {
    static let defaultValue = EdgeInsets()
}

extension EnvironmentValues {
    var horizontalSafeAreaInsets: EdgeInsets {
        get { self[HorizontalSafeAreaInsetsKey.self] }
        set { self[HorizontalSafeAreaInsetsKey.self] = newValue }
    }
}

extension View {
    /// Put this on the container (a card's scroll view) whose sections bleed; its frame is not
    /// moved by what its children do, so the measurement is stable.
    func measuresHorizontalSafeArea() -> some View {
        modifier(MeasuresHorizontalSafeArea())
    }
}

private struct MeasuresHorizontalSafeArea: ViewModifier {
    @State private var insets = EdgeInsets()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { new in
                if abs(new.leading - insets.leading) > 0.5 || abs(new.trailing - insets.trailing) > 0.5 {
                    insets = new
                }
            }
            .environment(\.horizontalSafeAreaInsets, insets)
    }
}

private struct BleedsThroughHorizontalSafeArea: ViewModifier {
    @Environment(\.horizontalSafeAreaInsets) private var insets

    func body(content: Content) -> some View {
        // Ignoring the safe area inside the bled frame keeps the row's own children (a row of
        // stretching buttons, a card's background) from re-insetting for the same column.
        content
            .ignoresSafeArea(.container, edges: .horizontal)
            .padding(.leading, -insets.leading)
            .padding(.trailing, -insets.trailing)
    }
}

private struct ClearsReservedRegions: ViewModifier {
    var isEnabled = true
    @State private var trailingInset: CGFloat = 0
    @Environment(\.scenePhase) private var scenePhase

    /// Before iOS 27.1 there are no reserved regions to ask about, and off screen nobody sees the
    /// answer: either way nothing wakes up to look.
    private var looks: Bool {
        guard #available(iOS 27.1, *) else { return false }
        return scenePhase != .background
    }

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        // Query UIKit's reserved regions outside SwiftUI's layout pass. During a
                        // rail transition the query can ask SwiftUI for the frame being laid out,
                        // and doing that in an onChange value re-enters layout.
                        // Started afresh when the width changes (a fold or rotation), so a new
                        // layout is read at the fast rate straight away. Not on the height: a
                        // card growing as it loads restarted the loop and its debounce each time.
                        .task(id: [isEnabled ? 1 : 0, looks ? 1 : 0, proxy.size.width]) {
                            guard isEnabled else {
                                trailingInset = 0
                                return
                            }
                            // Back on screen this starts again, at the fast rate.
                            guard looks else { return }
                            var smallerReadings = 0
                            var emptyReadings = 0
                            await Task.yield()
                            while !Task.isCancelled {
                                // Every iPhone but the Duo has no reserved regions over this
                                // view: after a few readings in a row find none, ask every two
                                // seconds instead of every second. Not never: the Duo's rail can
                                // come back over the view without the window changing size.
                                // (Any region over the view gives an inset of at least 8.)
                                let inset = Self.inset(in: proxy, applied: trailingInset)
                                if inset > 0 { emptyReadings = 0 } else { emptyReadings += 1 }
                                if inset > trailingInset + 0.5 {
                                    smallerReadings = 0
                                    trailingInset = inset
                                } else if inset < trailingInset - 0.5 {
                                    smallerReadings += 1
                                    if smallerReadings >= 3 { smallerReadings = 0; trailingInset = inset }
                                } else {
                                    smallerReadings = 0
                                }
                                try? await Task.sleep(for: .seconds(emptyReadings >= 3 && trailingInset == 0 ? 2 : 1))
                            }
                        }
                }
            }
            .padding(.trailing, isEnabled ? trailingInset : 0)
    }

    /// How far the content would overlap the reserved region if it had no padding. Adding the
    /// padding already applied makes the answer independent of our own shift, which is what
    /// kept the old version re-measuring itself forever at full height.
    private static func inset(in proxy: GeometryProxy, applied: CGFloat) -> CGFloat {
        guard #available(iOS 27.1, *) else { return 0 }
        // Regions come back in the proxy's own space, as the original check assumed.
        let unpaddedMaxX = proxy.size.width + applied
        let bounds = CGRect(x: 0, y: 0, width: unpaddedMaxX, height: proxy.size.height)
        let inset = proxy.reservedRegions(kind: .occlusion)
            .filter { $0.frame.intersects(bounds) }
            .map { max(0, unpaddedMaxX - $0.frame.minX) + 8 }
            .max() ?? 0
        // Never more than the rail is wide. A view whose width the padding can't shrink (a
        // fixed-size row) would otherwise measure a little wider every pass and the main
        // thread would spin in layout until the watchdog killed the app.
        return min(inset, Self.maximumInset)
    }

    /// Wide enough to step left of the horizontal bar's clock pill at full height (about
    /// 180pt on the closed Duo), and still a hard stop for the growth loop above.
    private static let maximumInset: CGFloat = 240
}

/// iOS 27.1 lets an app ask for the ordinary horizontal status bar instead of iPhone Duo's
/// vertical rail. UIKit reads the answer from the window's root view controller (and from a
/// presented sheet's), so the app-wide switch lives here and is flipped from the map screen:
/// horizontal while a card rests over the map (the rail was covering the map buttons), back
/// to the rail when the card is pulled to full height or nothing is up.
@MainActor
enum DuoStatusBar {
    private(set) static var isHorizontal = false
    private static var installed = false

    static func set(horizontal: Bool) {
        guard #available(iOS 27.1, *) else { return }
        install()
        guard isHorizontal != horizontal else { return }
        isHorizontal = horizontal
        reassert()
    }

    /// Asks UIKit to re-read every controller's answer. Folding or unfolding the phone resets
    /// the bar to the rail without asking the app again, so the map screen calls this on each
    /// window-size change; it is deferred off the layout pass that reports the change.
    static func reassert() {
        guard #available(iOS 27.1, *) else { return }
        install()
        // Twice: once the layout pass is over, and again after the fold's window transition,
        // which otherwise lands after the first request and puts the rail back.
        // One pair at a time: a fold reports its width, its inset and the app coming forward
        // one after another, and each used to walk every controller twice. The newest request
        // replaces the one waiting, so the last walk still comes 600 ms after the last of them.
        pendingReassert?.cancel()
        pendingReassert = Task { @MainActor in
            guard !Task.isCancelled else { return }
            visitAll()
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            visitAll()
        }
    }

    private static var pendingReassert: Task<Void, Never>?

    @available(iOS 27.1, *)
    private static func visitAll() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                if let root = window.rootViewController { visit(root, horizontal: isHorizontal) }
            }
        }
    }

    /// UIKit defers each controller's answer to its `childForPreferredVerticalBarBehavior`
    /// (a tab bar's selected tab, a navigation stack's top), and a sheet is presented from
    /// somewhere down that chain, so every controller in the tree gets the replacement and
    /// the update.
    @available(iOS 27.1, *)
    private static func visit(_ controller: UIViewController, horizontal: Bool) {
        replaceGetter(on: type(of: controller))
        controller.setNeedsUpdateOfVerticalBarConfiguration()
        for child in controller.children { visit(child, horizontal: horizontal) }
        if let presented = controller.presentedViewController, presented.presentingViewController === controller {
            visit(presented, horizontal: horizontal)
        }
    }

    @available(iOS 27.1, *)
    private static var replacedClasses: Set<ObjectIdentifier> = []

    /// Replaces a class's getter with one that answers "horizontal" while the map asks for it
    /// and otherwise defers to what the class answered before — so SwiftUI's own
    /// `toolbarVerticalBehavior` on the Discover and You tabs keeps working when the map
    /// itself wants the rail. The first version answered for every class outright, which
    /// silently overrode those pages.
    @available(iOS 27.1, *)
    private static func replaceGetter(on cls: UIViewController.Type) {
        let id = ObjectIdentifier(cls)
        guard !replacedClasses.contains(id) else { return }
        replacedClasses.insert(id)
        let selector = #selector(getter: UIViewController.preferredVerticalBarBehavior)
        guard let method = class_getInstanceMethod(cls, selector) else { return }
        let original = method_getImplementation(method)
        typealias Getter = @convention(c) (UIViewController, Selector) -> UIVerticalBarBehavior
        let block: @convention(block) (UIViewController) -> UIVerticalBarBehavior = { controller in
            if DuoStatusBar.isHorizontal { return .disabled }
            return unsafeBitCast(original, to: Getter.self)(controller, selector)
        }
        class_replaceMethod(cls, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    }

    @available(iOS 27.1, *)
    private static func install() {
        guard !installed else { return }
        installed = true
        replaceGetter(on: UIViewController.self)
    }
}

extension View {
    /// Keeps lists and forms at a readable line length on a wide window (iPhone Duo open, in
    /// landscape), the way Settings on iPad centres its column. Ordinary iPhones are left alone.
    /// Put it on the `NavigationStack`: the margin reaches every list pushed inside it.
    func readableListWidth() -> some View {
        modifier(ReadableListWidth())
    }
}

/// Widest a list's rows run before the rest of the window becomes margin.
let readableListMaxWidth: CGFloat = 640

/// The side margin that centres a `readableListMaxWidth` column in a window of `size`, or nil
/// when the window should keep the system's own margins.
func readableListMargin(for size: CGSize) -> CGFloat? {
    // Only the unfolded Duo on its side (951x669, about 1.4:1) is wide *and* nearly square.
    // An ordinary iPhone in landscape (Pro Max 956x440, about 2.2:1) is as wide but short,
    // and keeps the system margins as every iPhone app does. 700pt leaves the open Duo in
    // portrait (669pt) on the system margins too.
    guard size.width > 700, size.height > 0, size.width / size.height < 1.7 else { return nil }
    return ((size.width - readableListMaxWidth) / 2).rounded()
}

private struct ReadableListWidth: ViewModifier {
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        // One modifier whatever the size, so crossing the cutoff (a rotation) keeps the
        // list's identity, scroll position and state. Safe-area padding of 0 changes nothing,
        // and the list keeps its own row margins inside the column.
        content
            .safeAreaPadding(.horizontal, readableListMargin(for: size) ?? 0)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }
}

/// Whether a window is wide enough for a card or page to sit beside the map rather than over it.
enum WideLayout {
    /// The window's whole width, whatever the status rail or a notch takes from it. The answer
    /// decides whether the map asks for iPhone Duo's rail, and the rail takes 84pt of the safe
    /// width: closed and on its side the Duo measured 678pt without it (wide, so ask for the
    /// rail) and 594pt with it (narrow, so ask for the horizontal bar), and the app froze going
    /// back and forth between the two (#187).
    static func windowWidth(contentWidth: CGFloat, safeAreaInsets: EdgeInsets) -> CGFloat {
        contentWidth + safeAreaInsets.leading + safeAreaInsets.trailing
    }

    static func isWide(windowWidth: CGFloat) -> Bool { windowWidth >= 600 }
}

/// Reads how far down iPhone Duo's status column reaches, for buttons that stand under it. iOS
/// reports the room it keeps for the column, margin included, and it changes as a location arrow
/// or a recording dot comes and goes, with no change of the window or its safe area to go by.
struct StatusColumnReader: View {
    @Binding var column: Reading?
    @Environment(\.scenePhase) private var scenePhase

    /// The column's foot, and the window it was read in.
    struct Reading: Equatable {
        let window: CGSize
        let bottom: CGFloat
    }

    private struct Watch: Equatable {
        let size: CGSize
        let isActive: Bool
    }

    var body: some View {
        // Over the whole window: iOS reports only the regions that overlap the view asking.
        GeometryReader { proxy in
            Color.clear
                // Asked outside the layout pass, as in `ClearsReservedRegions`.
                .task(id: Watch(size: proxy.size, isActive: scenePhase != .background)) {
                    guard #available(iOS 27.1, *), scenePhase != .background else { return }
                    await Task.yield()
                    while !Task.isCancelled {
                        let read = Self.columnBottom(proxy.reservedRegions(kind: .occlusion).map(\.frame), window: proxy.size)
                        // iOS lays the column out as a bar while a tall card is up. The last
                        // reading stands until the window changes shape, so the buttons come
                        // back below where the column will be rather than jump down after it.
                        let next = Self.reading(read, window: proxy.size, last: column)
                        if next != column { column = next }
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The bottom of the region that runs down from the window's top trailing corner. The camera
    /// alone, a column at the foot of the window (the phone turned over) and a horizontal bar
    /// aren't one.
    static func columnBottom(_ regions: [CGRect], window: CGSize) -> CGFloat? {
        regions.filter { $0.maxX >= window.width - 1 && $0.minX > window.width / 2 && $0.minY <= 1 && $0.height > $0.width }
            .map(\.maxY).max()
    }

    static func reading(_ bottom: CGFloat?, window: CGSize, last: Reading?) -> Reading? {
        if let bottom { return Reading(window: window, bottom: bottom) }
        return last?.window == window ? last : nil
    }

    /// Never above `least`, nor so far down that a wrong reading pushes the buttons off the map.
    static func buttonsTop(measured: CGFloat?, least: CGFloat) -> CGFloat {
        min(max(measured ?? least, least), least + 120)
    }
}
