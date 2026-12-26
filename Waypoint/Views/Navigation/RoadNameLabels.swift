import SwiftUI

/// The road being driven, in a pill under the car, as Apple's and Google's driving maps have it.
struct RoadNamePill: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.headline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .glassEffect(.regular.tint(.black.opacity(0.28)), in: Capsule())
            .foregroundStyle(.white)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityLabel("On \(name)")
    }
}

/// A street named at its junction: a white bubble beside the turn, with the street you are
/// about to join. Dark text on white by day and night, like a street sign.
struct StreetNameBubble: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.subheadline.weight(.bold))
            .lineLimit(1)
            .foregroundStyle(Color(white: 0.12))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.white, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.black.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.28), radius: 3, y: 1)
            .accessibilityLabel("Turn onto \(name)")
    }
}
