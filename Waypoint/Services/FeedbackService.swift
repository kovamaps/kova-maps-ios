import CoreLocation
import Foundation
import Observation
import OSLog
import UIKit

/// Where reports go. `SupabaseBackend` is the real one; tests pass a fake.
protocol FeedbackSending: Sendable {
    var isConfigured: Bool { get }
    func sendFeedback(_ report: FeedbackReport) async throws
}

/// Reports that couldn't be sent yet, one JSON file each so a corrupt file costs one report and
/// not the whole queue. Lives in Application Support (not Caches) because the system must not
/// evict something the user was told would be sent later.
struct FeedbackQueue: Sendable {
    /// After this many failed sends a report is dropped rather than retried forever (for example
    /// one the server keeps rejecting as invalid).
    static let maxAttempts = 8
    static let maxQueued = 20

    let directory: URL

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = base.appendingPathComponent("FeedbackQueue", isDirectory: true)
        }
    }

    private func url(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    func enqueue(_ report: FeedbackReport) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(report)
        try data.write(to: url(for: report.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // Oldest go first if someone queues a pile of reports offline.
        let all = pending()
        if all.count > Self.maxQueued {
            for old in all.prefix(all.count - Self.maxQueued) { remove(old.id) }
        }
    }

    /// Oldest first.
    func pending() -> [FeedbackReport] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file),
                      let report = try? JSONDecoder().decode(FeedbackReport.self, from: data)
                else {
                    try? FileManager.default.removeItem(at: file)
                    return nil
                }
                return report
            }
            .sorted { $0.createdAt < $1.createdAt }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    /// Sends everything queued. Sent reports are removed; failures bump their attempt count and
    /// stay, until `maxAttempts`. Returns how many were sent.
    @discardableResult
    func flush(using sender: some FeedbackSending) async -> Int {
        guard sender.isConfigured else { return 0 }
        var sent = 0
        for var report in pending() {
            do {
                try await sender.sendFeedback(report)
                remove(report.id)
                sent += 1
            } catch {
                report.attempts += 1
                if report.attempts >= Self.maxAttempts {
                    remove(report.id)
                } else {
                    try? enqueue(report)
                }
            }
        }
        return sent
    }
}

/// Sends feedback, queues it when that fails, and enforces a client-side cool-down.
@Observable
@MainActor
final class FeedbackService {
    static let shared = FeedbackService()

    static let minimumInterval: TimeInterval = 30

    enum Outcome: Equatable {
        case sent
        case queued
        case rateLimited(secondsLeft: Int)
        case failed(String)
    }

    private let sender: any FeedbackSending
    private let queue: FeedbackQueue
    private let now: () -> Date
    /// The account open now (stamped on each report as its writer).
    private let currentAccountID: () -> String?
    private(set) var lastSend: Date?
    private var flushing = false

    init(
        sender: any FeedbackSending = SupabaseBackend.shared,
        queue: FeedbackQueue = FeedbackQueue(),
        now: @escaping () -> Date = Date.init,
        currentAccountID: @escaping () -> String? = { AccountStore.persistedAccount(in: UserDefaults.standard)?.id }
    ) {
        self.sender = sender
        self.queue = queue
        self.now = now
        self.currentAccountID = currentAccountID
    }

    /// Seconds until another send is allowed, or 0.
    var cooldownRemaining: Int {
        guard let lastSend else { return 0 }
        let left = Self.minimumInterval - now().timeIntervalSince(lastSend)
        return left > 0 ? Int(left.rounded(.up)) : 0
    }

    func submit(_ report: FeedbackReport) async -> Outcome {
        var report = report
        report.accountID = currentAccountID()
        guard RemoteFlags.allows(.feedback) else {
            return .failed("Feedback is paused right now. Please try again later.")
        }
        let wait = cooldownRemaining
        if wait > 0 { return .rateLimited(secondsLeft: wait) }
        lastSend = now()

        if sender.isConfigured, !NetworkMonitor.isOffline {
            do {
                try await sender.sendFeedback(report)
                return .sent
            } catch {
                Logger.feedback.error("Feedback send failed, queueing: \(error.localizedDescription, privacy: .public)")
            }
        }
        do {
            try queue.enqueue(report)
            return .queued
        } catch {
            lastSend = nil
            return .failed("Couldn't save your report on this phone. Please try again.")
        }
    }

    /// Retries anything queued. Called on launch and when the network comes back.
    func flushQueue() async {
        guard !flushing, !NetworkMonitor.isOffline, RemoteFlags.allows(.feedback) else { return }
        flushing = true
        defer { flushing = false }
        await queue.flush(using: sender)
    }

    /// Builds diagnostics from the live app state.
    func diagnostics(includeLocation: Bool) -> FeedbackDiagnostics {
        let coordinate = includeLocation ? CLLocationManager().location?.coordinate : nil
        return FeedbackDiagnostics.build(
            info: Bundle.main.infoDictionary,
            osVersion: UIDevice.current.systemVersion,
            deviceModel: FeedbackDiagnostics.hardwareModel,
            mapMode: UserDefaults.standard.string(forKey: "waypoint.mapMode") ?? MapMode.explore.rawValue,
            location: coordinate.map { ($0.latitude, $0.longitude) },
            includeLocation: includeLocation
        )
    }
}
