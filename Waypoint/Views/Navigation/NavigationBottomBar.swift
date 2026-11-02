import SwiftUI

/// Bottom navigation card. Collapsed it's just arrival / min / mi; dragging or tapping expands it
/// into the destination row plus Add Stop, Share ETA, Report an Incident, Voice Controls, and
/// End trip.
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
    var onToggleMute: () -> Void = {}
    /// Reports the card's rendered height so the floating map buttons can sit right above it.
    var onHeightChange: (CGFloat) -> Void = { _ in }

    @State private var isExpanded = false

    var body: some View {
        VStack(spacing: 0) {
            summaryRow
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, isExpanded ? 12 : 14)

            if isExpanded {
                expandedContent
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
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

    /// Time left is the headline; arrival and distance share one quiet line under it.
    private var summaryRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(minutes) min")
                    .scaledFont(size: 30, weight: .bold, relativeTo: .title)
                    .foregroundStyle(.primary)
                Text("Arrive \(arrival) · \(distance)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                    .scaledFont(size: 16, weight: .bold, relativeTo: .body)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(Color.primary.opacity(0.08), in: Brand.smallTile)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
            .accessibilityIdentifier("navigationBottomBarToggle")
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
        }
    }

    private var expandedContent: some View {
        VStack(spacing: 12) {
            destinationRow

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                if isDriving {
                    actionRow(icon: "plus", tint: Brand.accent, title: "Add Stop", action: onAddStop)
                }
                shareETARow
                if isDriving {
                    actionRow(icon: "exclamationmark.bubble.fill", tint: Brand.warm, title: "Report", action: onReportIncident)
                }
                actionRow(icon: "list.bullet", tint: Brand.accent, title: "Details", action: onShowDetails)
                actionRow(
                    icon: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    tint: .secondary,
                    title: isMuted ? "Sound Off" : "Sound On",
                    action: onToggleMute
                )
                if isDriving {
                    actionRow(icon: "exclamationmark.bubble", tint: .secondary,
                              title: alertsOnly ? "Alerts Only" : "All Alerts",
                              action: onToggleAlertsOnly)
                }
            }

            Button(action: onEndRoute) {
                Text("End trip")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(Brand.warm, in: Brand.tile)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("endRouteButton")
        }
    }

    private var destinationRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "mappin")
                .scaledFont(size: 16, weight: .bold, relativeTo: .body)
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Brand.warm, in: Brand.smallTile)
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
                        .foregroundStyle(Brand.accent)
                        .frame(width: 38, height: 38)
                        .background(.quaternary, in: Brand.smallTile)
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
            actionTile(icon: "person.crop.circle.badge.plus", tint: Brand.accent, title: "Share ETA")
        }
        .buttonStyle(.plain)
    }

    private var shareText: String {
        "On my way to \(destinationName). ETA \(arrival) (\(minutes) min)."
    }

    private func actionRow(icon: String, tint: Color, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            actionTile(icon: icon, tint: tint, title: title)
        }
        .buttonStyle(.plain)
    }

    private func actionTile(icon: String, tint: Color, title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .scaledFont(size: 20, relativeTo: .title3)
                .foregroundStyle(tint)
                .frame(height: 26)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.07), in: Brand.tile)
        .contentShape(Brand.tile)
    }
}
