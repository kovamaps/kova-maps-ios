import CarPlay
import SwiftUI
import UIKit

/// The lane arrows for the car, drawn to an image for the lane row: a second, symbol-only
/// card under the turn (Apple's documented lane presentation), as Google's car map shows.
/// The lanes that get you through the turn are white; the rest are dimmed, not hidden, so the
/// strip matches the lanes out the windscreen.
enum CarLaneStrip {
    /// Nil with fewer than two lanes or none recommended: a strip that says nothing is noise.
    @MainActor
    static func image(for lanes: [LaneGuidanceService.Lane]) -> UIImage? {
        // Up to twelve lanes, as the phone shows (a dual-dual turnpike or a wide toll approach
        // has nine or ten); past eight each lane keeps one arrow so the row stays readable.
        guard (2...maxLanes).contains(lanes.count), lanes.contains(where: \.isRecommended) else { return nil }
        let renderer = ImageRenderer(content: Strip(lanes: lanes))
        renderer.scale = 3
        return renderer.uiImage
    }

    static let maxLanes = 12

    /// The lanes as CarPlay lane guidance, which the car sends to its instrument cluster and
    /// head-up display. Nil when the strip would be nil.
    ///
    /// Angles are degrees from straight ahead, negative to the left. The arrow lit in a
    /// recommended lane is the movement every recommended lane shares, or failing that the
    /// lane's first arrow.
    @MainActor
    static func guidance(for lanes: [LaneGuidanceService.Lane]) -> CPLaneGuidance? {
        guard (2...maxLanes).contains(lanes.count), lanes.contains(where: \.isRecommended) else { return nil }
        let recommended = lanes.filter(\.isRecommended)
        let shared = recommended.dropFirst().reduce(Set(recommended[0].indications)) { $0.intersection($1.indications) }
        let built = lanes.map { lane -> CPLane in
            let all = lane.indications.isEmpty ? [.through] : lane.indications
            var seen = Set<Double>()
            let angles = all.map(angle).filter { seen.insert($0).inserted }
            guard lane.isRecommended else { return CPLane(angles: angles.map(measure)) }
            let lit = all.first(where: shared.contains) ?? all[0]
            return CPLane(angles: angles.filter { $0 != angle(lit) }.map(measure),
                          highlightedAngle: measure(angle(lit)), isPreferred: true)
        }
        let guidance = CPLaneGuidance()
        guidance.lanes = built
        guidance.instructionVariants = ["Use the highlighted lanes"]
        return guidance
    }

    static func angle(_ indication: LaneGuidanceService.Indication) -> Double {
        switch indication {
        case .through, .none: 0
        case .slightLeft: -45
        case .left: -90
        case .sharpLeft: -135
        case .slightRight: 45
        case .right: 90
        case .sharpRight: 135
        case .reverse: -180
        case .mergeLeft: -20
        case .mergeRight: 20
        }
    }

    private static func measure(_ degrees: Double) -> Measurement<UnitAngle> {
        Measurement(value: degrees, unit: .degrees)
    }

    /// What one lane cell draws: every arrow while the row has room, past eight lanes only the
    /// first, so a shared lane's arrows are not squeezed under a few points each.
    static func symbols(for lane: LaneGuidanceService.Lane, laneCount: Int) -> [LaneGuidanceService.Indication] {
        laneCount > 8 ? Array(lane.indications.prefix(1)) : lane.indications
    }

    private struct Strip: View {
        let lanes: [LaneGuidanceService.Lane]

        var body: some View {
            HStack(spacing: 0) {
                ForEach(lanes) { lane in
                    // Each lane's arrows shrink to fit its own cell, so a shared left-through-right
                    // lane never spills into the lane beside it.
                    HStack(spacing: 0) {
                        ForEach(Array(CarLaneStrip.symbols(for: lane, laneCount: lanes.count).enumerated()), id: \.offset) { _, indication in
                            Image(systemName: indication.symbol)
                                .resizable()
                                .scaledToFit()
                                .fontWeight(.bold)
                        }
                    }
                    .frame(maxWidth: cellWidth - 3, maxHeight: 16)
                    .clipped()
                    .foregroundStyle(lane.isRecommended ? Color.white : Color.white.opacity(0.4))
                    .frame(width: cellWidth, height: 18)
                    // The lanes to be in sit on a light pill, as Google marks them, so the answer
                    // reads at a glance and not only by brightness.
                    .background {
                        if lane.isRecommended {
                            RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.22))
                                .padding(.horizontal, 1)
                        }
                    }
                    if lane.id != lanes.last?.id {
                        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: 16)
                    }
                }
            }
            .padding(.horizontal, 1)
            .environment(\.colorScheme, .dark)
        }

        private var cellWidth: CGFloat {
            let arrows = lanes.map { CarLaneStrip.symbols(for: $0, laneCount: lanes.count).count }.max() ?? 1
            // Within Apple's 120 x 18 point limit for a symbol-only lane row, so it is shown at
            // size and not scaled down.
            let natural = CGFloat(26 + max(0, arrows - 1) * 14)
            return min(natural, (116 - CGFloat(lanes.count - 1)) / CGFloat(lanes.count))
        }
    }
}
