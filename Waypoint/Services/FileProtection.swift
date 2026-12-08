import Foundation
import OSLog
import UIKit

/// Data protection for the files Kova writes that say where someone has been or is going: the
/// trip in progress, cached place cards, nearby shelves, transit and bike routes, place photos,
/// crash reports and the speed diagnostics log.
///
/// `completeUntilFirstUserAuthentication`: encrypted until the phone is first unlocked after a
/// restart. `complete` would be stronger, but navigation keeps writing the active trip with the
/// screen locked, and a file it can't open there would end the trip's crash recovery.
enum FileProtection {
    static let level = FileProtectionType.completeUntilFirstUserAuthentication

    /// For `Data.write(to:options:)`.
    static let writeOptions: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    /// Writes `data` atomically with the protection class, or with the stronger class the file
    /// it replaces already has: a rewrite never weakens a file's protection.
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: options(replacing: protection(of: url)))
    }

    /// The write options that keep `existing` if it's stronger than `level`.
    static func options(replacing existing: FileProtectionType?) -> Data.WritingOptions {
        switch existing {
        case .complete?: [.atomic, .completeFileProtection]
        case .completeUnlessOpen?: [.atomic, .completeFileProtectionUnlessOpen]
        default: writeOptions
        }
    }

    /// Gives an existing file or directory the protection class, unless it already has one at
    /// least as strong (`complete`, `completeUnlessOpen`): never a downgrade. Files created in a
    /// protected directory take its class. True only when the class is there afterwards (read
    /// back, not assumed from the call succeeding).
    @discardableResult
    static func protect(_ url: URL) -> Bool {
        if isProtected(protection(of: url)) { return true }
        do {
            try FileManager.default.setAttributes([.protectionKey: level], ofItemAtPath: url.path)
        } catch {
            return false
        }
        return isProtected(protection(of: url)) || !platformReportsProtection
    }

    private static func isProtected(_ type: FileProtectionType?) -> Bool {
        guard let type else { return false }
        return type != .none
    }

    /// The simulator has no data protection and reports no class, so there's nothing to read
    /// back there.
    static var platformReportsProtection: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    static let migrationFlag = "fileProtection.appDirectories.v2"
    static let attemptsKey = "fileProtection.appDirectories.attempts"
    /// Launches on which the sweep ran with the files readable and still couldn't protect
    /// everything, before it stops trying (and logs what's left). Sweeps that ran before the
    /// first unlock (a background launch) don't count.
    static let maxAttempts = 20

    /// Everything the app writes: its Library (Caches, Application Support, and Preferences,
    /// where `UserDefaults` keeps each account's places and the quarantined old list),
    /// Documents and tmp, and the App Group the widget shares (the trip and Drive Home).
    static func appRoots(fileManager fm: FileManager = .default) -> [URL] {
        var roots = [FileManager.SearchPathDirectory.libraryDirectory, .documentDirectory]
            .compactMap { fm.urls(for: $0, in: .userDomainMask).first }
        roots.append(fm.temporaryDirectory)
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: NavigationWidgetDataStore.appGroupID) {
            roots.append(group)
        }
        return roots
    }

    /// Until it has succeeded once: every item under `appRoots` gets the class, so files from
    /// older builds (written before the explicit class) have it too. Off the main thread.
    /// Marked done only when every item was read back with a class; anything that didn't take
    /// it (locked at the time, busy, an unreadable folder) is tried again, when the phone is
    /// next unlocked and on later launches.
    static func protectAppDirectories(flags: UserDefaults = .standard, roots: (@Sendable () -> [URL])? = nil) {
        guard !flags.bool(forKey: migrationFlag) else { return }
        // UserDefaults is thread-safe; it just isn't marked Sendable.
        nonisolated(unsafe) let flags = flags
        let roots = roots ?? { appRoots() }
        Task.detached(priority: .utility) {
            if !sweep(flags: flags, roots: roots()) { retryWhenUnlocked(flags: flags, roots: roots) }
        }
    }

    /// One sweep; true when it's done for good.
    @discardableResult
    static func sweep(flags: UserDefaults, roots: [URL], dataAvailable: Bool = isProtectedDataAvailable()) -> Bool {
        guard !flags.bool(forKey: migrationFlag) else { return true }
        let report = protectTree(at: roots)
        if report.complete {
            flags.set(true, forKey: migrationFlag)
            flags.removeObject(forKey: attemptsKey)
            return true
        }
        // Before the first unlock nothing can be read back: not a real attempt.
        guard dataAvailable else { return false }
        let attempts = flags.integer(forKey: attemptsKey) + 1
        flags.set(attempts, forKey: attemptsKey)
        Logger.fileProtection.error("File protection incomplete (attempt \(attempts, privacy: .public)): \(report.failed.count, privacy: .public) items, \(report.unreadable.count, privacy: .public) unreadable folders")
        if attempts >= maxAttempts {
            flags.set(true, forKey: migrationFlag)
            Logger.fileProtection.fault("File protection gave up after \(attempts, privacy: .public) launches")
            return true
        }
        return false
    }

    private static func retryWhenUnlocked(flags: UserDefaults, roots: @escaping @Sendable () -> [URL]) {
        nonisolated(unsafe) let flags = flags
        Task { @MainActor in
            let center = NotificationCenter.default
            nonisolated(unsafe) var token: NSObjectProtocol?
            token = center.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main) { _ in
                if let token { center.removeObserver(token) }
                Task.detached(priority: .utility) { sweep(flags: flags, roots: roots(), dataAvailable: true) }
            }
        }
    }

    static func isProtectedDataAvailable() -> Bool {
        // Read on the main thread, where UIKit keeps it.
        if Thread.isMainThread { return MainActor.assumeIsolated { UIApplication.shared.isProtectedDataAvailable } }
        return DispatchQueue.main.sync { UIApplication.shared.isProtectedDataAvailable }
    }

    struct Report {
        /// Items that didn't have a class afterwards.
        var failed: [URL] = []
        /// Folders the walk couldn't read into: whatever is inside wasn't seen.
        var unreadable: [URL] = []
        var complete: Bool { failed.isEmpty && unreadable.isEmpty }
    }

    /// Each root and everything beneath it (symlinks aren't followed), upgraded per `protect`.
    /// A folder the walk can't read is reported, not skipped silently.
    @discardableResult
    static func protectTree(at roots: [URL]) -> Report {
        let fm = FileManager.default
        final class Errors: @unchecked Sendable { var urls: [URL] = [] }
        let errors = Errors()
        var report = Report()
        for root in roots where fm.fileExists(atPath: root.path) {
            if !protect(root) { report.failed.append(root) }
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [],
                                             errorHandler: { url, _ in
                                                 errors.urls.append(url)
                                                 return true
                                             }) else {
                report.unreadable.append(root)
                continue
            }
            for case let url as URL in walker {
                if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
                if !protect(url) { report.failed.append(url) }
            }
        }
        report.unreadable += errors.urls
        return report
    }

    /// The class actually set on a file (tests).
    static func protection(of url: URL) -> FileProtectionType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
    }
}

extension Logger {
    static let fileProtection = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint", category: "file-protection")
}
