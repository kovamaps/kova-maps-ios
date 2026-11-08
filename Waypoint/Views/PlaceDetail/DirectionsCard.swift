import MapKit
import SwiftUI

struct DirectionsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var viewModel: DirectionsViewModel
    /// Read (not written) so the card knows whether it's been pulled to full height: at rest it
    /// pages through routes one at a time, expanded it lists them all, like Apple Maps.
    @Binding var detent: PresentationDetent
    /// Reports the card's actual content height so the sheet's middle detent can hug it exactly
    /// — Apple's own directions card ends right where its content does, with no dead space
    /// below the page dots the way a fixed `.medium` fraction would leave.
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

    @Namespace private var modeNamespace
    @State private var showsTiming = false
    @State private var transitPreference: MapboxTransitTradeoffs.Preference = .fastest
    @State private var arriveBy = false
    @State private var chosenTime = Date().addingTimeInterval(3600)

    private var isExpanded: Bool { detent == .large }
    private var isCollapsed: Bool { detent == .directionsCollapsed }

    var body: some View {
        VStack(spacing: 0) {
            // Header stays pinned so the close button is reachable at every detent height.
            header
                .padding(.horizontal)
                // Collapsed hugs its own content the way Apple's peek does. The 44pt clearance is
                // sized for the taller detents, where content sits below the header — leaving it
                // in place when there's nothing underneath is what left the dead band under
                // "Options".
                .padding(.top, isCollapsed ? 20 : (viewModel.mode == .transit ? 12 : 44))
                .padding(.bottom, isCollapsed ? 8 : 4)

            // A ScrollView always fills its container regardless of how tall its content
            // actually is — that's what left dead space below the route card at rest. Only
            // scroll once genuinely expanded (a long alternates/transit list can overflow);
            // at rest the content sizes itself and the sheet detent is measured to match it.
            // Collapsed shows the header and nothing else. The full card used to stay mounted at
            // this height, so ~400pt of content overflowed a short sheet and SwiftUI clipped the
            // top off — which is how the mode picker ended up jammed under the grabber with the
            // title, Options and close button pushed off screen entirely.
            if !isCollapsed {
                if isExpanded || dynamicTypeSize.isAccessibilitySize || viewModel.mode == .transit {
                    ScrollView {
                        contentStack
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    contentStack
                }
            }
        }
        .fixedSize(horizontal: false, vertical: isCollapsed || (!isExpanded && !dynamicTypeSize.isAccessibilitySize && viewModel.mode != .transit))
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.mode)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.selectedRouteID)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.isCalculating)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isExpanded)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: showsTiming)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isCollapsed)
        .onChange(of: dynamicTypeSize, initial: true) { _, size in
            if size.isAccessibilitySize { detent = .large }
        }
    }

    private var contentStack: some View {
        VStack(spacing: 12) {
            modePicker
            if viewModel.mode != .transit || isExpanded || viewModel.routeOptions.isEmpty {
                endpointsCard
            }
            optimizeStopsRow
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
        .padding(.horizontal)
        .padding(.bottom, 0)
    }

    // MARK: Header

    /// Share on the left, title + Options in the middle, close on the right — the same header
    /// Apple Maps keeps pinned whether the directions card is collapsed or expanded.
    private var header: some View {
        HStack(spacing: 12) {
            ShareLink(item: shareSummary) {
                headerCircleIcon("square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Share directions")

            Spacer(minLength: 0)

            VStack(spacing: 3) {
                Text("Directions")
                    .font(.headline)
                optionsMenu
            }
            .fixedSize()

            Spacer(minLength: 0)

            Button(action: onClose) {
                headerCircleIcon("xmark")
            }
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
            Text(viewModel.hasAvoidPreferences ? viewModel.avoidSummary : "Options")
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
    private var pagedRoutes: some View {
        TabView(selection: pagedSelection) {
            ForEach(displayedRoutes) { option in
                routeCard(option, isSelected: false)
                    .padding(.bottom, 14)
                    .tag(option.id)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: viewModel.routeOptions.count > 1 ? .always : .never))
        .indexViewStyle(.page(backgroundDisplayMode: .interactive))
        // Fixed on purpose: letting this fill the sheet stretched the TabView, which clipped the
        // route card and laid the page dots over it.
        //
        // The route card sits centred in this frame and the dots pin to its bottom, so making it
        // taller is what moves both down the card — measured against Apple, whose route card
        // ends ~70px lower and whose dots sit ~30px nearer the card's bottom edge than ours did.
        .frame(height: 140)
        .accessibilityIdentifier("routePager")
    }

    /// Swiping the pager is the same act as picking that route, so it drives the map selection.
    private var pagedSelection: Binding<RouteOption.ID> {
        Binding(
            get: { viewModel.selectedRoute?.id ?? viewModel.routeOptions.first?.id ?? UUID() },
            set: { newValue in
                guard let option = viewModel.routeOptions.first(where: { $0.id == newValue }) else { return }
                if viewModel.selectedRoute?.id != newValue {
                    Haptics.select()
                }
                viewModel.select(option)
            }
        )
    }

    /// Pulled to full height, every alternate is listed at once with the selected one outlined.
    private var routeList: some View {
        VStack(spacing: 12) {
            ForEach(viewModel.routeOptions) { option in
                Button {
                    viewModel.select(option)
                } label: {
                    routeCard(option, isSelected: option.id == viewModel.selectedRoute?.id)
                }
                .buttonStyle(.plain)
            }
        }
        .accessibilityIdentifier("routeList")
    }

    /// Big duration, ETA · distance, route label, and the GO button — matching Apple Maps (IMG_2274).
    private func routeCard(_ option: RouteOption, isSelected: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(option.shortDuration)
                        .scaledFont(size: 26, weight: .bold, relativeTo: .title)
                        .foregroundStyle(option.hasTraffic ? .orange : .primary)
                    if option.hasTraffic {
                        Image(systemName: "car.side.and.exclamationmark")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Text("\(option.formattedETA) ETA · \(option.formattedDistance)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                if viewModel.mode == .cycling, option.requiresWalking {
                    // Google's own step travel modes said so. Nothing here is inferred from the
                    // shape of the route — if it doesn't say walk, this row doesn't appear.
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.caption2)
                        Text("May require walking")
                            .font(.subheadline.weight(.regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.orange)
                } else if option.passesReportedIncident {
                    // Only ever set when every alternate goes through the reported problem, so
                    // this is "there's no way round it", not "we picked the bad one".
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                        Text("Passes a reported incident")
                            .font(.subheadline.weight(.regular))
                            .lineLimit(1)
                    }
                    .foregroundStyle(.orange)
                } else if isFastest(option) {
                    Text("Fastest")
                        .font(.subheadline.weight(.regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !option.summary.isEmpty {
                    Text(option.summary)
                        .font(.subheadline.weight(.regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            GoButton {
                viewModel.select(option)
                onStartNavigation(option)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(isSelected ? Color.blue : .clear, lineWidth: 2)
        )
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
                    Button { onStartNavigation(option) } label: {
                        Label("Start journey", systemImage: "arrow.up.right")
                            .font(.headline)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.teal)
                    .accessibilityIdentifier("goButton")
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
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
            }
            if isExpanded {
                Text("Alternatives").font(.headline)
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

private struct GoButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text("GO")
                .scaledFont(size: 20, weight: .bold, design: .rounded, relativeTo: .title2)
                .foregroundStyle(.white)
                .frame(width: 62, height: 62)
                .background(Color(red: 0.2, green: 0.82, blue: 0.35), in: RoundedRectangle(cornerRadius: 18))
                .shadow(color: Color.green.opacity(0.3), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("goButton")
    }
}

private struct ModeButton: View {
    let mode: DirectionsViewModel.Mode
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: mode.symbolName)
                .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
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
