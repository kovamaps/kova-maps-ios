import SwiftUI
import UIKit

extension View {
    /// Keeps `isForeground` true while the app is on screen. For polling in a sheet: a trip's
    /// location updates keep the app running behind the lock screen, and the app-wide
    /// notifications reach sheet content that doesn't reliably see `scenePhase` change.
    func tracksForeground(_ isForeground: Binding<Bool>) -> some View {
        onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            isForeground.wrappedValue = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            isForeground.wrappedValue = true
        }
    }
}
