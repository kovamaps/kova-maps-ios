import SwiftUI
import WatchConnectivity

@main
struct KovaWatchApp: App {
    @StateObject private var receiver = GuidanceReceiver()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            TimelineView(.periodic(from: .now, by: 2)) { tick in
                GuidanceView(display: receiver.inbox.display(at: tick.date, connected: receiver.connected))
                    .privacySensitive()
            }
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { receiver.refresh() }
            }
        }
    }
}

@MainActor
private final class GuidanceReceiver: NSObject, ObservableObject, WCSessionDelegate {
    @Published var inbox = WatchGuidance.Inbox()
    @Published var connected = false

    override init() {
        super.init()
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func refresh() {
        let session = WCSession.default
        connected = session.activationState == .activated && session.isReachable
        if session.activationState == .activated,
           let data = session.receivedApplicationContext[WatchGuidance.key] as? Data {
            inbox.receive(data)
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState,
                             error: Error?) {
        Task { @MainActor in refresh() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in refresh() }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        guard let data = context[WatchGuidance.key] as? Data else { return }
        accept(data)
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data) {
        accept(messageData)
    }

    private nonisolated func accept(_ data: Data) {
        Task { @MainActor in
            let previous = inbox.latest?.sent
            inbox.receive(data)
            // A delivered context proves contact even when interactive messaging
            // is unavailable. Cached context reads never renew connectivity.
            if let sent = inbox.latest?.sent, sent != previous,
               WCSession.default.activationState == .activated,
               (-5..<45).contains(Date().timeIntervalSince(sent)) {
                connected = true
            }
        }
    }
}
