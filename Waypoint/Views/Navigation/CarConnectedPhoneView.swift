import SwiftUI

/// The phone while a car has the map and nothing is under way: Apple Maps' "on your car" screen.
/// The phone draws no map of its own, so the car's map has the phone to itself.
struct CarConnectedPhoneView: View {
    let onShowMap: () -> Void
    /// A short window (an iPhone or the closed Duo on its side): the search pill and chips take
    /// the top ~130pt, and the car icon, centred, ran up under the chip row.
    /// Nil until measured, so a short window never flashes the icon on its first frame.
    @State private var height: CGFloat?
    /// Below this the icon is left out: 440pt (an iPhone on its side) less ~130pt of search
    /// chrome leaves room for the text and button only.
    static let iconMinimumHeight: CGFloat = 520

    static func showsIcon(height: CGFloat?) -> Bool {
        guard let height else { return false }
        return height >= iconMinimumHeight
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            VStack(spacing: 14) {
                if Self.showsIcon(height: height) {
                    Image(systemName: "car.fill")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Text("Kova is on your car's screen")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Search here or on the car.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                Button("Show Map on iPhone", action: onShowMap)
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .padding(.top, 6)
                    .accessibilityIdentifier("showPhoneMapWhileCar")
            }
            .multilineTextAlignment(.center)
            .padding(32)
        }
    }
}
