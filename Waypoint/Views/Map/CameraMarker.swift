import SwiftUI

/// A camera on the driving map: an enforcement camera's pin (`CameraPin`), a white plaque with
/// "TOLL" under a dollar sign at a toll point, a blue tile for a traffic feed that fines nobody.
///
/// It is also the warning. The camera `CameraAlertCenter` is warning about right now is drawn
/// larger, ringed (red once the car is over its limit), with the distance to it counting down
/// under it unless the alert card is up and counting (`CameraAlertCard`).
struct CameraMarker: View {
    let camera: SpeedCamera
    var usesMiles = true
    /// The live warning, when this is the camera it is about.
    var warning: ShownCameraWarning? = nil
    /// The distance under a warned sign. Read from `CameraAlertCenter` in this view's own body,
    /// so the countdown redraws this marker only; set directly by tests and previews.
    var distanceText: String? = nil

    private var distance: String? {
        guard warning != nil else { return nil }
        return distanceText ?? CameraAlertCenter.shared.shownDistance
    }

    @ScaledMetric(relativeTo: .caption) private var scaledSide: CGFloat = 26

    private var isAhead: Bool { warning != nil }
    /// Grows with the text size, but only so far: `@ScaledMetric` reads the size from outside
    /// this view, which the cap in `body` does not reach.
    private var side: CGFloat { min(scaledSide, 34) * (isAhead ? 1.3 : 1) }
    private var ringColor: Color { warning?.isOverLimit == true ? .red : .orange }

    var body: some View {
        sign
            .padding(isAhead && !isPin ? 2.5 : 0)
            .background {
                if isAhead, !isPin {
                    RoundedRectangle(cornerRadius: corner + 2.5, style: .continuous).fill(ringColor)
                }
            }
            // Hung under the sign rather than stacked with it, so the annotation's centre (the
            // camera's spot) stays the sign's centre and the sign doesn't jump when it appears.
            .overlay(alignment: .bottom) {
                if let distance, distanceText != nil || !CameraAlertCenter.shared.isCardOnScreen {
                    Text(distance)
                        .scaledFont(size: 12, weight: .bold, relativeTo: .caption)
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .overlay { Capsule().stroke(ringColor, lineWidth: 1) }
                        .padding(.top, isPin && limitNumber != nil ? side * 0.2 + 5 : 4)
                        // A zero-height shelf at the sign's foot that the label hangs down from.
                        .frame(height: 0, alignment: .top)
                }
            }
            .shadow(color: .black.opacity(0.35), radius: isAhead ? 4 : 2, y: 1)
            // A sign on the road, not a paragraph: past accessibility1 it would cover the junction.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
    }

    private var corner: CGFloat { side * 0.24 }
    /// Drawn as a `CameraPin`, which carries its own ring.
    private var isPin: Bool { CameraAlertGroup(camera.type) == .enforcement }

    @ViewBuilder private var sign: some View {
        switch camera.type {
        case .fixedRadar, .averageSpeed, .speedTrap, .redLight, .redLightSpeed:
            CameraPin(type: camera.type, limit: limitNumber.flatMap(Int.init), diameter: side * 1.08,
                      alert: isAhead ? ringColor : nil)
        case .trafficCamera:
            Image(systemName: "video.fill")
                .font(.system(size: side * 0.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: side, height: side)
                .background(camera.type.tint.gradient, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.white, lineWidth: 1.5) }
        case .tollGantry, .tollBooth:
            plaque
        }
    }

    /// White with a dark edge, like the limit sign it sits beside.
    private var plaque: some View {
        VStack(spacing: 0) {
            Image(systemName: "dollarsign")
                .font(.system(size: side * 0.46, weight: .bold))
                .foregroundStyle(Color(red: 0.25, green: 0.2, blue: 0.75))
                .frame(width: side, height: side)
            Rectangle().fill(.black.opacity(0.85)).frame(width: side * 0.72, height: 1)
            Text("TOLL")
                .font(.system(size: side * 0.3, weight: .heavy, design: .rounded))
                .foregroundStyle(.black)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: side, height: side * 0.62)
        }
        .frame(width: side)
        .background(.white, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.black, lineWidth: 1.5) }
    }

    /// No limit on a red-light camera's sign even where the data has one: it fines the light.
    private var limitNumber: String? {
        guard camera.type != .redLight else { return nil }
        return camera.limit(usesMiles: usesMiles).map(String.init)
    }

    /// "Speed camera in 0.2 miles, limit 25", or at rest "Speed camera, K St NW, limit 25 mph".
    var accessibilityText: String {
        let unit = usesMiles ? "mph" : "km/h"
        if let warning {
            var text = camera.type.plainName
            if let distance {
                text += " in \(SpeedCameraAlert.spoken(distance))"
            } else {
                text += camera.type.isToll ? ", passing now" : ", now"
            }
            if let limit = limitNumber { text += ", limit \(limit)" }
            if warning.isOverLimit { text += ", you're over the limit" }
            return text
        }
        var parts = [camera.type.plainName]
        if let name = camera.name { parts.append(name) }
        if let limit = limitNumber { parts.append("limit \(limit) \(unit)") }
        return parts.joined(separator: ", ")
    }
}
