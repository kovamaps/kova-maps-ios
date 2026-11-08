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
    @State private var trailingInset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onChange(of: Self.inset(in: proxy, applied: trailingInset), initial: true) { _, inset in
                            if abs(inset - trailingInset) > 0.5 { trailingInset = inset }
                        }
                }
            }
            .padding(.trailing, trailingInset)
    }

    /// How far the content would overlap the reserved region if it had no padding. Adding the
    /// padding already applied makes the answer independent of our own shift, which is what
    /// kept the old version re-measuring itself forever at full height.
    private static func inset(in proxy: GeometryProxy, applied: CGFloat) -> CGFloat {
        guard #available(iOS 27.1, *) else { return 0 }
        // Regions come back in the proxy's own space, as the original check assumed.
        let unpaddedMaxX = proxy.size.width + applied
        let bounds = CGRect(x: 0, y: 0, width: unpaddedMaxX, height: proxy.size.height)
        return proxy.reservedRegions(kind: .occlusion)
            .filter { $0.frame.intersects(bounds) }
            .map { max(0, unpaddedMaxX - $0.frame.minX) + 8 }
            .max() ?? 0
    }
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
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                if let root = window.rootViewController { visit(root, horizontal: horizontal) }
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

    @available(iOS 27.1, *)
    private static func replaceGetter(on cls: UIViewController.Type) {
        let id = ObjectIdentifier(cls)
        guard !replacedClasses.contains(id) else { return }
        replacedClasses.insert(id)
        let selector = #selector(getter: UIViewController.preferredVerticalBarBehavior)
        let block: @convention(block) (UIViewController) -> UIVerticalBarBehavior = { _ in
            DuoStatusBar.isHorizontal ? .disabled : .automatic
        }
        let implementation = imp_implementationWithBlock(block)
        if let method = class_getInstanceMethod(cls, selector) {
            class_replaceMethod(cls, selector, implementation, method_getTypeEncoding(method))
        }
    }

    /// Replaces UIViewController's base answer. Subclasses that override it (none of ours do)
    /// keep their own.
    @available(iOS 27.1, *)
    private static func install() {
        guard !installed else { return }
        installed = true
        let selector = #selector(getter: UIViewController.preferredVerticalBarBehavior)
        let block: @convention(block) (UIViewController) -> UIVerticalBarBehavior = { _ in
            DuoStatusBar.isHorizontal ? .disabled : .automatic
        }
        let implementation = imp_implementationWithBlock(block)
        if let method = class_getInstanceMethod(UIViewController.self, selector) {
            method_setImplementation(method, implementation)
        }
        replacedClasses.insert(ObjectIdentifier(UIViewController.self))
    }
}
