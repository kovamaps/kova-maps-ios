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
        guard lanes.count >= 2, lanes.contains(where: \.isRecommended) else { return nil }
        let renderer = ImageRenderer(content: Strip(lanes: lanes))
        renderer.scale = 3
        return renderer.uiImage
    }

    private struct Strip: View {
        let lanes: [LaneGuidanceService.Lane]

        var body: some View {
            HStack(spacing: 0) {
                ForEach(lanes) { lane in
                    HStack(spacing: 1) {
                        ForEach(Array(lane.indications.enumerated()), id: \.offset) { _, indication in
                            Image(systemName: indication.symbol)
                                .font(.system(size: 15, weight: .bold))
                        }
                    }
                    .foregroundStyle(lane.isRecommended ? Color.white : Color.white.opacity(0.32))
                    .frame(width: cellWidth, height: 22)
                    if lane.id != lanes.last?.id {
                        Rectangle().fill(Color.white.opacity(0.18)).frame(width: 1, height: 16)
                    }
                }
            }
            .padding(.horizontal, 1)
            .environment(\.colorScheme, .dark)
        }

        private var cellWidth: CGFloat {
            let arrows = lanes.map(\.indications.count).max() ?? 1
            // Within CarPlay's 140-point width for up to six lanes, so it is shown at size and
            // not scaled down to unreadable.
            let natural = CGFloat(20 + max(0, arrows - 1) * 13)
            return min(natural, (136 - CGFloat(lanes.count - 1)) / CGFloat(lanes.count))
        }
    }
}
