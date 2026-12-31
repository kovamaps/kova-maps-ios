import SwiftUI
import UIKit

/// The Transit map's badges: a station's lines in one row ("A C E"), each in the operator's colour,
/// and a sign for the kind of stop where there are no line names. Drawn as images for the map's own
/// layers, named by what they show, so the same row is drawn once however many stations wear it.
enum TransitBadge {
    private static let rowPrefix = "kova-transit-row|"
    private static let busPrefix = "kova-transit-bus|"
    private static let kindPrefix = "kova-transit-kind|"
    private static let entrancePrefix = "kova-transit-entrance|"
    private static let transferPrefix = "kova-transit-transfer|"
    private static let platePrefix = "kova-transit-plate|"
    private static let liveBusPrefix = "kova-live-bus|"
    private static let liveBusPointerPrefix = "kova-live-bus-pointer|"

    // MARK: Names

    /// A row's image name for [text, "RRGGBB"] pairs, or "" for none. Past twelve the rest are left out.
    static func row(_ badges: [[String]]) -> String {
        let kept = badges.filter { $0.count == 2 }.prefix(12)
        guard !kept.isEmpty else { return "" }
        return rowPrefix + kept.map { "\(safe($0[0]))~\($0[1])" }.joined(separator: "|")
    }

    /// "Q ▸ L" for a change of trains, from two [text, "RRGGBB"] pairs. The arrow
    /// stands on the map itself, so it is dark by day and pale by night.
    static func transfer(from: [String], to: [String], isDark: Bool) -> String {
        guard from.count == 2, to.count == 2 else { return "" }
        return transferPrefix + (isDark ? "1|" : "0|") + [from, to].map { "\(safe($0[0]))~\($0[1])" }.joined(separator: "|")
    }

    /// A bus stop's sign with up to three of its routes, New York's rush-hour expresses last.
    static func buses(_ all: [String]) -> String {
        func isExpress(_ route: String) -> Bool { ["SIM", "X", "BXM", "BM", "QM"].contains { route.uppercased().hasPrefix($0) } }
        let routes = all.filter { !isExpress($0) } + all.filter(isExpress)
        return busPrefix + routes.prefix(3).map(safe).joined(separator: "|") + (routes.count > 3 ? "|+\(routes.count - 3)" : "")
    }

    static func entrance(label: String, isStepFree: Bool) -> String {
        entrancePrefix + (isStepFree ? "1" : "0") + "|" + safe(label)
    }

    /// The square plate a street's bus routes are printed on. The map stretches it to the text.
    static func busPlate(isDark: Bool) -> String { platePrefix + busRouteColor(isDark: isDark) }
    static func isPlate(_ id: String) -> Bool { id.hasPrefix(platePrefix) }
    /// Between the plate's edge and its text.
    static let plateInset: CGFloat = 2

    /// A bus on the road, and the pointer behind it that shows which way it's going.
    static func liveBus(color: String) -> String { liveBusPrefix + color }
    static func liveBusPointer(color: String) -> String { liveBusPointerPrefix + color }

    static func kind(mode: String) -> String { kindPrefix + (symbols[mode] == nil ? "rail" : mode) }

    private static func safe(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "/").replacingOccurrences(of: "~", with: "-")
    }

    // MARK: Colours

    /// For a line whose operator publishes no colour, as in `Scripts/transit_atlas.py`.
    static func plainColor(mode: String) -> String {
        switch mode {
        case "metro": "4A6FA5"
        case "light_rail", "monorail": "3C8D7D"
        case "tram": "7A8B3A"
        case "ferry": "2F7FB8"
        case "bus": "2D7FE0"
        default: "6B7A90"
        }
    }

    /// Kova Web's, by day and by night.
    static func busRouteColor(isDark: Bool) -> String { isDark ? "5FD3E6" : "0B6E7F" }

    static func luminance(_ hex: String) -> Double {
        guard let value = UInt32(hex, radix: 16) else { return 0 }
        func part(_ shift: UInt32) -> Double {
            let v = Double((value >> shift) & 0xFF) / 255
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * part(16) + 0.7152 * part(8) + 0.0722 * part(0)
    }

    /// Black letters on a light badge, as the MTA prints the N, Q and R.
    static func usesDarkText(on hex: String) -> Bool { luminance(hex) > 0.42 }

    // MARK: Images

    private static let symbols = ["metro": "tram.fill.tunnel", "rail": "train.side.front.car", "light_rail": "tram.fill",
                                  "monorail": "tram.fill", "tram": "tram.fill", "ferry": "ferry.fill", "bus": "bus.fill"]

    /// The image a layer asked for by name. Nil for a name that isn't ours.
    @MainActor
    static func image(named id: String) -> UIImage? {
        func parts(_ prefix: String) -> [String]? {
            id.hasPrefix(prefix) ? id.dropFirst(prefix.count).split(separator: "|", omittingEmptySubsequences: false).map(String.init) : nil
        }
        if let color = parts(platePrefix)?.first {
            let plate = ImageRenderer(content: RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(Color(hex: color) ?? .teal).frame(width: 18, height: 18))
            plate.scale = 3
            // The cap insets are what the map leaves unstretched.
            return plate.uiImage?.resizableImage(withCapInsets: UIEdgeInsets(top: 5, left: 5, bottom: 5, right: 5))
        }
        let view: AnyView
        if let badges = parts(rowPrefix) {
            view = AnyView(Row(badges: badges.map { $0.split(separator: "~", omittingEmptySubsequences: false).map(String.init) }.filter { $0.count == 2 }))
        } else if let pieces = parts(transferPrefix), case let ends = pieces.dropFirst().map({ $0.split(separator: "~", omittingEmptySubsequences: false).map(String.init) }),
                  ends.count == 2, ends.allSatisfy({ $0.count == 2 }) {
            view = AnyView(HStack(spacing: 3) {
                LineBadge(text: ends[0][0], hex: ends[0][1])
                Image(systemName: "arrowtriangle.right.fill").font(.system(size: 6.5)).foregroundStyle(Color(hex: pieces.first == "1" ? "E6E9F2" : "3F4C66") ?? .gray)
                LineBadge(text: ends[1][0], hex: ends[1][1])
            })
        } else if let routes = parts(busPrefix) {
            view = AnyView(BusSign(routes: routes.filter { !$0.isEmpty }))
        } else if let color = parts(liveBusPrefix)?.first {
            view = AnyView(LiveBusSign(hex: color))
        } else if let color = parts(liveBusPointerPrefix)?.first {
            view = AnyView(LiveBusPointer(hex: color))
        } else if let kind = parts(kindPrefix)?.first, let symbol = symbols[kind] {
            view = AnyView(Sign(symbol: symbol, color: Color(hex: plainColor(mode: kind)) ?? .gray))
        } else if let entrance = parts(entrancePrefix), entrance.count == 2 {
            view = AnyView(EntranceSign(label: entrance[1], isStepFree: entrance[0] == "1"))
        } else {
            return nil
        }
        // Room for the edge, the same on every side so the badge stays centred. Fixed type: the map
        // sizes these by zoom.
        let renderer = ImageRenderer(content: view.padding(1.5).environment(\.dynamicTypeSize, .large).environment(\.layoutDirection, .leftToRight))
        renderer.scale = 3
        return renderer.uiImage
    }

    private struct Row: View {
        let badges: [[String]]

        /// Six across, then a second row: Times Square has eleven.
        private var rows: [[[String]]] {
            let across = badges.count > 6 ? (badges.count + 1) / 2 : 6
            return stride(from: 0, to: badges.count, by: across).map { Array(badges[$0..<min(badges.count, $0 + across)]) }
        }

        var body: some View {
            VStack(spacing: 2) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 2) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, badge in LineBadge(text: badge[0], hex: badge[1]) }
                    }
                }
            }
        }
    }

    private struct LineBadge: View {
        let text: String
        let hex: String

        var body: some View {
            let color = Color(hex: hex) ?? .gray
            if text.isEmpty {
                Circle().fill(color).frame(width: 11, height: 11).overlay(edge(Circle()))
            } else if text.count <= 2 {
                label(size: text.count == 1 ? 12 : 9.5).frame(width: 17, height: 17).background(color, in: Circle()).overlay(edge(Circle()))
            } else {
                let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
                label(size: 9.5).padding(.horizontal, 4.5).frame(height: 17).background(color, in: shape).overlay(edge(shape))
            }
        }

        private func label(size: CGFloat) -> some View {
            Text(text).font(.system(size: size, weight: .bold)).fixedSize()
                .foregroundStyle(usesDarkText(on: hex) ? Color.black : .white)
        }

        /// Parts a badge from a line of its own colour under it.
        private func edge(_ shape: some InsettableShape) -> some View { shape.inset(by: -0.5).stroke(.white, lineWidth: 1) }
    }

    private struct Sign: View {
        let symbol: String
        let color: Color

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
            Image(systemName: symbol).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18).background(color, in: shape).overlay(shape.stroke(.white, lineWidth: 1))
        }
    }

    private struct BusSign: View {
        let routes: [String]

        var body: some View {
            HStack(spacing: 3) {
                Image(systemName: "bus.fill").font(.system(size: 9, weight: .bold))
                if !routes.isEmpty { Text(routes.joined(separator: " ")).font(.system(size: 9, weight: .bold)).fixedSize() }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 4).frame(height: 15)
            .background(Color(hex: plainColor(mode: "bus")) ?? .blue, in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous).stroke(.white, lineWidth: 0.8))
        }
    }

    private struct LiveBusSign: View {
        let hex: String

        var body: some View {
            Image(systemName: "bus.fill").font(.system(size: 13, weight: .bold))
                .foregroundStyle(usesDarkText(on: hex) ? Color.black : .white)
                .frame(width: 26, height: 26)
                .background(Color(hex: hex) ?? .blue, in: Circle())
                .overlay(Circle().inset(by: -1).stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.3), radius: 1.5, y: 1)
                .padding(4)
        }
    }

    /// Points north; the map turns it. Drawn at the sign's edge with the sign's own centre, so
    /// it goes round it.
    private struct LiveBusPointer: View {
        let hex: String

        var body: some View {
            Image(systemName: "arrowtriangle.up.fill").font(.system(size: 13))
                .foregroundStyle(Color(hex: hex) ?? .blue)
                .shadow(color: .white, radius: 0.8)
                .shadow(color: .white, radius: 0.8)
                .frame(width: 50, height: 50, alignment: .top)
        }
    }

    private struct EntranceSign: View {
        let label: String
        let isStepFree: Bool

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
            HStack(spacing: 2) {
                Image(systemName: isStepFree ? "figure.roll" : "figure.stairs").font(.system(size: 9, weight: .bold))
                if !label.isEmpty { Text(label).font(.system(size: 9, weight: .bold)).fixedSize() }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 2.5).frame(minWidth: 15, minHeight: 15)
            .background(Color(hex: isStepFree ? "1F6FD6" : "3A4350") ?? .gray, in: shape)
            .overlay(shape.stroke(.white, lineWidth: 0.8))
        }
    }
}
