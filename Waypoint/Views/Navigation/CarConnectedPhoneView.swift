import SwiftUI

/// The phone while a car has the map and nothing is under way: Apple Maps' "on your car" screen.
/// The phone draws no map of its own, so the car's map has the phone to itself.
struct CarConnectedPhoneView: View {
    let onShowMap: () -> Void
    /// An iPhone on its side: the search pill and chips take the top ~130pt of a 440pt window,
    /// and the car icon, centred, ran up under the chip row.
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                if verticalSizeClass != .compact {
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
