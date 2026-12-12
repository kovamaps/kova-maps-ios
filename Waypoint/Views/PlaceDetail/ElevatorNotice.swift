import SwiftUI

struct ElevatorNotice: View {
    let route: RouteOption
    let options: [RouteOption]
    let select: (RouteOption) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var snapshot: ElevatorOutages?

    var body: some View {
        let journey = ElevatorJourney(route.transitSteps)
        if !journey.stops.isEmpty || journey.unresolved {
            TimelineView(.periodic(from: .now, by: 5)) { context in
                if let snapshot, snapshot.expires > context.date {
                    let warnings = journey.warnings(snapshot.stations)
                    let alternate = warnings.isEmpty ? nil : options.first {
                        $0.id != route.id && ElevatorJourney($0.transitSteps).avoids(snapshot.stations)
                    }
                    ElevatorMessage(warnings: warnings, incomplete: snapshot.incomplete || journey.unresolved,
                                    alternate: alternate?.formattedDuration) {
                        if let alternate { select(alternate) }
                    }
                } else if snapshot != nil || journey.stops.isEmpty {
                    ElevatorMessage(warnings: [], incomplete: true, alternate: nil) {}
                } else {
                    Text("Checking MTA elevator status…").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .task(id: phase == .active && !journey.stops.isEmpty) {
                guard phase == .active, !journey.stops.isEmpty else { return }
                while !Task.isCancelled {
                    let latest = await ElevatorOutages.load()
                    guard !Task.isCancelled else { return }
                    snapshot = latest
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        }
    }
}

struct ElevatorMessage: View {
    let warnings: [String]
    let incomplete: Bool
    let alternate: String?
    let select: () -> Void

    var body: some View {
        if !warnings.isEmpty || incomplete {
            VStack(alignment: .leading, spacing: 5) {
                if !warnings.isEmpty {
                    Label("Elevator outage now", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.bold())
                    ForEach(warnings, id: \.self) { Text($0) }
                }
                if incomplete {
                    Text("Elevator status unavailable for some stops.")
                }
                if let alternate {
                    Text("Step-free access isn’t verified on the alternative.")
                    Button("View \(alternate) alternative", action: select)
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                        .accessibilityHint("Selects another route. Step-free access is unverified.")
                }
                Link("Check access with MTA", destination: URL(string: "https://www.mta.info/elevator-escalator-status")!)
                    .fontWeight(.semibold)
                    .frame(minHeight: 44)
            }
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .contain)
        }
    }
}
