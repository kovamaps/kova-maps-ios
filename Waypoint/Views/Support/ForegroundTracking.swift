import SwiftUI
import UIKit

/// Whether the phone's own screen is showing the app. Asked of its windows, not of the app: with
/// CarPlay connected the app stays in the foreground for the car after the phone is locked, and
/// never gets the app-wide background notification.
@MainActor
enum PhoneScreen {
    static var showsApp: Bool { shows(scenes()) }

    /// The app's scenes, the car's included. Something else only in tests.
    static var scenes: () -> [(isWindow: Bool, state: UIScene.ActivationState)] = {
        UIApplication.shared.connectedScenes.map { ($0 is UIWindowScene, $0.activationState) }
    }

    /// The car's scene is not a window scene.
    nonisolated static func shows(_ scenes: [(isWindow: Bool, state: UIScene.ActivationState)]) -> Bool {
        scenes.contains { $0.isWindow && ($0.state == .foregroundActive || $0.state == .foregroundInactive) }
    }
}

extension View {
    /// Keeps `isForeground` true while the app is on the phone's screen. For polling in a sheet: a
    /// trip's location updates keep the app running behind the lock screen, and the scene
    /// notifications reach sheet content that doesn't reliably see `scenePhase` change.
    ///
    /// Start the state from `PhoneScreen.showsApp`: a sheet put up while the app is already in
    /// the background gets no notification of it. Read again on appearing, for a change between
    /// the two.
    func tracksForeground(_ isForeground: Binding<Bool>) -> some View {
        onAppear { isForeground.wrappedValue = PhoneScreen.showsApp }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didEnterBackgroundNotification)) { note in
                if note.object is UIWindowScene { isForeground.wrappedValue = PhoneScreen.showsApp }
            }
            // The scene still reads as in the background while this one is posted.
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willEnterForegroundNotification)) { note in
                if note.object is UIWindowScene { isForeground.wrappedValue = true }
            }
            // For a sheet made between the scene's coming forward and its being active.
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { note in
                if note.object is UIWindowScene { isForeground.wrappedValue = true }
            }
    }
}
