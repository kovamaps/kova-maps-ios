import Foundation
import ImageIO
import Observation
import UIKit

/// The pictures of the live traffic cameras: loaded from the agency's own server when a card or an
/// open camera asks, and kept for a while so showing one again costs the agency nothing.
@Observable
@MainActor
final class LiveCameraPictures {
    struct Frame {
        /// The last good picture. It stays up through a dropped refresh.
        var image: UIImage?
        /// The last load gave none: no answer, or the agency's "no picture" card.
        var failed: Bool
        var at: Date
    }

    private(set) var frames: [String: Frame] = [:]
    /// Most recently loaded last.
    @ObservationIgnored private var order: [String] = []
    private static let maxFrames = 24
    /// Across the widest card, at 3x. Some agencies send 1920 pixels.
    private nonisolated static let maxPixels = 1_200

    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let now: () -> Date
    /// Singapore's picture addresses, good for every camera there for a little while.
    @ObservationIgnored private var singapore: (at: Date, addresses: [String: URL])?

    init(session: URLSession = LiveCameraPictures.plainSession, now: @escaping () -> Date = Date.init) {
        self.session = session
        self.now = now
    }

    /// Nothing kept on disk and no cookies: a live picture is out of date by the next one.
    nonisolated static let plainSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }()

    /// Seconds until `camera` is due for a new picture, when one is wanted `every` so often.
    func wait(for camera: LiveCamera, every seconds: TimeInterval) -> TimeInterval {
        guard let frame = frames[camera.id] else { return 0 }
        return max(0, seconds - now().timeIntervalSince(frame.at))
    }

    /// Keeps `camera`'s picture fresh until the task is cancelled. One load at a time: the next
    /// starts after the last has settled, so a slow picture never lands on a newer one.
    func follow(_ camera: LiveCamera, every seconds: TimeInterval) async {
        while !Task.isCancelled {
            let wait = wait(for: camera, every: seconds)
            if wait > 0 {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            } else {
                await load(camera)
            }
        }
    }

    func load(_ camera: LiveCamera) async {
        let image = try? await picture(of: camera)
        // Scrolled away or closed while loading: not a failure, and not worth a minute's wait.
        if image == nil, Task.isCancelled { return }
        keep(Frame(image: image ?? frames[camera.id]?.image, failed: image == nil, at: now()), for: camera.id)
    }

    /// The layer was turned off, or memory is short.
    func clear() {
        frames = [:]
        order = []
    }

    private func keep(_ frame: Frame, for id: String) {
        order.removeAll { $0 == id }
        order.append(id)
        frames[id] = frame
        while order.count > Self.maxFrames { frames[order.removeFirst()] = nil }
    }

    private func picture(of camera: LiveCamera) async throws -> UIImage {
        let address = camera.feed == .singapore ? try await singaporeAddress(camera.key) : camera.feed.address(key: camera.key)
        guard let address else { throw URLError(.badURL) }
        let data = try await get(Self.fresh(address, at: now()))
        guard let image = await Self.decode(data) else { throw URLError(.cannotDecodeContentData) }
        return image
    }

    /// A new address each time, so nothing on the way hands back the old picture.
    nonisolated static func fresh(_ address: URL, at now: Date) -> URL {
        address.appending(queryItems: [URLQueryItem(name: "t", value: String(Int(now.timeIntervalSince1970 * 1_000)))])
    }

    private func get(_ url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw URLError(.badServerResponse) }
        return data
    }

    private func singaporeAddress(_ key: String) async throws -> URL? {
        if let singapore, now().timeIntervalSince(singapore.at) < 20 { return singapore.addresses[key] }
        guard let list = LiveCameraFeed.singapore.address(key: key) else { return nil }
        let addresses = Self.singaporeAddresses(try await get(list))
        singapore = (now(), addresses)
        return addresses[key]
    }

    nonisolated static func singaporeAddresses(_ data: Data) -> [String: URL] {
        struct Answer: Decodable {
            struct Item: Decodable { let cameras: [Camera]? }
            struct Camera: Decodable { let camera_id: String; let image: String }
            let items: [Item]
        }
        let cameras = (try? JSONDecoder().decode(Answer.self, from: data))?.items.first?.cameras ?? []
        return Dictionary(cameras.compactMap { camera in
            guard camera.image.hasPrefix("https://images.data.gov.sg/"), let url = URL(string: camera.image) else { return nil }
            return (camera.camera_id, url)
        }) { first, _ in first }
    }

    /// Shrunk to what a card can show. Nil for anything that isn't a picture of a road.
    @concurrent
    nonisolated private static func decode(_ data: Data) async -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !LiveCameraList.isNotice(image) else { return nil }
        return UIImage(cgImage: image)
    }
}
