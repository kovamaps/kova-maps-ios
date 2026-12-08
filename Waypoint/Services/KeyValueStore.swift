import Foundation

/// `UserDefaults` and `NSUbiquitousKeyValueStore` already share this exact method shape —
/// this just names it so stores can be built against either one and swapped in tests.
protocol KeyValueStore: AnyObject {
    func data(forKey defaultName: String) -> Data?
    func set(_ value: Any?, forKey defaultName: String)
    func removeObject(forKey defaultName: String)
}

extension KeyValueStore {
    /// For stores without their own: storing nil removes the value.
    func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
}

extension UserDefaults: KeyValueStore {}
extension NSUbiquitousKeyValueStore: KeyValueStore {}
