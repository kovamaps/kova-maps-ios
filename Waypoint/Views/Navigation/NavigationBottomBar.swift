import SwiftUI

/// Bottom navigation card. Collapsed it's just arrival / min / mi; dragging or tapping expands it
/// into the destination row plus Add Stop, Share ETA, Report an Incident, Voice Controls, and
/// End Route — matching Apple Maps' navigation sheet.
struct NavigationBottomBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let arrival: String
    let minutes: String
    let distance: String
    let destinationName: String
    var destinationPhone: String?
    var isMuted: Bool = false
    var isDriving = true
    var alertsOnly = false
    var onToggleAlertsOnly: () -> Void = {}
    let onEndRoute: () -> Void
    var onAddStop: () -> Void = {}
    var onShowDetails: () -> Void = {}
    var onReportIncident: () -> Void = {}
    var onReportSpeedTrap: () -> Void = {}
    var onToggleMute: () -> Void = {}
    /// Reports the card's rendered height so the floating map buttons can sit right above it.
    var onHeightChange: (CGFloat) -> Void = { _ in }

    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            summaryRow
                .padding(.horizontal, 18)
                .padding(.top, 24)
                .padding(.bottom, isExpanded ? 12 : 10)

            if isExpanded {
                expandedContent
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 34))
        .overlay(alignment: .top) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
            } label: {
                VStack(spacing: 0) {
                    Capsule().fill(.secondary.opacity(0.5)).frame(width: 36, height: 4)
                        .padding(.top, 10)
                    Spacer(minLength: 0)
                }
                .frame(width: 80, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
            .accessibilityIdentifier("navigationBottomBarToggle")
        }
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
        // Dragging can start anywhere on the card, but tap-to-expand belongs only to the
        // summary/grabber. Tapping a voice or route action must not also collapse its parent.
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onEnded { value in
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                        if value.translation.height < -40 { isExpanded = true }
                        else if value.translation.height > 40 { isExpanded = false }
                    }
                }
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newValue in
            onHeightChange(newValue)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("navigationBottomBar")
    }

    private var summaryRow: some View {
        HStack {
            stat(value: arrival, label: "arrival")
            Spacer()
            stat(value: minutes, label: "min")
            Spacer()
            stat(value: distanceValue, label: distanceUnit)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
        }
    }

    /// `distance` arrives already formatted with its unit ("0.4 mi"), so it gets split back apart
    /// to sit under the big number the way Apple stacks it. It used to be hardcoded to "mi",
    /// which was simply wrong on a phone set to kilometres.
    private var distanceParts: (value: String, unit: String) {
        let parts = distance.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return (distance, "") }
        return (String(parts[0]), String(parts[1]))
    }

    private var distanceValue: String { distanceParts.value }
    private var distanceUnit: String { distanceParts.unit }

    private func stat(value: String, label: String) -> some View {
        VStack(spacing: 0) {
            Text(value)
                .scaledFont(size: 26, weight: .semibold, relativeTo: .title2)
                .foregroundStyle(.primary)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var expandedContent: some View {
        VStack(spacing: 12) {
            destinationRow

            VStack(spacing: 0) {
                if isDriving {
                actionRow(icon: "plus", tint: .blue, title: "Add Stop", action: onAddStop)
                Divider().padding(.leading, 56)
                }
                shareETARow
                Divider().padding(.leading, 56)
                if isDriving {
                actionRow(icon: "exclamationmark.bubble.fill", tint: .red, title: "Report an Incident", action: onReportIncident)
                Divider().padding(.leading, 56)
                actionRow(icon: "light.beacon.max.fill", tint: .pink, title: "Report Speed Trap", action: onReportSpeedTrap)
                Divider().padding(.leading, 56)
                }
                actionRow(icon: "list.bullet", tint: .blue, title: "Details", action: onShowDetails)
                Divider().padding(.leading, 56)
                actionRow(
                    icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    tint: .secondary,
                    title: isMuted ? "Sound Off" : "Sound On",
                    action: onToggleMute
                )
                if isDriving {
                    actionRow(icon: "exclamationmark.bubble", tint: .secondary,
                              title: alertsOnly ? "Alerts Only: On" : "Alerts Only: Off",
                              action: onToggleAlertsOnly)
                }
            }
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))

            Button(action: onEndRoute) {
                Text("End Route")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(.red, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("endRouteButton")
        }
    }

    private var destinationRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "mappin.circle.fill")
                .scaledFont(size: 32, relativeTo: .title)
                .foregroundStyle(.white, .pink)
            Text(destinationName)
                .font(.title3)
                .lineLimit(1)
            Spacer()
            if let phone = destinationPhone, let url = URL(string: "tel:\(phone.filter { !$0.isWhitespace })") {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Image(systemName: "phone.fill")
                        .scaledFont(size: 17, relativeTo: .body)
                        .foregroundStyle(.blue)
                        .frame(width: 38, height: 38)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Real system share sheet with a one-time ETA snapshot — not the continuous live-location
    /// tracking Apple Maps' own Share ETA does, which needs a backend service and deep Messages
    /// integration we don't have. This shares where you're headed and when you'll get there,
    /// once, same as sharing any other piece of text.
    private var shareETARow: some View {
        ShareLink(item: shareText) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .scaledFont(size: 20, relativeTo: .title3)
                    .foregroundStyle(.green)
                    .frame(width: 30)
                Text("Share Current ETA")
                    .font(.title3)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var shareText: String {
        "On my way to \(destinationName). ETA \(arrival) (\(minutes) min)."
    }

    private func actionRow(icon: String, tint: Color, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .scaledFont(size: 20, relativeTo: .title3)
                    .foregroundStyle(tint)
                    .frame(width: 30)
                Text(title)
                    .font(.title3)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
