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

    /// Sets the protection class on an existing file or directory. Files created in a protected
    /// directory take its class.
    @discardableResult
    static func protect(_ url: URL) -> Bool {
        do {
            try FileManager.default.setAttributes([.protectionKey: level], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    /// The app's Caches, Application Support and Documents directories and what is directly in
    /// them, so files from older builds (written before the explicit class) get it too.
    /// Off the main thread: it touches every top-level file once.
    static func protectAppDirectories() {
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            let roots: [FileManager.SearchPathDirectory] = [.cachesDirectory, .applicationSupportDirectory, .documentDirectory]
            for root in roots {
                guard let dir = fm.urls(for: root, in: .userDomainMask).first, fm.fileExists(atPath: dir.path) else { continue }
                protect(dir)
                let children = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
                for child in children { protect(child) }
            }
        }
    }

    /// The class actually set on a file (tests).
    static func protection(of url: URL) -> FileProtectionType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
    }
}
