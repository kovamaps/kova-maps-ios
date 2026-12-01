import SwiftUI

/// A camera on the driving map, drawn as one small road sign: a white plaque with the camera on
/// it and the limit it enforces underneath (or "TOLL" under a dollar sign at a toll point), a
/// dark signal housing for a red-light camera, a blue tile for a traffic feed that fines nobody.
///
/// It is also the warning. The camera `CameraAlertCenter` is warning about right now is drawn
/// larger, ringed amber (red once the car is over its limit), with the distance to it counting
/// down under it — so a glance at the road ahead says "speed camera, 0.2 mi" without a banner
/// over the map.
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
            .padding(isAhead ? 2.5 : 0)
            .background {
                if isAhead {
                    RoundedRectangle(cornerRadius: corner + 2.5, style: .continuous).fill(ringColor)
                }
            }
            // Hung under the sign rather than stacked with it, so the annotation's centre (the
            // camera's spot) stays the sign's centre and the sign doesn't jump when it appears.
            .overlay(alignment: .bottom) {
                if let distance {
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
                        .padding(.top, 3)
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

    @ViewBuilder private var sign: some View {
        switch camera.type {
        case .redLight:
            redLightSign
        case .trafficCamera:
            Image(systemName: glyph)
                .font(.system(size: side * 0.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: side, height: side)
                .background(camera.type.tint.gradient, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.white, lineWidth: 1.5) }
        case .fixedRadar, .averageSpeed, .speedTrap, .tollGantry, .tollBooth:
            plaque
        }
    }

    /// White with a dark edge, like the limit sign it sits beside: the camera, then the limit.
    private var plaque: some View {
        VStack(spacing: 0) {
            Image(systemName: glyph)
                .font(.system(size: side * 0.46, weight: .bold))
                .foregroundStyle(glyphColor)
                .frame(width: side, height: side)
            if let caption = limitNumber ?? (camera.type.isToll ? "TOLL" : nil) {
                Rectangle().fill(.black.opacity(0.85)).frame(width: side * 0.72, height: 1)
                Text(caption)
                    .font(.system(size: side * (camera.type.isToll ? 0.3 : 0.5), weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.black)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(width: side, height: side * 0.62)
            }
        }
        .frame(width: side)
        .background(.white, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.black, lineWidth: 1.5) }
    }

    /// A signal housing with its red lamp lit and a camera beside it: one shape, read at once
    /// as "red-light camera", nothing like the speed plaque.
    private var redLightSign: some View {
        HStack(spacing: side * 0.1) {
            VStack(spacing: side * 0.07) {
                Circle().fill(Color(red: 1, green: 0.23, blue: 0.19))
                Circle().fill(.white.opacity(0.22))
                Circle().fill(.white.opacity(0.22))
            }
            .frame(width: side * 0.2)
            Image(systemName: "camera.fill")
                .font(.system(size: side * 0.42, weight: .bold))
                .foregroundStyle(.white)
        }
        .padding(.horizontal, side * 0.17)
        .frame(height: side)
        .fixedSize()
        .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: corner, style: .continuous).stroke(.white, lineWidth: 1.5) }
    }

    private var glyphColor: Color {
        switch camera.type {
        case .speedTrap: Color(red: 0.85, green: 0.1, blue: 0.1)
        case .tollGantry, .tollBooth: Color(red: 0.25, green: 0.2, blue: 0.75)
        default: .black
        }
    }

    private var glyph: String {
        switch camera.type {
        case .speedTrap: "light.beacon.max.fill"
        case .averageSpeed: "timer"
        case .tollGantry, .tollBooth: "dollarsign"
        case .trafficCamera: "video.fill"
        case .fixedRadar, .redLight: "camera.fill"
        }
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
                text += camera.type.isToll ? ", passing now" : ", in its zone now"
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
