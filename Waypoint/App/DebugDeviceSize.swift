#if DEBUG
import SwiftUI
import UIKit

/// `-WaypointDebugDeviceSize 402x874` lays the whole app out in a window the size of another
/// iPhone (402x874 is iPhone 17) and shrinks it to fit the simulator's screen. The only
/// simulator this runtime offers is iPhone Duo, so this is how ordinary iPhone sizes get looked
/// at before a build goes to a real one. Debug builds only; a release build has none of this.
enum DebugDeviceSize {
    static let size: CGSize? = {
        guard let text = UserDefaults.standard.string(forKey: "WaypointDebugDeviceSize") else { return nil }
        let parts = text.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 200, parts[1] > 300 else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }()

    /// Status bar and home indicator insets of a Dynamic Island iPhone.
    /// `-WaypointDebugTopInsets 20,40` stands in for a phone without the island (iPhone SE's 20pt
    /// status bar), going to the second height 8s after launch, as the taller bar of a call or a
    /// hotspot does.
    static var insets: UIEdgeInsets {
        let tops = UserDefaults.standard.string(forKey: "WaypointDebugTopInsets")?.split(separator: ",").compactMap { Double($0) } ?? []
        let top = (Date().timeIntervalSince(started) > 8 ? tops.last : tops.first) ?? 62
        return UIEdgeInsets(top: top, left: 0, bottom: tops.isEmpty ? 34 : 0, right: 0)
    }
    private static let started = Date()
}

struct DebugDeviceSizeInstaller: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            // UIKit puts the window back to the screen's size whenever it lays the scene out
            // again (presenting a full-screen cover does it), so keep checking.
            timer?.invalidate()
            guard window != nil else { return }
            apply()
            timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        private var timer: Timer?

        private func apply() {
            guard let size = DebugDeviceSize.size, let window, let scene = window.windowScene else { return }
            let screen = scene.coordinateSpace.bounds
            let scale = min(screen.width / size.width, screen.height / size.height, 1)
            let center = CGPoint(x: screen.midX, y: screen.midY)
            let transform = CGAffineTransform(scaleX: scale, y: scale)
            if window.bounds.size != size || window.center != center || window.transform != transform {
                window.transform = .identity
                window.bounds = CGRect(origin: .zero, size: size)
                window.center = center
                window.transform = transform
            }
            guard let root = window.rootViewController else { return }
            // Swap the simulator's own insets for the emulated phone's. The simulator's change
            // as the window moves, so this corrects by whatever is still off on each pass.
            let real = root.view.safeAreaInsets
            let want = DebugDeviceSize.insets
            guard real != want else { return }
            var extra = root.additionalSafeAreaInsets
            extra.top += want.top - real.top
            extra.left += want.left - real.left
            extra.bottom += want.bottom - real.bottom
            extra.right += want.right - real.right
            root.additionalSafeAreaInsets = extra
        }
    }
}
#endif
