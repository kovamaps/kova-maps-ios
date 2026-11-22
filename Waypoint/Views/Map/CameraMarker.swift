import SwiftUI

/// A camera on the driving map, drawn like a small road sign rather than a coloured dot: a
/// rounded tile with a camera on it, a corner badge for the kind (speed, red light, average
/// speed, toll, traffic), and the limit it enforces underneath when the data says.
struct CameraMarker: View {
    let camera: SpeedCamera
    var usesMiles = true

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: mainGlyph)
                    .scaledFont(size: 13, weight: .bold, relativeTo: .caption)
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(camera.type.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(.white, lineWidth: 1.5) }
                if camera.type == .redLight {
                    // A tiny traffic light, the same three lamps as the map's signal markers.
                    VStack(spacing: 1) {
                        Circle().fill(Color(red: 0.95, green: 0.22, blue: 0.2))
                        Circle().fill(Color(red: 1, green: 0.8, blue: 0.1))
                        Circle().fill(Color(red: 0.2, green: 0.8, blue: 0.35))
                    }
                    .frame(width: 3.5, height: 12)
                    .padding(.horizontal, 2)
                    .padding(.vertical, 1.5)
                    .background(Color(white: 0.1), in: Capsule())
                    .overlay { Capsule().stroke(.white, lineWidth: 1) }
                    .offset(x: 4, y: 4)
                } else if let badge {
                    Image(systemName: badge)
                        .font(.system(size: 7, weight: .heavy))
                        .foregroundStyle(camera.type.tint)
                        .frame(width: 13, height: 13)
                        .background(.white, in: Circle())
                        .offset(x: 4, y: 4)
                }
            }
            if let limit = limitNumber {
                Text(limit)
                    .font(.system(size: 9, weight: .heavy, design: .rounded))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.white, in: RoundedRectangle(cornerRadius: 3))
                    .overlay { RoundedRectangle(cornerRadius: 3).stroke(.black, lineWidth: 1) }
            }
        }
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// What the tile shows: a camera for everything that photographs, a dollar sign for a
    /// staffed plaza, a video camera for a live traffic feed, a beacon for a reported trap.
    private var mainGlyph: String {
        switch camera.type {
        case .speedTrap: "light.beacon.max.fill"
        case .tollBooth: "dollarsign"
        case .trafficCamera: "video.fill"
        case .fixedRadar, .redLight, .averageSpeed, .tollGantry: "camera.fill"
        }
    }

    private var badge: String? {
        switch camera.type {
        case .fixedRadar: "gauge.with.dots.needle.67percent"
        case .averageSpeed: "timer"
        case .tollGantry: "dollarsign"
        case .redLight, .speedTrap, .tollBooth, .trafficCamera: nil
        }
    }

    private var limitNumber: String? {
        guard let kph = camera.maxSpeedKph else { return nil }
        return usesMiles ? "\(Int((Double(kph) * 0.621371).rounded()))" : "\(kph)"
    }

    private var accessibilityText: String {
        var parts = [camera.type.title]
        if let name = camera.name { parts.append(name) }
        if let limit = camera.formattedLimit(usesMiles: usesMiles) { parts.append(limit) }
        return parts.joined(separator: ", ")
    }
}
