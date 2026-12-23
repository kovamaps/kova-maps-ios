import SwiftUI

/// The incident picker during a drive: one small card of big tiles, centred over the map.
///
/// It was a system dialog. On a wide phone that became a tall popover of five full-width
/// buttons and a paragraph, which covered the speed limit sign, the trip bar and the bottom of
/// the turn banner. A driver picks one of five things; that fits in two rows.
struct IncidentReportCard: View {
    let isSharing: Bool
    /// The tiles offered: every kind, less Speed Trap where warning of police checks is illegal.
    var kinds: [ReportedIncident.Kind] = ReportedIncident.Kind.allCases
    let onPick: (ReportedIncident.Kind) -> Void
    let onClose: () -> Void

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    static func kinds(showsSpeedTraps: Bool) -> [ReportedIncident.Kind] {
        ReportedIncident.Kind.allCases.filter { showsSpeedTraps || $0 != .speedTrap }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Report an Incident")
                        .font(.headline)
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.bold))
                            .frame(width: 30, height: 30)
                            .glassEffect(.regular.interactive(), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                            .padding(-7)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("incidentReportClose")
                }

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(kinds, id: \.self) { kind in
                        Button {
                            onPick(kind)
                        } label: {
                            VStack(spacing: 6) {
                                Image(systemName: kind.symbol)
                                    .font(.title2)
                                    .frame(height: 30)
                                Text(kind.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .contentShape(RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
                        .accessibilityIdentifier("incidentReport-\(kind.rawValue)")
                    }
                }

                Text(isSharing
                     ? "Shared with nearby Kova Maps drivers and used to steer your route."
                     : "Steers your route around it. Sign in to share with other drivers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: 340)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26))
            .padding(.horizontal, 20)
            .accessibilityIdentifier("incidentReportCard")
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }
}
