import Testing
@testable import Waypoint

struct DeviceCapacityTests {
    private let gigabyte: UInt64 = 1_073_741_824

    @Test func phonesFallIntoTheRightMemoryTier() {
        // What the phones report, a little under their nominal size.
        #expect(DeviceCapacity.memoryTier(physicalMemory: UInt64(3.7 * 1_073_741_824)) == .small)   // iPhone 11, 13, SE
        #expect(DeviceCapacity.memoryTier(physicalMemory: UInt64(5.6 * 1_073_741_824)) == .medium)  // 14, 15
        #expect(DeviceCapacity.memoryTier(physicalMemory: UInt64(7.5 * 1_073_741_824)) == .large)   // 15 Pro, 16, 17
        #expect(DeviceCapacity.memoryTier(physicalMemory: 12 * gigabyte) == .large)                 // 17 Pro
    }

    @Test func smallPhonesKeepLessAndDrawLess() {
        #expect(DeviceCapacity.tileCacheMegabytes(.small) < DeviceCapacity.tileCacheMegabytes(.medium))
        #expect(DeviceCapacity.tileCacheMegabytes(.medium) < DeviceCapacity.tileCacheMegabytes(.large))
        #expect(DeviceCapacity.tileCacheMegabytesUnderPressure < DeviceCapacity.tileCacheMegabytes(.small))
        #expect(!DeviceCapacity.allowsFineDetail(.small))
        #expect(DeviceCapacity.allowsFineDetail(.medium))
    }

    @Test func aNearlyFullPhoneGivesTheMapLessDisk() {
        let megabyte: UInt64 = 1024 * 1024
        #expect(DeviceCapacity.tileStoreQuotaBytes(freeBytes: 60 * Int64(gigabyte)) == 500 * megabyte)
        #expect(DeviceCapacity.tileStoreQuotaBytes(freeBytes: 8 * Int64(gigabyte)) == 250 * megabyte)
        #expect(DeviceCapacity.tileStoreQuotaBytes(freeBytes: 2 * Int64(gigabyte)) == 100 * megabyte)
        #expect(DeviceCapacity.tileStoreQuotaBytes(freeBytes: nil) == 250 * megabyte)
    }
}
