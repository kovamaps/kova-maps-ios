import MapKit
import SwiftUI

struct DirectionsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var viewModel: DirectionsViewModel
    @Binding var detent: PresentationDetent
    // Kept for the existing sheet interface; detents stay fixed to avoid layout feedback.
    @Binding var contentHeight: CGFloat
    let onClose: () -> Void
    let onStartNavigation: (RouteOption) -> Void
    /// This card is itself content of MapScreen's outer search sheet, so its own AddStop/Steps
    /// sheets can't be presented with a `.sheet` attached here — SwiftUI doesn't reliably present
    /// a sheet from inside content that's already sheet-presented (observed on Xcode 27 beta:
    /// the nested sheet silently never appears). MapScreen owns those sheets instead; these just
    /// ask it to show them.
    let onAddStop: () -> Void
    let onShowSteps: (RouteOption) -> Void
    let onShowConnectionLab: () -> Void

    var isWideLayout = false

    @Namespace private var modeNamespace
    @State private var showsTiming = false
    @State private var showsStops = false
    @State private var transitPreference: MapboxTransitTradeoffs.Preference = .fastest
    @State private var arriveBy = false
    @State private var chosenTime = Date().addingTimeInterval(3600)

    private var isExpanded: Bool { detent == .large || isWideLayout }
    private var isCollapsed: Bool { detent == .directionsCollapsed && !isWideLayout }

    var body: some View {
        VStack(spacing: 8) {
            header
            if !isCollapsed {
                modePicker
                if isExpanded || dynamicTypeSize.isAccessibilitySize {
                    ScrollView { contentStack }
                        .scrollIndicators(.hidden)
                        .scrollBounceBehavior(.basedOnSize)
                } else {
                    compactRoutes
                }
                if let route = viewModel.selectedRoute, !viewModel.isCalculating {
                    primaryAction(route)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 8)
        .onChange(of: dynamicTypeSize, initial: true) { _, size in
            if size.isAccessibilitySize { detent = .large }
        }
    }

    private func primaryAction(_ route: RouteOption) -> some View {
        HStack(spacing: 10) {
            Button { onShowSteps(route) } label: {
                Image(systemName: "list.bullet")
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16))
            .accessibilityLabel("Route details")
            Button { onStartNavigation(route) } label: {
                HStack {
                    Image(systemName: viewModel.mode == .transit ? "tram.fill" : "location.fill")
                    Text(viewModel.mode == .transit ? "Start journey" : "Start route")
                    Spacer(minLength: 4)
                    Image(systemName: "arrow.up.right")
                }
                .font(.headline)
                .padding(.horizontal, 18)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(.white)
                .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("goButton")
        }
    }

    @ViewBuilder private var compactRoutes: some View {
        if viewModel.isCalculating {
            ProgressView("Finding your way…").frame(maxWidth: .infinity, minHeight: 100)
        } else if let error = viewModel.errorMessage {
            errorView(error)
        } else if !displayedRoutes.isEmpty {
            VStack(spacing: 8) {
                HStack {
                    Button { detent = .large } label: {
                        Label("\(displayedRoutes.count) route\(displayedRoutes.count == 1 ? "" : "s")", systemImage: "chevron.up")
                    }
                    .font(.caption.weight(.semibold))
                    Spacer()
                    if viewModel.mode == .transit { transitPreferencePicker }
                    else { optionsMenu }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(displayedRoutes) { option in
                            routeChoice(option)
                                .containerRelativeFrame(.horizontal, count: displayedRoutes.count == 1 ? 1 : 2, spacing: 8)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("routePager")
            }
        }
    }

    private func routeChoice(_ option: RouteOption) -> some View {
        let selected = option.id == viewModel.selectedRoute?.id
        return Button {
            Haptics.select()
            viewModel.select(option)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(option.shortDuration).font(.title3.bold()).monospacedDigit()
                    Spacer(minLength: 2)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.teal : Color.secondary)
                }
                Text(viewModel.mode == .transit ? MapboxJourneyTimeline.arrival(for: option) : "\(arrivalTime(option)) · \(option.formattedDistance)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if viewModel.mode == .transit {
                    HStack(spacing: 4) {
                        ForEach(Array(option.transitSteps.prefix(3).enumerated()), id: \.offset) { _, step in
                            LineBadge(step: step)
                        }
                        if let fare = option.fare { Text(fare).font(.caption2) }
                    }
                } else {
                    Text(option.hasTraffic ? "Traffic on route" : (option.requiresWalking ? "Includes walking" : (option.passesReportedIncident ? "Reported incident" : (isFastest(option) ? "Fastest route" : option.summary))))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(option.hasTraffic || option.passesReportedIncident ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Color.teal.opacity(0.10) : Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(selected ? Color.teal : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var contentStack: some View {
        VStack(spacing: 12) {
            DisclosureGroup(isExpanded: $showsStops) {
                endpointsCard
                optimizeStopsRow
            } label: {
                Label(viewModel.stops.isEmpty ? "Trip stops" : "Trip stops · \(viewModel.stops.count) added", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                    .font(.subheadline.weight(.medium))
            }
            .tint(.secondary)
            if showsTiming {
                // Grouped and given a transition on purpose: three bare controls appearing
                // instantly in the middle of the card shoved everything below them down a step,
                // which reads as a glitch rather than a panel opening.
                VStack(spacing: 10) {
                    Picker("Timing", selection: $arriveBy) {
                        Text("Leave at").tag(false)
                        Text("Arrive by").tag(true)
                    }
                    .pickerStyle(.segmented)

                    DatePicker("Travel time", selection: $chosenTime, in: Date()...)
                        .datePickerStyle(.compact)

                    Button("Apply Time") {
                        viewModel.departureDate = arriveBy ? nil : chosenTime
                        viewModel.arrivalDate = arriveBy ? chosenTime : nil
                        showsTiming = false
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                }
                .padding(12)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if viewModel.isCalculating {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            } else if let errorMessage = viewModel.errorMessage {
                errorView(errorMessage)
            } else if !viewModel.routeOptions.isEmpty {
                if viewModel.mode == .transit {
                    transitList
                } else if isExpanded {
                    routeList
                } else {
                    pagedRoutes
                }
            }
        }
        .padding(.bottom, 4)
    }

    // MARK: Header

    /// Destination stays visible while routes and details scroll below it.
    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.destinationTitle).font(.headline).lineLimit(1)
                Button { showsStops = true; detent = .large } label: {
                    HStack(spacing: 4) {
                        Text("From My Location")
                        if !viewModel.stops.isEmpty { Text("· \(viewModel.stops.count) stops") }
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit trip stops")
            }
            Spacer(minLength: 0)
            if isExpanded || viewModel.mode == .transit { optionsMenu }
            Button(action: onClose) { headerCircleIcon("xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close directions")
                .accessibilityIdentifier("closeDirectionsButton")
        }
    }

    /// Apple keeps route preferences behind the "Options" chip under the title rather than as a
    /// row in the card. The chip names the active preference so it's obvious when one is on.
    private var optionsMenu: some View {
        Menu {
            if viewModel.mode == .automobile {
            Section("Avoid on driving routes") {
                Toggle("Tolls", isOn: $viewModel.avoidTolls)
                Toggle("Highways", isOn: $viewModel.avoidHighways)
                Text("Ferry avoidance is unavailable.")
            }
            }
            Section("Timing") {
                Button("Choose departure or arrival time…") {
                    detent = .large
                    showsTiming = true
                }
                // A quick way to set departure time. A more robust UI would use a DatePicker in a sheet.
                Button("Leave Now") {
                    viewModel.departureDate = nil
                    viewModel.arrivalDate = nil
                }
                Button("Leave in 1 hour") {
                    viewModel.departureDate = Date().addingTimeInterval(3600)
                    viewModel.arrivalDate = nil
                }
                Button("Leave tomorrow morning") {
                    if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()),
                       let morning = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) {
                        viewModel.departureDate = morning
                        viewModel.arrivalDate = nil
                    }
                }
            }
        } label: {
            Label(viewModel.hasAvoidPreferences ? viewModel.avoidSummary : (viewModel.departureDate != nil || viewModel.arrivalDate != nil ? "Scheduled" : "Options"), systemImage: "slider.horizontal.3")
                .font(.caption.weight(.medium))
                .foregroundStyle(.blue)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(.blue.opacity(0.15), in: Capsule())
        }
        .accessibilityIdentifier("avoidMenu")
    }

    private func headerCircleIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .scaledFont(size: 17, weight: .semibold, relativeTo: .subheadline)
            .foregroundStyle(.primary)
            // Apple's share/close buttons are noticeably chunkier than ours were, and they're
            // glass rather than a flat material disc — on a dark map the material read as a
            // solid black circle instead of picking up what's behind it.
            .frame(width: 44, height: 44)
            .glassEffect(.regular.interactive(), in: Circle())
    }

    private var shareSummary: String {
        if let route = viewModel.selectedRoute {
            return "\(viewModel.destinationTitle) — \(route.shortDuration), \(route.formattedDistance)"
        }
        return viewModel.destinationTitle
    }

    /// One continuous pill housing all the mode icons, with a sliding dark highlight behind the
    /// selected one — matching Apple Maps' segmented mode control instead of separate chips.
    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(DirectionsViewModel.Mode.allCases, id: \.self) { mode in
                ModeButton(mode: mode, isSelected: viewModel.mode == mode, namespace: modeNamespace) {
                    guard viewModel.mode != mode else { return }
                    Haptics.select()
                    viewModel.mode = mode
                }
            }
        }
        .padding(3)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityIdentifier("directionsModePicker")
    }

    // MARK: Endpoints

    private var endpointsCard: some View {
        ZStack(alignment: .leading) {
            // Vertical connecting line linking origin, intermediate stops, and destination
            VStack(spacing: 0) {
                Spacer().frame(height: 28)
                Rectangle()
                    .fill(Color.secondary.opacity(0.35))
                    .frame(width: 2)
                Spacer().frame(height: 28)
            }
            .padding(.leading, 23)

            VStack(spacing: 0) {
                endpointRow(
                    symbol: "arrow.triangle.turn.up.right.circle.fill",
                    symbolColor: .blue,
                    text: "My Location",
                    isPlaceholder: false
                )
                
                ForEach(Array(viewModel.stops.enumerated()), id: \.element.id) { index, stop in
                    Divider().padding(.leading, 44)
                    endpointRow(
                        symbol: "mappin.circle.fill",
                        symbolColor: .orange,
                        text: stop.title,
                        isPlaceholder: false,
                        // Only a row that can actually move gets the grip — previously every row
                        // showed one and none of them did anything.
                        showReorder: viewModel.stops.count > 1,
                        reorder: viewModel.stops.count > 1
                            ? (
                                canMoveUp: index > 0,
                                canMoveDown: index < viewModel.stops.count - 1,
                                moveUp: { viewModel.moveStops(fromOffsets: IndexSet(integer: index), toOffset: index - 1) },
                                moveDown: { viewModel.moveStops(fromOffsets: IndexSet(integer: index), toOffset: index + 2) }
                              )
                            : nil
                    ) {
                        viewModel.removeStop(stop)
                    }
                }
                
                Divider().padding(.leading, 44)
                endpointRow(
                    symbol: "mappin.circle.fill",
                    symbolColor: .red,
                    text: viewModel.destinationTitle,
                    isPlaceholder: false
                )
                
                // Only driving supports waypoints — walking/transit routing can't
                // honour a stop in the middle, and Apple leaves the row out in those modes too.
                // Dropping it in transit also buys the route card the height it needs: with Add
                // Stop present the card overflowed the sheet, and an overflowing top-aligned
                // stack clips its header, which is what put the grabber through the "Directions"
                // title.
                if viewModel.mode == .automobile {
                    Divider().padding(.leading, 44)
                    Button {
                        onAddStop()
                    } label: {
                        endpointRow(
                            symbol: "plus.circle.fill",
                            symbolColor: .blue,
                            text: "Add Stop",
                            isPlaceholder: true,
                            showMic: true
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Offered only once there's more than one stop to reorder, and only for driving — the same
    /// condition Add Stop appears under. Sits under the endpoint list rather than inside it so it
    /// reads as an action on the list, not another place to go.
    @ViewBuilder
    private var optimizeStopsRow: some View {
        if viewModel.mode == .automobile, viewModel.stops.count > 1 {
            VStack(spacing: 6) {
                Button {
                    Haptics.tap()
                    Task { await viewModel.optimizeStopOrder() }
                } label: {
                    HStack(spacing: 6) {
                        if viewModel.isOptimizingStops {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.trianglehead.swap")
                        }
                        Text(viewModel.isOptimizingStops ? "Working out the best order…" : "Optimize Stop Order")
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.blue.opacity(0.15), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isOptimizingStops)
                .accessibilityIdentifier("optimizeStopsButton")

                if let notice = viewModel.stopOrderNotice {
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: viewModel.isOptimizingStops)
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: viewModel.stopOrderNotice)
        }
    }

    private func endpointRow(
        symbol: String,
        symbolColor: Color,
        text: String,
        isPlaceholder: Bool,
        showMic: Bool = false,
        showReorder: Bool = false,
        /// Supplied only for rows that can genuinely move, which drives whether the grip is
        /// interactive at all.
        reorder: (canMoveUp: Bool, canMoveDown: Bool, moveUp: () -> Void, moveDown: () -> Void)? = nil,
        onRemove: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 12) {
            // Measured against Apple's card: their endpoint glyphs are noticeably larger than
            // ours were, which is most of why our rows read as thinner than theirs.
            Image(systemName: symbol)
                .scaledFont(size: 24, weight: .semibold, relativeTo: .title2)
                .foregroundStyle(symbolColor)
                .frame(width: 28, height: 28)

            Text(text)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isPlaceholder ? .blue : .primary)
                .lineLimit(1)

            Spacer()

            if showMic {
                Image(systemName: "mic.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
            }

            if showReorder, let reorder {
                // The grip is a real control now. Apple uses drag-to-reorder here; this is a
                // menu instead because these rows live in a plain VStack rather than a List,
                // and a discoverable menu beats a grip that silently does nothing.
                Menu {
                    Button("Move Up", systemImage: "arrow.up") { reorder.moveUp() }
                        .disabled(!reorder.canMoveUp)
                    Button("Move Down", systemImage: "arrow.down") { reorder.moveDown() }
                        .disabled(!reorder.canMoveDown)
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Reorder \(text)")
            }

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        // Without this the row's hit region collapses to just its text — the accessibility frame
        // came back 19.8pt tall for a ~40pt row, and taps on "Add Stop" never reached the button.
        .contentShape(Rectangle())
    }

    // MARK: Drive / Walk / Transit — route options

    /// At rest the card shows one route at a time; swiping sideways moves through the
    /// alternates and re-highlights the matching line on the map, like Apple Maps.
    private var pagedRoutes: some View { compactRoutes }

    private var routeList: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Choose your route").font(.headline)
                Spacer()
                ShareLink(item: shareSummary) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share directions")
            }
            ForEach(displayedRoutes) { option in routeChoice(option) }
        }
        .accessibilityIdentifier("routeList")
    }

    private func arrivalTime(_ option: RouteOption) -> String {
        let arrival = viewModel.arrivalDate ?? (viewModel.departureDate ?? Date()).addingTimeInterval(option.travelTime)
        return Formatters.bareClockTime.string(from: arrival)
    }

    private func isFastest(_ option: RouteOption) -> Bool {
        viewModel.routeOptions.first?.id == option.id
    }

    private var displayedRoutes: [RouteOption] {
        viewModel.mode == .transit
            ? MapboxTransitTradeoffs.ranked(viewModel.routeOptions, by: transitPreference)
            : viewModel.routeOptions
    }

    private var transitPreferencePicker: some View {
        Picker("Prioritize", selection: $transitPreference) {
            ForEach(MapboxTransitTradeoffs.Preference.allCases) { preference in
                Text(preference.rawValue).tag(preference)
            }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("transitPriorityPicker")
        .onChange(of: transitPreference) { _, _ in
            if let best = displayedRoutes.first { viewModel.select(best) }
        }
    }

    // MARK: Transit — journey timeline

    private var transitList: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let option = viewModel.selectedRoute {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(option.shortDuration).font(.title2.bold())
                        Spacer(minLength: 4)
                        transitPreferencePicker
                    }
                    Text([option.departureText, MapboxJourneyTimeline.arrival(for: option)]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    JourneyShapeStrip(option: option, compact: false, onTransfer: onShowConnectionLab)
                    if isExpanded {
                        Button("Journey details", systemImage: "list.bullet") { onShowSteps(option) }
                            .tint(.teal)
                        if let fare = option.fare { Text(fare).font(.caption) }
                        ForEach(MapboxConnectionLab.connections(for: option)) { connection in
                            Button { onShowConnectionLab() } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label("\(connection.arrivingLine) → \(connection.departingLine)",
                                          systemImage: "arrow.triangle.branch")
                                    Text(connection.departureStop)
                                    Text(cushionLabel(connection))
                                }.font(.subheadline)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens Connection Lab to test a delay")
                        }
                    } else {
                        Button("Journey details & alternatives", systemImage: "chevron.up") { detent = .large }
                            .font(.caption).tint(.teal)
                    }
                }
                .padding(12)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            }
            if isExpanded {
                HStack {
                    Text("Alternatives").font(.headline)
                    Spacer()
                    Button("Connection Lab", action: onShowConnectionLab).font(.caption)
                }
                ForEach(displayedRoutes) { option in
                    Button {
                        Haptics.select()
                        viewModel.select(option)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 5) {
                                ForEach(Array(option.transitSteps.enumerated()), id: \.offset) { _, step in
                                    LineBadge(step: step)
                                }
                                Text(MapboxTransitTradeoffs.walkingMinutes(option).map { "\($0) min walk" } ?? "? walk")
                                    .accessibilityLabel(MapboxTransitTradeoffs.walkingMinutes(option).map { "\($0) minutes walking" } ?? "Walking duration unavailable")
                                Spacer(minLength: 0)
                                Text(option.departureText ?? "Departure ?")
                            }.font(.caption)
                            JourneyShapeStrip(option: option, compact: true, onTransfer: {})
                            Text(MapboxTransitTradeoffs.summary(option, among: viewModel.routeOptions))
                                .font(.caption2).foregroundStyle(.secondary)
                            HStack {
                                Text("\(option.shortDuration) · \(MapboxJourneyTimeline.arrival(for: option))")
                                Spacer(minLength: 0)
                                if let tag = MapboxTransitTradeoffs.arrivalTag(option, among: viewModel.routeOptions) {
                                    Text(tag)
                                }
                            }.font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14)
                            .stroke(option.id == viewModel.selectedRoute?.id ? Color.teal : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(option.id == viewModel.selectedRoute?.id ? .isSelected : [])
                    .accessibilityHint("Select this journey")
                }
            }
        }
    }

    private func cushionLabel(_ connection: MapboxConnectionLab.Connection) -> String {
        guard let cushion = connection.cushion(delayMinutes: 0) else {
            return "Scheduled cushion unavailable"
        }
        if cushion < 0 { return "\(MapboxConnectionLab.duration(cushion)) short after walking" }
        return "\(MapboxConnectionLab.duration(cushion)) scheduled cushion after walking"
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 20)
    }
}

// MARK: - Journey strip

private struct JourneyShapeStrip: View {
    let option: RouteOption
    let compact: Bool
    let onTransfer: () -> Void
    @ScaledMetric(relativeTo: .caption) private var stripHeight = 58.0

    var body: some View {
        let segments = MapboxJourneyTimeline.segments(for: option)
        GeometryReader { geometry in
            let gap = min(4.0, geometry.size.width / Double(max(1, segments.count * 2)))
            let widths = MapboxJourneyTimeline.widths(segments.map(\.seconds),
                available: max(0, geometry.size.width - Double(max(0, segments.count - 1)) * gap),
                minimum: compact ? 24 : 48)
            HStack(spacing: gap) {
                ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                    if case .transfer = segment.kind, !compact {
                        Button(action: onTransfer) { cell(segment, width: widths[index], crowded: segments.count > 5) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens Connection Lab")
                    } else {
                        cell(segment, width: widths[index], crowded: segments.count > 5)
                    }
                }
            }
        }
        .frame(height: compact ? 22 : stripHeight)
    }

    private func cell(_ segment: MapboxJourneyTimeline.Segment, width: Double, crowded: Bool) -> some View {
        VStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 5)
                .fill(color(segment))
                .frame(height: 22)
                .overlay {
                    Group {
                        switch segment.kind {
                        case .ride(let index): Text(option.transitSteps[index].displayLine).bold()
                        case .walk: Image(systemName: "figure.walk")
                        case .transfer: Image(systemName: "hourglass")
                        case .arrive: Image(systemName: "flag.checkered")
                        }
                    }
                    .font(.caption2).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.3)
                    .frame(maxWidth: max(0, width - 2))
                }
            if !compact {
                Text(crowded && !isRide(segment) ? (label(segment) == "?" ? "?" : "…") : label(segment))
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.4)
            }
        }
        .frame(width: width, height: compact ? 22 : stripHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel(segment))
    }

    private func isRide(_ segment: MapboxJourneyTimeline.Segment) -> Bool {
        if case .ride = segment.kind { return true }
        return false
    }

    private func color(_ segment: MapboxJourneyTimeline.Segment) -> Color {
        switch segment.kind {
        case .ride(let index): option.transitSteps[index].tintColor
        case .walk: .secondary
        case .transfer: .teal
        case .arrive: .primary
        }
    }

    private func label(_ segment: MapboxJourneyTimeline.Segment) -> String {
        if case .arrive = segment.kind { return "Arrive" }
        return MapboxJourneyTimeline.durationLabel(segment.seconds)
    }

    private func accessibilityLabel(_ segment: MapboxJourneyTimeline.Segment) -> String {
        let name: String
        switch segment.kind {
        case .ride(let index): name = "Ride " + option.transitSteps[index].displayLine
        case .walk: name = "Walk"
        case .transfer: name = "Transfer, scheduled wait"
        case .arrive: return MapboxJourneyTimeline.arrival(for: option)
        }
        return name + ", " + (label(segment) == "?" ? "duration unavailable" : label(segment))
    }
}

struct LineBadge: View {
    let step: TransitStep

    var body: some View {
        let bg = step.tintColor
        let line = step.displayLine
        let isSingleOrDouble = line.count <= 2

        if step.isSubway && isSingleOrDouble {
            Text(line)
                .scaledFont(size: 13, weight: .bold, design: .rounded, relativeTo: .footnote)
                .foregroundStyle(.white)
                .frame(width: 22, height: 22, alignment: .center)
                .background(bg, in: Circle())
        } else {
            Text(line)
                .scaledFont(size: 12, weight: .bold, relativeTo: .caption)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .frame(height: 22, alignment: .center)
                .background(bg, in: Capsule())
        }
    }
}

// MARK: - Shared

private struct ModeButton: View {
    let mode: DirectionsViewModel.Mode
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: mode.symbolName).font(.system(size: 16, weight: .semibold))
                Text(mode.label).font(.caption2.weight(.semibold))
            }
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                // Selected reads as the foreground colour against a raised white segment, the
                // way UISegmentedControl does it; unselected sits back in secondary.
                .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.55))
                .background {
                    if isSelected {
                        Capsule()
                            // `secondarySystemGroupedBackground` is near-black in dark mode, which
                            // read as a solid black slab on the glass track. Apple's selected
                            // segment is a light translucent pill in dark mode and a solid white
                            // one in light mode, like UISegmentedControl.
                            .fill(Color(uiColor: UIColor { traits in
                                traits.userInterfaceStyle == .dark
                                    ? UIColor(white: 1, alpha: 0.22)
                                    : UIColor(white: 1, alpha: 0.95)
                            }))
                            .shadow(color: .black.opacity(0.10), radius: 2, y: 1)
                            .matchedGeometryEffect(id: "modeHighlight", in: namespace)
                    }
                }
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(mode.label)
        .accessibilityLabel(mode.label)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - Steps sheet

struct RouteStepsSheet: View {
    let destination: String
    let route: RouteOption
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(route.shortDuration).font(.title2.weight(.semibold))
                        Text("\(route.formattedETA) ETA · \(route.formattedDistance)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if route.steps.isEmpty {
                    Section {
                        Text("Turn-by-turn steps aren't available for this route.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } else {
                    Section("Steps") {
                        ForEach(route.steps) { step in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "arrow.turn.up.right").foregroundStyle(.blue).frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(step.instruction).font(.subheadline)
                                    Text(step.formattedDistance).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                Section {
                    Text("Tap GO to start turn-by-turn navigation with spoken directions.")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .navigationTitle("To \(destination)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
