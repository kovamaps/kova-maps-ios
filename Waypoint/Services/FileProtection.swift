import Foundation
import OSLog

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

    /// Writes `data` atomically with the protection class.
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: writeOptions)
    }

    /// Gives an existing file or directory the protection class, unless it already has one at
    /// least as strong (`complete`, `completeUnlessOpen`): never a downgrade. Files created in a
    /// protected directory take its class.
    @discardableResult
    static func protect(_ url: URL) -> Bool {
        if let current = protection(of: url), current != .none { return true }
        do {
            try FileManager.default.setAttributes([.protectionKey: level], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    static let migrationFlag = "fileProtection.appDirectories.v1"

    /// Once per install: the app's Caches, Application Support and Documents directories and
    /// everything under them, so files from older builds (written before the explicit class)
    /// get it too. Off the main thread.
    static func protectAppDirectories(flags: UserDefaults = .standard) {
        guard !flags.bool(forKey: migrationFlag) else { return }
        // UserDefaults is thread-safe; it just isn't marked Sendable.
        nonisolated(unsafe) let flags = flags
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let roots = [FileManager.SearchPathDirectory.cachesDirectory, .applicationSupportDirectory, .documentDirectory]
                .compactMap { fm.urls(for: $0, in: .userDomainMask).first }
            protectTree(at: roots)
            flags.set(true, forKey: migrationFlag)
        }
    }

    /// Each root and everything beneath it (symlinks aren't followed), upgraded per `protect`.
    static func protectTree(at roots: [URL]) {
        let fm = FileManager.default
        for root in roots where fm.fileExists(atPath: root.path) {
            protect(root)
            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey]) else { continue }
            for case let url as URL in walker {
                if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true { continue }
                protect(url)
            }
        }
    }

    /// The class actually set on a file (tests).
    static func protection(of url: URL) -> FileProtectionType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
    }
}
