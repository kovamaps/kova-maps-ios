import CoreGraphics
import CoreLocation
import Foundation

/// An agency whose public traffic cameras Kova shows, and what it asks to be said beside its
/// pictures. docs/traffic-cameras.md has the terms, and the agencies held back.
///
/// Pictures load straight from the agency, only once somebody asks to see them. Their addresses are
/// made here from a short key, so the bundled list can never point the app anywhere else.
enum LiveCameraFeed: String, CaseIterable, Codable, Sendable {
    case nyc, caltrans, austin, kentucky, toronto, york, calgary, bc, singapore, finland

    /// Who runs the cameras, as a card names them.
    var agency: String {
        switch self {
        case .nyc: "NYC DOT"
        case .caltrans: "Caltrans"
        case .austin: "City of Austin"
        case .kentucky: "Kentucky Transportation Cabinet"
        case .toronto: "City of Toronto"
        case .york: "York Region"
        case .calgary: "City of Calgary"
        case .bc: "DriveBC"
        case .singapore: "Land Transport Authority, Singapore"
        case .finland: "Fintraffic"
        }
    }

    /// The sentence its licence asks for, word for word.
    var credit: String? {
        switch self {
        case .nyc, .caltrans, .austin, .kentucky: nil
        case .toronto: "Contains information licensed under the Open Government Licence – Toronto."
        case .york: "Contains public sector information made available under The Regional Municipality of York's Open Data Licence."
        case .calgary: "Contains information licensed under the Open Government Licence – City of Calgary."
        case .bc: "Contains information licensed under the Open Government Licence – British Columbia."
        case .singapore: "Contains information from Traffic Images, read now from data.gov.sg, made available under the terms of the Singapore Open Data Licence version 1.0."
        case .finland: "Source: Fintraffic / digitraffic.fi, license CC 4.0 BY. Kova modified the names."
        }
    }

    /// Seconds between loads while a picture is open: no more often than the agency makes a new one.
    var refreshSeconds: TimeInterval {
        switch self {
        case .nyc: 4
        case .bc, .finland: 120
        default: 60
        }
    }

    /// How often a new picture comes.
    var cadence: String {
        switch self {
        case .nyc: "every few seconds"
        case .caltrans: "every 1 to 15 minutes"
        case .austin: "every few minutes"
        case .kentucky: "every 2 minutes"
        case .toronto: "every 1 to 3 minutes"
        case .york, .calgary: "about every minute"
        case .bc: "every 2 to 15 minutes"
        case .singapore: "every 1 to 5 minutes"
        case .finland: "about every 10 minutes"
        }
    }

    /// What a key looks like. Anything else is left out.
    private var keyPattern: String {
        switch self {
        case .nyc: "[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}"
        case .caltrans: "[0-9]{1,2}/[A-Za-z0-9_-]+"
        case .kentucky: "[A-Za-z0-9_-]+"
        case .finland: "C[0-9]{7}"
        case .austin, .toronto, .york, .calgary, .bc, .singapore: "[0-9]+"
        }
    }

    /// Checks keys of this agency. One is made for a whole list.
    func keyCheck() -> (String) -> Bool {
        let pattern = try? NSRegularExpression(pattern: "\\A(?:\(keyPattern))\\z")
        return { key in pattern?.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil }
    }

    /// Where the picture is. Singapore's moves with each new one: this is the list that says where
    /// they all are now (`LiveCameraPictures`).
    func address(key: String) -> URL? {
        let address: String
        switch self {
        case .nyc: address = "https://webcams.nyctmc.org/api/cameras/\(key)/image"
        case .caltrans:
            let parts = key.split(separator: "/")
            guard parts.count == 2 else { return nil }
            address = "https://cwwp2.dot.ca.gov/data/d\(parts[0])/cctv/image/\(parts[1])/\(parts[1]).jpg"
        case .austin: address = "https://cctv.austinmobility.io/image/\(key).jpg"
        case .kentucky: address = "https://www.trimarc.org/images/milestone/\(key).jpg"
        case .toronto: address = "https://opendata.toronto.ca/transportation/tmc/rescucameraimages/CameraImages/loc\(key).jpg"
        case .york: address = "https://ww5.yorkmaps.ca/webtrafficimages/loc\(key).jpg"
        case .calgary: address = "https://trafficcam.calgary.ca/loc\(key).jpg"
        case .bc: address = "https://www.drivebc.ca/images/\(key).jpg"
        case .singapore: address = "https://api.data.gov.sg/v1/transport/traffic-images"
        case .finland: address = "https://weathercam.digitraffic.fi/\(key).jpg"
        }
        return URL(string: address)
    }
}

/// One public traffic camera: where it stands, and the key its picture's address is made from.
/// It fines nobody, so it has nothing to do with `SpeedCamera` and never warns.
struct LiveCamera: Identifiable, Hashable, Codable, Sendable {
    let feed: LiveCameraFeed
    let key: String
    let latitude: Double
    let longitude: Double
    var name: String?
    /// The way it looks, where the agency says: "Looking west".
    var view: String?

    var id: String { "\(feed.rawValue)-\(key)" }
    var title: String { name ?? "Traffic camera" }
    var coordinate: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }
}

/// The cameras on one pole, as the strip has them: one card.
struct LiveCameraSite: Identifiable, Equatable, Sendable {
    let camera: LiveCamera
    /// How many ways the cameras there look.
    var views = 1
    var id: String { camera.id }
}

enum LiveCameraList {
    // MARK: Reading

    /// Every bundled camera. About 6,200: read off the main thread.
    nonisolated static func bundled(_ bundle: Bundle = .main) -> [LiveCamera] {
        guard let url = bundle.url(forResource: "LiveTrafficCameras", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    /// Rows are `[latitude, longitude, key, name, view?]` in hundred-thousandths of a degree. One
    /// that isn't a camera is left out, and so is an agency this build doesn't know.
    nonisolated static func decode(_ data: Data) -> [LiveCamera] {
        guard let feeds = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] else { return [] }
        return LiveCameraFeed.allCases.flatMap { feed -> [LiveCamera] in
            guard feed != .nyc, let rows = feeds[feed.rawValue]?["cameras"] as? [[Any]] else { return [] }
            let isKey = feed.keyCheck()
            return rows.compactMap { row in
                guard row.count >= 4, let lat = row[0] as? Int, let lon = row[1] as? Int, let key = row[2] as? String,
                      abs(lat) <= 9_000_000, abs(lon) <= 18_000_000, isKey(key) else { return nil }
                return LiveCamera(feed: feed, key: key, latitude: Double(lat) / 1e5, longitude: Double(lon) / 1e5,
                                  name: (row[3] as? String)?.nilIfEmpty,
                                  view: row.count > 4 ? (row[4] as? String)?.nilIfEmpty : nil)
            }
        }
    }

    private struct NYCCamera: Decodable {
        let id: String
        let name: String?
        let latitude: Double?
        let longitude: Double?
        let isOnline: String?
        let imageUrl: String?
    }

    /// The NYC DOT list, online cameras only: an offline one would open on a dead picture.
    nonisolated static func decodeNYC(_ data: Data) throws -> [LiveCamera] {
        let isKey = LiveCameraFeed.nyc.keyCheck()
        return try JSONDecoder().decode([NYCCamera].self, from: data).compactMap { camera in
            guard camera.isOnline?.lowercased() == "true", let lat = camera.latitude, let lon = camera.longitude,
                  nycArea.contains(CLLocationCoordinate2D(latitude: lat, longitude: lon)),
                  camera.imageUrl?.hasPrefix("https://webcams.nyctmc.org/") == true, isKey(camera.id) else { return nil }
            return LiveCamera(feed: .nyc, key: camera.id, latitude: lat, longitude: lon, name: camera.name?.nilIfEmpty)
        }
    }

    /// Roughly the five boroughs plus a margin; outside it NYC DOT's list has nothing to offer.
    nonisolated static let nycArea = CameraBox(south: 40.40, west: -74.35, north: 41.00, east: -73.60)

    // MARK: Which to show

    /// Pictures in the strip, and so pins on the map that are more than a dot.
    nonisolated static let maxShown = 12
    /// On a drive, where they are in the order you meet them.
    nonisolated static let maxAlong = 50
    /// How far from the route a camera may stand and still show it.
    nonisolated static let routeReach = 80.0
    /// Cameras this close are one pole looking several ways.
    nonisolated static let poleMetres = 25.0

    nonisolated static func metres(_ a: LiveCamera, _ b: CLLocationCoordinate2D) -> Double {
        let north = (a.latitude - b.latitude) * 111_320
        let east = (a.longitude - b.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (north * north + east * east).squareRoot()
    }

    nonisolated private static func onOnePole(_ a: LiveCamera, _ b: LiveCamera) -> Bool {
        a.feed == b.feed && metres(a, b.coordinate) <= poleMetres
    }

    /// The cameras on `camera`'s pole, each looking its own way, itself among them.
    nonisolated static func views(at camera: LiveCamera, in cameras: [LiveCamera]) -> [LiveCamera] {
        cameras.filter { $0.id == camera.id || onOnePole($0, camera) }
    }

    /// The first `limit` poles of cameras already in order.
    nonisolated static func sites(_ ordered: some Sequence<LiveCamera>, limit: Int) -> [LiveCameraSite] {
        var sites: [LiveCameraSite] = []
        for camera in ordered {
            if let at = sites.firstIndex(where: { onOnePole($0.camera, camera) }) {
                sites[at].views += 1
            } else if sites.count < limit {
                sites.append(LiveCameraSite(camera: camera))
            }
        }
        return sites
    }

    /// The few nearest the middle of what can be seen, one for each pole.
    nonisolated static func nearest(_ inView: [LiveCamera], to centre: CLLocationCoordinate2D, limit: Int = maxShown) -> [LiveCameraSite] {
        sites(inView.map { (metres($0, centre), $0) }.sorted { $0.0 < $1.0 }.map(\.1), limit: limit)
    }

    struct Along: Equatable, Sendable {
        let camera: LiveCamera
        /// How far along the route it stands, 0 to 1 (`RouteLineMeasure`).
        let fraction: Double
    }

    /// The cameras beside a route, in the order you meet them.
    nonisolated static func along(_ line: [CLLocationCoordinate2D], cameras: [LiveCamera]) -> [Along] {
        guard line.count > 1, let box = CameraBox(line: line, margin: 200) else { return [] }
        let near = cameras.filter { box.contains($0.coordinate) }
        guard !near.isEmpty else { return [] }
        let index = RouteSegmentIndex(line, reach: routeReach)
        return near.compactMap { camera in
            guard index.metresOff(camera.coordinate) <= routeReach,
                  let match = index.measure.match(camera.coordinate) else { return nil }
            return Along(camera: camera, fraction: match.fraction)
        }.sorted { $0.fraction < $1.fraction }
    }

    // MARK: Is it a picture?

    /// Whether a picture's pixels (RGBA, shrunk) are an agency's "no picture" notice: a flat card,
    /// most of it one exact colour give or take a JPEG's rounding. Kova Web measured the shares on
    /// some 500 pictures: a street at night is up to 0.72 one colour, cards from 0.86, and white
    /// ones with more writing less.
    nonisolated static func isNotice(rgba: [UInt8]) -> Bool {
        let pixels = rgba.count / 4
        guard pixels > 0 else { return false }
        var counts: [Int: Int] = [:]
        var flat = 0, most = 0
        for i in 0..<pixels {
            let colour = Int(rgba[i * 4]) << 16 | Int(rgba[i * 4 + 1]) << 8 | Int(rgba[i * 4 + 2])
            let count = (counts[colour] ?? 0) + 1
            counts[colour] = count
            if count > most { most = count; flat = colour }
        }
        let parts = [flat >> 16, flat >> 8 & 255, flat & 255]
        let same = (0..<pixels).count { i in (0..<3).allSatisfy { abs(Int(rgba[i * 4 + $0]) - parts[$0]) <= 2 } }
        let brightest = parts.max() ?? 0
        return Double(same) / Double(pixels) > (brightest <= 12 ? 0.9 : brightest >= 240 ? 0.55 : 0.8)
    }

    nonisolated static func isNotice(_ image: CGImage) -> Bool {
        let width = 32, height = 24
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn && isNotice(rgba: rgba)
    }
}
