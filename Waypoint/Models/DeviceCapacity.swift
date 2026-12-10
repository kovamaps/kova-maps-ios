import Foundation

/// How much memory and storage this phone has to spare, and what the map does about it.
///
/// The app runs on every iPhone from the 11 up. Those range from 4 GB of memory (iPhone 11, 12,
/// 13, SE) through 6 GB (12 Pro to 14 Pro) and 8 GB (15 Pro, 16, 17) to 12 GB (17 Pro), and from
/// 64 GB of storage to a terabyte. iOS closes an app that takes too large a share of memory,
/// and the smaller the phone the smaller that share, so the map keeps less in memory and draws
/// less fine detail on a small phone instead of behaving as if every phone were the newest.
enum DeviceCapacity {
    enum MemoryTier: Equatable { case small, medium, large }

    static func memoryTier(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> MemoryTier {
        // Reported memory is a little under the nominal size (a "4 GB" phone reports about 3.7).
        let gigabytes = Double(physicalMemory) / 1_073_741_824
        if gigabytes < 4.6 { return .small }
        if gigabytes < 7 { return .medium }
        return .large
    }

    /// Decoded map tiles kept in memory, so zooming back out redraws without reloading.
    static func tileCacheMegabytes(_ tier: MemoryTier = memoryTier()) -> UInt64 {
        switch tier {
        case .small: 80
        case .medium: 120
        case .large: 160
        }
    }

    /// After iOS warns that memory is short: enough to draw the screen, little more.
    static let tileCacheMegabytesUnderPressure: UInt64 = 48

    /// Window textures on buildings and the drawn landmark icons are the heaviest things on the
    /// map. A 4 GB phone goes without them; buildings, trees and landmarks themselves stay.
    static func allowsFineDetail(_ tier: MemoryTier = memoryTier()) -> Bool { tier != .small }

    /// Downloaded map tiles kept on disk between launches. A city's worth where there is room,
    /// less on a phone that is nearly full, so the map never crowds out photos and messages.
    static func tileStoreQuotaBytes(freeBytes: Int64?) -> UInt64 {
        let megabyte: UInt64 = 1024 * 1024
        guard let freeBytes else { return 250 * megabyte }
        let gigabytes = Double(freeBytes) / 1_073_741_824
        if gigabytes >= 20 { return 500 * megabyte }
        if gigabytes >= 5 { return 250 * megabyte }
        return 100 * megabyte
    }

    /// Space the system says it can make available for something the user asked for.
    static var freeStorageBytes: Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}
