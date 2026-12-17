import Foundation
import MetricKit
import Observation

/// Captures on-device crash/hang diagnostics via MetricKit — no third-party SDK, server, or new
/// entitlement required. The tradeoff: Apple typically delivers a `DiagnosticReport` some hours
/// after the fact, not at the very next launch, so this isn't a substitute for real-time crash
/// reporting — it's "the next time the app is opened, eventually you'll see what broke," which
/// is still strictly better than "you won't know unless you notice it yourself."
///
/// `lastRunEndedCleanly` fills the immediacy gap with a much cruder same-session signal: it's
/// available on the very next launch, at the cost of only proving *something* interrupted the
/// previous run (crash, force-quit, or the OS killing it under memory pressure), not what.
///
/// iOS 26 delivers crash, hang, CPU and disk-write payloads through the retained MX subscriber.
@MainActor
@Observable
final class CrashReportingService {
    struct Report: Identifiable, Codable {
        let id: UUID
        let date: Date
        let kind: Kind
        let summary: String
        let appVersion: String
        let osVersion: String
        /// The threads' call stacks as MetricKit gives them, in JSON. Nil for reports stored
        /// before build 23, which kept only the one-line summary and so never said where a hang was.
        var stack: String?

        enum Kind: String, Codable {
            case crash, hang, cpuException, diskWriteException, memoryException

            var label: String {
                switch self {
                case .crash: "Crash"
                case .hang: "Hang"
                case .cpuException: "CPU Exception"
                case .diskWriteException: "Disk Write Exception"
                case .memoryException: "Memory Exception"
                }
            }

            var symbol: String {
                switch self {
                case .crash: "exclamationmark.triangle.fill"
                case .hang: "hourglass"
                case .cpuException: "cpu"
                case .diskWriteException: "externaldrive.trianglebadge.exclamationmark"
                case .memoryException: "memorychip"
                }
            }
        }
    }

    static let shared = CrashReportingService()

    private(set) var reports: [Report] = []
    /// nil the very first launch ever (nothing to judge yet), then reflects whether
    /// `markCleanShutdown()` got called before this launch started.
    private(set) var lastRunEndedCleanly: Bool?
    private(set) var isDetailedReportingAvailable = false

    private static let cleanShutdownKey = "com.danielguzman.waypoint.diagnostics.cleanShutdown"
    private static let maxStoredReports = 20
    /// Shared from the Profile sheet, so a report can be sent on with its call stacks.
    let reportsFileURL: URL

    @ObservationIgnored private var legacySubscriber: LegacySubscriber?

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        reportsFileURL = documents.appendingPathComponent("crash-reports.json")
        let defaults = UserDefaults.standard
        lastRunEndedCleanly = defaults.object(forKey: Self.cleanShutdownKey) as? Bool
        loadStoredReports()
        // Marked dirty immediately; markCleanShutdown() flips it back once the app actually
        // backgrounds in an orderly way. A crash or force-quit never gets the chance to.
        defaults.set(false, forKey: Self.cleanShutdownKey)

        if #available(iOS 27.0, *) {
            isDetailedReportingAvailable = true
            Task { await self.observeDiagnostics() }
        } else {
            let subscriber = LegacySubscriber()
            legacySubscriber = subscriber
            MXMetricManager.shared.add(subscriber)
            isDetailedReportingAvailable = true
        }
    }

    /// Call when the app backgrounds normally — the closest a SwiftUI app gets to "shutting down
    /// in an orderly fashion," since there's no reliable will-terminate hook to depend on.
    func markCleanShutdown() {
        UserDefaults.standard.set(true, forKey: Self.cleanShutdownKey)
    }

    func clearReports() {
        reports = []
        try? FileManager.default.removeItem(at: reportsFileURL)
    }

    @available(iOS 27.0, *)
    private func observeDiagnostics() async {
        let manager = MetricManager()
        for await report in manager.diagnosticReports {
            guard let mapped = Self.report(from: report) else { continue }
            store(mapped)
        }
    }

    /// Maps to a storable `Report`, or nil for diagnostics that aren't actually a failure —
    /// `.appLaunch` is a slow-launch performance metric, not something worth surfacing in a
    /// crash/hang list; showing it as one would be misleading.
    @available(iOS 27.0, *)
    private static func report(from diagnostic: DiagnosticReport) -> Report? {
        let env = diagnostic.environment
        let appVersion = env.applicationBuildVersion
        let osVersion = env.osVersion.number
        let date = diagnostic.timeRange.end

        let kind: Report.Kind
        let summary: String
        var tree: CallStackTree?
        switch diagnostic.result {
        case .crash(let crash):
            kind = .crash
            tree = crash.callStackTree
            let type = crash.exceptionType.map(String.init) ?? "?"
            let signal = crash.signal.map(String.init) ?? "?"
            summary = "Exception type \(type), signal \(signal)"
                + (crash.terminationReason.map { " — \($0.rawValue)" } ?? "")
        case .hang(let hang):
            kind = .hang
            tree = hang.callStackTree
            summary = "Hung for \(hang.hangDuration.formatted())"
        case .cpuException(let cpuException):
            kind = .cpuException
            summary = "\(cpuException.totalCPUTime.formatted()) CPU over \(cpuException.totalSampledTime.formatted())"
        case .diskWriteException(let diskException):
            kind = .diskWriteException
            summary = "\(diskException.totalBytesWritten.formatted()) written"
        case .memoryException:
            kind = .memoryException
            summary = "Terminated for excessive memory use"
        case .appLaunch:
            return nil
        @unknown default:
            return nil
        }
        let stack = tree.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) }
        return Report(id: UUID(), date: date, kind: kind, summary: summary, appVersion: appVersion, osVersion: osVersion, stack: stack)
    }

    private func loadStoredReports() {
        guard let data = try? Data(contentsOf: reportsFileURL),
              let decoded = try? JSONDecoder().decode([Report].self, from: data) else { return }
        reports = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(reports) else { return }
        try? FileProtection.write(data, to: reportsFileURL)
    }

    private func store(_ report: Report) {
        reports.insert(report, at: 0)
        if reports.count > Self.maxStoredReports {
            reports.removeLast(reports.count - Self.maxStoredReports)
        }
        persist()
    }
}

extension CrashReportingService {
    private final class LegacySubscriber: NSObject, MXMetricManagerSubscriber {
        nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
            for payload in payloads {
                let date = payload.timeStampEnd
                for crash in payload.crashDiagnostics ?? [] {
                    record(crash, date: date, kind: .crash,
                           summary: crash.terminationReason ?? "Crash", tree: crash.callStackTree)
                }
                for cpu in payload.cpuExceptionDiagnostics ?? [] {
                    record(cpu, date: date, kind: .cpuException,
                           summary: "\(cpu.totalCPUTime.formatted()) CPU over \(cpu.totalSampledTime.formatted())", tree: cpu.callStackTree)
                }
                for disk in payload.diskWriteExceptionDiagnostics ?? [] {
                    record(disk, date: date, kind: .diskWriteException,
                           summary: "\(disk.totalWritesCaused.formatted()) written", tree: disk.callStackTree)
                }
                for hang in payload.hangDiagnostics ?? [] {
                    record(hang, date: date, kind: .hang,
                           summary: "Hung for \(hang.hangDuration)", tree: hang.callStackTree)
                }
            }
        }

        private nonisolated func record(_ diagnostic: MXDiagnostic, date: Date, kind: Report.Kind,
                                        summary: String, tree: MXCallStackTree) {
            let report = Report(id: UUID(), date: date, kind: kind, summary: summary,
                                appVersion: diagnostic.applicationVersion, osVersion: diagnostic.metaData.osVersion,
                                stack: String(data: tree.jsonRepresentation(), encoding: .utf8))
            Task { @MainActor in CrashReportingService.shared.store(report) }
        }
    }
}
