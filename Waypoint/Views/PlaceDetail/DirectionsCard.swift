import MapKit
import SwiftUI

/// Waypoint's directions card, laid out as a "route deck".
///
/// Three ideas, measured against Apple Maps and Google Maps on iPhone Duo's closed screen:
///
/// 1. One line of header. "To <place>" is the title; closing, sharing and every option live in
///    two round buttons at its ends. The old three-line header (share / "Directions" / Options
///    chip / close) spent 90pt before the card said anything about the trip.
/// 2. The chosen route is the hero. Big duration, arrival and distance, the facts that matter
///    as chips (Fastest, traffic, fare, "via FDR Dr"), and one full-width Go button. Alternates
///    are a row of chips under it, so comparing routes is a glance, not a swipe through pages.
/// 3. Editing the trip is a row, not a box. "My Location → Empire State Building" with a chevron;
///    tapping it opens the endpoints editor with Add Stop. At rest on the closed screen the card
///    is about 330pt tall, which leaves the map and the route line in view.
///
/// On the open (wide) display the sheet docks as a panel, so the deck lists every alternate in
/// full and keeps the endpoints editor open.
struct DirectionsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The status rail's width on iPhone Duo's closed screen, measured once at the card's root.
    @Environment(\.horizontalSafeAreaInsets) private var safeAreaInsets
    /// Set only inside the closed Duo's inline card, whose pull takes every touch below full
    /// height: the hero reports where it is, so a sideways pull from it still switches routes.
    @Environment(\.routeSwipeRegion) private var routeSwipeRegion
    /// Which ride apps are installed, asked of `canOpenURL` on appearing and on each return to
    /// the foreground rather than on every redraw.
    @State private var installedRideApps: Set<RideProvider> = []
    @Bindable var viewModel: DirectionsViewModel
    @State private var listAtTop = true
    /// Whether the finger on the card has pulled it, so the button it began on stays unpressed.
    @State private var touchTravel = TouchTravel()
    @Binding var detent: PresentationDetent
    @Binding var contentHeight: CGFloat
    /// The sheet is a docked panel on iPhone Duo's open display; the deck uses the room.
    var isWideLayout = false
    let onClose: () -> Void
    let onStartNavigation: (RouteOption) -> Void
    let onAddStop: () -> Void
    let onShowSteps: (RouteOption) -> Void
    let onShowConnectionLab: () -> Void

    @Namespace private var modeNamespace
    @State private var offlineService = OfflineMapsService.shared
    @State private var offlineRouteID: RouteOption.ID?
    @State private var offlineRegionID: String?
    @State private var offlineNotice: String?
    @State private var showsOfflineNotice = false
    /// The ride row that didn't open (app link and its universal link, or the App Store page),
    /// for the Try Again alert, with the trip it was tapped for.
    @State private var failedRide: FailedRide?
    /// Whether the Try Again alert is up. Kept apart from `failedRide`, which the alert's own
    /// dismissal (tapping Try Again) must not clear: a second failure sets it again while the
    /// first alert is still going away, and the alert has to come back for it.
    @State private var showsFailedRide = false
    /// A row's link is being handed to iOS: a second tap meanwhile is ignored rather than
    /// opening twice (and failing twice into two alerts).
    @State private var isOpeningRide = false
    /// Counts ride attempts, so a failure only presents its alert while it's still the latest.
    @State private var rideAttempt = 0
    /// A Try Again tapped while its row was waiting on the pickup's country: opened as soon as
    /// the row is ready, for the same preview, or dropped with it.
    @State private var retryWhenReady: FailedRide?
    #if DEBUG
    /// UI tests only (`-WaypointRideInstalled`): the scheme of every link a ride row handed to
    /// iOS, in order, exposed as the ride rows' accessibility value so a test can see what a tap
    /// or a Try Again really did. Never set otherwise, so VoiceOver never reads it.
    @State private var rideAttemptLog: [String] = []
    private static let logsRideAttempts = UserDefaults.standard.string(forKey: "WaypointRideInstalled") != nil
    #endif

    private struct FailedRide {
        /// One per failed attempt, so a delayed presentation shows only its own failure.
        let id = UUID()
        let link: RideLink
        let trip: RideRequest
        /// `DirectionsViewModel.ridePreviewID` when the row was drawn.
        let preview: Int
    }
    @State private var showsTiming = false
    @State private var transitPreference: MapboxTransitTradeoffs.Preference = .fastest
    @State private var arriveBy = false
    @State private var chosenTime = Date().addingTimeInterval(3600)

    private var isExpanded: Bool { detent == .large || isWideLayout }
    private var isCollapsed: Bool { detent == .directionsCollapsed && !isWideLayout }
    /// The full list only when the card is pulled up to full height. The open Duo's docked card
    /// counts as expanded for everything else, but at rest it uses the same capsule route chips
    /// as the iPhone card, not a list of squarer cards.
    private var listsAlternates: Bool { detent == .large && !isWideLayout }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal)
                // Pulled to full height the card's top rows sit level with the status cluster;
                // they step left by the rail's width (inside the bleed, or the two cancel out).
                // At rest the rail is above the card.
                .padding(.trailing, isExpanded ? safeAreaInsets.trailing : 0)
                .bleedsThroughHorizontalSafeArea()
                .padding(.top, isCollapsed ? 18 : 22)
                .padding(.bottom, isCollapsed ? 10 : 4)

            if !isCollapsed {
                if isExpanded || dynamicTypeSize.isAccessibilitySize {
                    ScrollView {
                        deck
                    }
                    .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top <= 1 } action: { _, top in
                        listAtTop = top
                    }
                    .preference(key: RouteListAtTop.self, value: listAtTop)
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    deck
                }
            }
        }
        .gesture(TouchTravelReader(travel: touchTravel))
        .fixedSize(horizontal: false, vertical: isCollapsed || (!isExpanded && !dynamicTypeSize.isAccessibilitySize))
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.mode)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.selectedRouteID)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.isCalculating)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isExpanded)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: showsTiming)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.showsStopEditor)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isCollapsed)
        .alert(
            "Couldn't open \(failedRide?.link.provider.name ?? "the ride app")",
            isPresented: Binding(get: { showsFailedRide && failedRide != nil }, set: { showsFailedRide = $0 }),
            presenting: failedRide
        ) { failed in
            Button("Try Again") {
                if rideLinks.contains(where: { $0.provider == failed.link.provider && $0.isPending }) {
                    // Waiting on where the rider is: opens once that's confirmed, if that's soon.
                    // A wait of more than a few seconds drops it, so Lyft never opens minutes
                    // later without a tap.
                    retryWhenReady = failed
                    let waiting = failed.id
                    Task {
                        try? await Task.sleep(for: .seconds(10))
                        if retryWhenReady?.id == waiting { retryWhenReady = nil }
                    }
                } else {
                    openRide(failed.link, for: failed.trip, preview: failed.preview, fromAlert: true)
                }
            }
            Button("Cancel", role: .cancel) { failedRide = nil }
        } message: { failed in
            let link = failed.link
            Text(link.opensApp
                 ? "The \(link.provider.name) app didn't open. Try again, or open \(link.provider.name) yourself."
                 : "The App Store didn't open. Check your connection and try again.")
        }
        // Which ride apps are installed is asked on appearing and on every return to the app
        // (one may have been installed from a Get row meanwhile). The app-wide notification,
        // rather than `scenePhase`, which sheet content doesn't reliably see change.
        .onAppear { refreshInstalledRideApps() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshInstalledRideApps()
            // A country lookup that failed offline is retried once the phone is back.
            viewModel.appDidBecomeActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            viewModel.appDidEnterBackground()
            // Never opened from the background, nor waiting there to open on return.
            retryWhenReady = nil
        }
        // A Try Again is for the trip it failed on: a new destination or leaving Ride drops it.
        // The drop-off's country arriving from its lookup isn't a new trip.
        .onChange(of: viewModel.rideRequest?.trip) { failedRide = nil; retryWhenReady = nil }
        .onChange(of: viewModel.mode) { failedRide = nil; retryWhenReady = nil }
        // So is a row that has changed under it: a failed Get whose app has since been installed
        // now reads Open, and its Try Again would do nothing (Get never sends the trip).
        .onChange(of: rideLinks) { _, rows in
            // A row that only went pending (the rider moved, GPS jumped) is the same row: the
            // alert stays, and its Try Again opens once the country is confirmed.
            if let failed = failedRide, !rows.contains(where: {
                $0.provider == failed.link.provider && $0.url == failed.link.url && $0.opensApp == failed.link.opensApp
            }) { failedRide = nil }
            // The provider gone from the rows (its pickup country ruled it out): nothing to wait for.
            if let waiting = retryWhenReady, !rows.contains(where: { $0.provider == waiting.link.provider }) {
                retryWhenReady = nil
            }
            if let waiting = retryWhenReady,
               let row = rows.first(where: { $0.provider == waiting.link.provider && $0.url == waiting.link.url }),
               !row.isPending {
                retryWhenReady = nil
                openRide(row, for: waiting.trip, preview: waiting.preview)
            }
        }
        .alert("Offline Maps", isPresented: $showsOfflineNotice) {
            Button("OK", role: .cancel) { }
        } message: { Text(offlineNotice ?? "") }
        .onChange(of: dynamicTypeSize, initial: true) { _, size in
            if size.isAccessibilitySize { detent = .large }
        }
    }

    /// A button's action, dropped when the finger that pressed it went on to pull the list or the
    /// card. A press held for a moment is SwiftUI's before the scroll or the sheet takes the
    /// touch, and the button moves along under the finger, so it still fired on the way up.
    private func unlessPulled(_ action: @escaping () -> Void) -> () -> Void {
        { [touchTravel] in if !touchTravel.isPull { action() } }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            // Nothing in it applies to a ride: no time, avoidances, steps, download or share
            // reach the ride app. Hidden, as the MapKit edition's Options chip is.
            if viewModel.mode != .ride { optionsMenu }

            VStack(alignment: .leading, spacing: 1) {
                Text("To \(viewModel.destinationTitle)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(timingSummary)
                    .font(.caption)
                    .foregroundStyle(viewModel.mode != .ride && (viewModel.hasAvoidPreferences || viewModel.departureDate != nil || viewModel.arrivalDate != nil) ? Color.accentColor : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            Button(action: unlessPulled(onClose)) {
                headerCircleIcon("xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close directions")
            .accessibilityIdentifier("closeDirectionsButton")
        }
    }

    /// A sideways swipe on the hero moves to the next or previous route, the way the old
    /// pager did, so the chips underneath aren't the only way to compare.
    private var routeSwipe: SidewaysSwipe {
        SidewaysSwipe(isEnabled: swipesHero) { stepRoute(forward: $0) }
    }

    /// Not below full height on the closed Duo: the inline card's own pull sees the swipe there
    /// and passes it on (`RouteSwipeRegion`), and counted twice it skipped a route.
    private var swipesHero: Bool { routeSwipeRegion == nil || isExpanded }

    /// The next route (a swipe left) or the previous one, in the order the chips show them.
    private func stepRoute(forward: Bool) {
        let routes = displayedRoutes
        guard routes.count > 1,
              let current = routes.firstIndex(where: { $0.id == viewModel.selectedRoute?.id }) else { return }
        let next = forward ? current + 1 : current - 1
        guard routes.indices.contains(next) else { return }
        Haptics.select()
        viewModel.select(routes[next])
    }

    /// "Leave now · Avoid tolls" — the choices that shape every route, one line under the title.
    private var timingSummary: String {
        // A ride link books for now, by the driver's roads; the card's timing and avoidances
        // don't travel with it, so they aren't shown as if they did.
        if viewModel.mode == .ride { return "Ride now · prices in each app" }
        var parts: [String] = []
        if let arrival = viewModel.arrivalDate {
            parts.append("Arrive by " + Formatters.bareClockTime.string(from: arrival))
        } else if let departure = viewModel.departureDate {
            parts.append("Leave at " + Formatters.bareClockTime.string(from: departure))
        } else {
            parts.append("Leave now")
        }
        if viewModel.hasAvoidPreferences { parts.append(viewModel.avoidSummary) }
        return parts.joined(separator: " · ")
    }

    /// Everything that isn't picking a route: timing, avoidances, sharing, the step list.
    private var optionsMenu: some View {
        Menu {
            Section("Leave") {
                Button("Now") {
                    viewModel.departureDate = nil
                    viewModel.arrivalDate = nil
                }
                Button("In 1 hour") {
                    viewModel.departureDate = Date().addingTimeInterval(3600)
                    viewModel.arrivalDate = nil
                }
                Button("Tomorrow morning") {
                    if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Date()),
                       let morning = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: tomorrow) {
                        viewModel.departureDate = morning
                        viewModel.arrivalDate = nil
                    }
                }
                Button("Choose a time…") {
                    if !isWideLayout { detent = .large }
                    showsTiming = true
                }
            }
            if viewModel.mode == .automobile {
                Section("Avoid") {
                    Toggle("Tolls", isOn: $viewModel.avoidTolls)
                    Toggle("Highways", isOn: $viewModel.avoidHighways)
                }
            }
            Section {
                if let route = viewModel.selectedRoute {
                    if let bounds = OfflineMapBounds.enclosing(route.coordinates)?.padded() {
                        Button(offlineService.isDownloading ? "Downloading…" :
                               (offlineRouteID == route.id && offlineService.regions.contains(where: { $0.id == offlineRegionID && $0.completedDate != nil }) ? "Downloaded" : "Download route for offline"),
                               systemImage: "arrow.down.circle") {
                            Task {
                                let id = await offlineService.download(name: viewModel.destinationTitle, bounds: bounds)
                                if let id {
                                    offlineRouteID = route.id
                                    offlineRegionID = id
                                    offlineNotice = "Downloaded. " + OfflineMapsService.estimate(for: bounds)
                                } else { offlineNotice = offlineService.errorMessage }
                                showsOfflineNotice = true
                            }
                        }
                        .disabled(offlineService.isDownloading)
                        if bounds.widthKilometers > 150 || bounds.heightKilometers > 150 {
                            Text("Long route: only the central 150 km area is saved.")
                        }
                    }
                    Button("Show steps", systemImage: "list.bullet") { onShowSteps(route) }
                }
                ShareLink(item: shareSummary) {
                    Label("Share directions", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            headerCircleIcon("slider.horizontal.3")
        }
        .accessibilityLabel("Options")
        .accessibilityIdentifier("avoidMenu")
    }

    private func headerCircleIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .scaledFont(size: 17, weight: .semibold, relativeTo: .subheadline)
            .foregroundStyle(.primary)
            .frame(width: 42, height: 42)
            .glassEffect(.regular.interactive(), in: Circle())
    }

    private var shareSummary: String {
        if let route = viewModel.selectedRoute {
            return "\(viewModel.destinationTitle) — \(route.shortDuration), \(route.formattedDistance)"
        }
        return viewModel.destinationTitle
    }

    // MARK: Deck

    private var deck: some View {
        VStack(spacing: 8) {
            modePicker
                .padding(.trailing, isExpanded && !isWideLayout ? safeAreaInsets.trailing : 0)
            tripRow
            if viewModel.mode == .transit, !viewModel.stops.isEmpty {
                Label("Transit directions skip your intermediate stops.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Ride has no editor: a ride link takes only the drop-off, which the trip row above
            // already names, and the editor would push both rows below the resting height (it
            // used to, once a stop had opened it).
            if viewModel.mode != .ride,
               viewModel.showsStopEditor || (viewModel.routeOptions.isEmpty && !viewModel.isCalculating) {
                endpointsCard
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            optimizeStopsRow
            if showsTiming, viewModel.mode != .ride { timingPanel }

            if viewModel.mode == .ride {
                ridePanel
            } else if viewModel.isCalculating {
                calculatingHero
            } else if let errorMessage = viewModel.errorMessage {
                errorView(errorMessage)
            } else if let route = viewModel.selectedRoute ?? displayedRoutes.first {
                VStack(spacing: 0) {
                    if viewModel.mode == .transit {
                        transitHero(route)
                    } else {
                        routeHero(route)
                    }
                }
                .modifier(RouteSwipeRegistration(region: isExpanded ? nil : routeSwipeRegion,
                                                 step: stepRoute(forward:)))
                alternates
            }
        }
        .padding(.horizontal)
        // The closed Duo screen reserves its whole right edge for a status cluster that only
        // sits in the corner; the deck runs to the edge like the place card's photos do.
        .bleedsThroughHorizontalSafeArea()
        .padding(.bottom, isExpanded ? 24 : 8)
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(viewModel.availableModes, id: \.self) { mode in
                ModeButton(mode: mode, isSelected: viewModel.mode == mode, namespace: modeNamespace, action: unlessPulled {
                    guard viewModel.mode != mode else { return }
                    Haptics.select()
                    viewModel.mode = mode
                })
            }
        }
        .padding(3)
        .background(Color(.tertiarySystemFill), in: Capsule())
        .accessibilityIdentifier("directionsModePicker")
    }

    /// "My Location → Empire State Building", with the stop count when there are stops. Tapping
    /// opens the editor below; on the open display the editor is always out.
    private var tripRow: some View {
        Button(action: unlessPulled {
            Haptics.tap()
            viewModel.showsStopEditor.toggle()
            // The resting card has no room for the editor; pull the sheet up with it, and let
            // it back down when the editor closes.
            if !isWideLayout { detent = viewModel.showsStopEditor ? .large : .directionsRest }
        }) {
            HStack(spacing: 8) {
                Image(systemName: "location.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.blue)
                Text("My Location")
                    .lineLimit(1)
                    .layoutPriority(1)
                Image(systemName: "arrow.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                if !viewModel.routedStops.isEmpty {
                    Text("\(viewModel.stops.count) stop\(viewModel.stops.count == 1 ? "" : "s")")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                Text(viewModel.destinationTitle)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if viewModel.mode != .ride {
                    Image(systemName: viewModel.showsStopEditor ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .glassEffect(.regular.interactive(), in: Capsule())
        }
        .buttonStyle(.plain)
        // In Ride it's only the trip's summary: pickup here, drop-off there.
        .disabled(viewModel.mode == .ride)
        .accessibilityLabel(tripRowAccessibilityLabel)
        .accessibilityHint(viewModel.mode == .ride ? "" : "Shows the stops editor")
        .accessibilityIdentifier("directionsTripRow")
    }

    /// What the trip row says, stops included: the row shows "2 stops" between the ends, and
    /// VoiceOver read only the ends.
    private var tripRowAccessibilityLabel: String {
        let stops = viewModel.routedStops.count
        guard stops > 0, viewModel.mode != .ride else {
            return "Trip from My Location to \(viewModel.destinationTitle)"
        }
        return "Trip from My Location to \(viewModel.destinationTitle), \(stops) stop\(stops == 1 ? "" : "s")"
    }

    private var timingPanel: some View {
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

    private var calculatingHero: some View {
        VStack(spacing: 8) {
            ProgressView()
            Text("Finding routes…")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: Ride

    /// The Ride tab: the trip's drive time and distance as Kova Maps worked them out, then one row
    /// per provider that opens its app with pickup and drop-off filled in. No price is shown —
    /// see `RideProvider` for why there's no quote to show.
    private var ridePanel: some View {
        let links = rideLinks
        return VStack(alignment: .leading, spacing: 10) {
            rideTripFacts
            if links.isEmpty {
                Text("Ride apps can't be offered for this place.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(links.enumerated()), id: \.element.provider) { index, link in
                        if index > 0 { Divider().padding(.leading, 52) }
                        rideRow(link)
                    }
                }
            }
            // Under the rows, so both rows fit at the resting height on the smallest phones.
            Text("Drive time and distance from Kova Maps. Each app shows its own price and pickup time.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !viewModel.stops.isEmpty {
                Label("Ride apps take one drop-off, so your stops aren't included.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ridePanel")
        #if DEBUG
        .accessibilityValue(rideAttemptLog.joined(separator: ","))
        #endif
    }

    @ViewBuilder
    private var rideTripFacts: some View {
        if viewModel.isCalculating {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Working out the drive…").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(minHeight: 40, alignment: .leading)
        } else if let route = viewModel.selectedRoute {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(route.shortDuration)
                    .scaledFont(size: 34, weight: .bold, design: .rounded, relativeTo: .largeTitle)
                    // Large text shrinks to the line rather than breaking a time in two.
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(route.hasTraffic ? .orange : .primary)
                Text("drive")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(route.formattedDistance)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else {
            // The ride rows don't depend on Kova's route, so they stay offered without it. With
            // no fix yet, that's what the drive is waiting for, not a failure.
            Label(viewModel.originCoordinate == nil ? "Finding your location…" : "Drive time unavailable",
                  systemImage: viewModel.originCoordinate == nil ? "location" : "exclamationmark.triangle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var rideLinks: [RideLink] {
        guard let request = viewModel.rideRequest else { return [] }
        return RideLinkBuilder.links(for: request, installed: installedRideApps)
    }

    private func refreshInstalledRideApps() {
        // With Ride hidden (Release builds), Uber and Lyft are never asked about.
        guard viewModel.ridesEnabled else { installedRideApps = []; return }
        #if DEBUG
        // UI tests stand in for installed apps (`-WaypointRideInstalled uber,lyft`); a simulator
        // has neither, so their Open rows fail and show Try Again.
        if let stand = UserDefaults.standard.string(forKey: "WaypointRideInstalled") {
            installedRideApps = Set(stand.split(separator: ",").compactMap { RideProvider(rawValue: String($0)) })
            return
        }
        #endif
        installedRideApps = RideLinkBuilder.installedProviders { UIApplication.shared.canOpenURL($0) }
    }

    /// Opens the row's app (or its App Store page), and says so with a Try Again if it didn't.
    /// Every attempt is bound to the trip it was tapped for: nothing opens, falls back or reports
    /// a failure once Ride has moved on to another trip (`RideLinkBuilder.linkToOpen`).
    private func openRide(_ tapped: RideLink, for trip: RideRequest, preview: Int, fromAlert: Bool = false) {
        guard !isOpeningRide else { return }
        // Any open (a tap, or the waiting Try Again itself) replaces a waiting Try Again.
        retryWhenReady = nil
        failedRide = nil
        // Asked again at the tap, so the row reflects an app installed or removed since.
        refreshInstalledRideApps()
        guard let link = RideLinkBuilder.linkToOpen(
            tapped, tappedFor: trip,
            current: isCurrentRide(trip, preview: preview) ? currentRideRequest : nil,
            rows: rideLinks) else { return }
        isOpeningRide = true
        rideAttempt &+= 1
        let attempt = rideAttempt
        Task {
            // Checked again before each link and before reporting a failure: the preview can
            // move on while iOS handles a link, and the provider's row can go (its pickup's
            // country arriving, say).
            let opened = await RideLinkBuilder.open(link, while: { isStillOffered(link, for: trip, preview: preview) }) { url, appOnly in
                #if DEBUG
                if Self.logsRideAttempts { rideAttemptLog.append(url.scheme ?? "?") }
                #endif
                return await UIApplication.shared.open(url, options: appOnly ? [.universalLinksOnly: true] : [:])
            }
            isOpeningRide = false
            // Reported only while the card still shows this exact row: a Get that became Open
            // meanwhile would offer a Try Again that does nothing.
            // A row that only went pending meanwhile is still this row: its failure is reported.
            guard opened == nil, rideAttempt == attempt,
                  isStillOffered(link, for: trip, preview: preview, ignoringPending: true) else { return }
            Haptics.warning()
            let failure = FailedRide(link: link, trip: trip, preview: preview)
            failedRide = failure
            showsFailedRide = false
            // A Try Again's own alert may still be going away: asking for the next one before it
            // has, SwiftUI can drop the presentation.
            if fromAlert { try? await Task.sleep(for: .milliseconds(350)) }
            // Still this attempt's failure, for a row still on screen as it was.
            if rideAttempt == attempt, failedRide?.id == failure.id,
               isStillOffered(link, for: trip, preview: preview, ignoringPending: true) {
                showsFailedRide = true
            }
        }
    }

    /// The trip the ride rows are for, while the card is on Ride.
    private var currentRideRequest: RideRequest? {
        viewModel.mode == .ride ? viewModel.rideRequest : nil
    }

    /// Whether the card still shows `link`, exactly as it was (not a Get turned Open, nor an
    /// Open now waiting on the pickup's country), in the preview its row was drawn in.
    /// Every link opened needs the row ready, exactly as tapped (a pending row never hands
    /// the trip over, fallback included). `ignoringPending`: only for reporting a failure, where
    /// a row that merely went pending is still the same row.
    private func isStillOffered(_ link: RideLink, for trip: RideRequest, preview: Int,
                                ignoringPending: Bool = false) -> Bool {
        guard isCurrentRide(trip, preview: preview) else { return false }
        guard ignoringPending else { return rideLinks.contains(link) }
        return rideLinks.contains { $0.provider == link.provider && $0.url == link.url && $0.opensApp == link.opensApp }
    }

    /// Whether the card still shows the preview a row was drawn in (`preview`), for `trip`.
    private func isCurrentRide(_ trip: RideRequest, preview: Int) -> Bool {
        viewModel.ridePreviewID == preview && currentRideRequest?.trip == trip.trip
    }

    private func rideRow(_ link: RideLink) -> some View {
        // Captured as the row is drawn, so a tap acts on the preview the rider was looking at.
        let trip = currentRideRequest
        let preview = viewModel.ridePreviewID
        return Button(action: unlessPulled {
            Haptics.tap()
            if let trip { openRide(link, for: trip, preview: preview) }
        }) {
            HStack(spacing: 12) {
                Text(String(link.provider.name.prefix(1)))
                    .scaledFont(size: 17, weight: .bold, design: .rounded, relativeTo: .body)
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: 40, height: 40)
                    .background(Color.primary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.provider.name)
                        .font(.body.weight(.semibold))
                    Text(link.isPending ? "Checking where you are…"
                         : link.opensApp ? "Pickup at your location" : "Not installed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                Text(link.actionTitle)
                    .font(.subheadline.weight(.semibold))
                    // Solid pill, white text: the accent has no dark variant, and accent text on
                    // a faint accent tint all but disappeared on the dark card.
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(Color.accentColor, in: Capsule())
                    .fixedSize()
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Waiting on the pickup's country (`RideLink.isPending`): in place, but not tappable.
        .disabled(link.isPending)
        .opacity(link.isPending ? 0.5 : 1)
        // The button itself is the row's one element; a wrapper element left a second button inside.
        .accessibilityLabel(link.accessibilityTitle)
        .accessibilityValue(link.isPending ? "Checking your location" : "")
        .accessibilityHint(link.isPending ? "" : link.opensApp
            ? "Opens \(link.provider.name) with drop-off at \(viewModel.destinationTitle). \(link.provider.name) sets the pickup from your location"
            : "\(link.provider.name) isn't installed. Opens its App Store page")
        .accessibilityAddTraits(.isLink)
        .accessibilityIdentifier("ride-\(link.provider.rawValue)")
    }

    // MARK: Hero

    /// The selected drive / walk / bike route: duration, arrival, the facts, and Go.
    private func routeHero(_ option: RouteOption) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(option.shortDuration)
                    .scaledFont(size: 34, weight: .bold, design: .rounded, relativeTo: .largeTitle)
                    .foregroundStyle(option.hasTraffic ? .orange : .primary)
                Text("Arrive \(option.formattedETA)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(option.formattedDistance)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            factChips(option)
            primaryButton(title: viewModel.mode == .walking ? "Start walking" : "Go", systemImage: "arrow.up.right") {
                viewModel.select(option)
                onStartNavigation(option)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .gesture(routeSwipe)
        .accessibilityElement(children: .contain)
        .accessibilityHint(displayedRoutes.count > 1 ? "Swipe left or right for another route" : "")
    }

    /// The selected transit journey: the timeline strip, then Start journey.
    private func transitHero(_ option: RouteOption) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(option.shortDuration)
                    .scaledFont(size: 34, weight: .bold, design: .rounded, relativeTo: .largeTitle)
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                transitPreferencePicker
            }
            Text([option.departureText, MapboxJourneyTimeline.arrival(for: option)].compactMap { $0 }.joined(separator: " · "))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            JourneyShapeStrip(option: option, compact: false, onTransfer: unlessPulled(onShowConnectionLab))
            HStack(spacing: 8) {
                if let fare = option.fare { chip(fare, systemImage: "creditcard") }
                if let walk = MapboxTransitTradeoffs.walkingMinutes(option) { chip("\(walk) min walk", systemImage: "figure.walk") }
                if let transfers = MapboxTransitTradeoffs.transfers(option), transfers > 0 {
                    chip("\(transfers) transfer\(transfers == 1 ? "" : "s")", systemImage: "arrow.triangle.branch")
                }
                Spacer(minLength: 0)
                Button("Details", action: unlessPulled { onShowSteps(option) })
                    .font(.caption.weight(.semibold))
                    .tint(.teal)
            }
            ElevatorNotice(route: option, options: displayedRoutes, select: viewModel.select)
            primaryButton(title: "Start journey", systemImage: "arrow.up.right") { onStartNavigation(option) }
            if isExpanded {
                ForEach(MapboxConnectionLab.connections(for: option)) { connection in
                    Button(action: unlessPulled(onShowConnectionLab)) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.triangle.branch").foregroundStyle(.teal)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(connection.arrivingLine) → \(connection.departingLine) at \(connection.departureStop)")
                                Text(cushionLabel(connection)).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens Connection Lab to test a delay")
                }
            }
        }
        .padding(14)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .gesture(routeSwipe)
    }

    @ViewBuilder
    private func factChips(_ option: RouteOption) -> some View {
        let tags = facts(for: option)
        if !tags.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(tags, id: \.text) { tag in
                        chip(tag.text, systemImage: tag.symbol, tint: tag.tint)
                    }
                }
            }
            .scrollClipDisabled()
        }
    }

    private struct Fact { let text: String; let symbol: String?; let tint: Color }

    private func facts(for option: RouteOption) -> [Fact] {
        var tags: [Fact] = []
        if isFastest(option) { tags.append(Fact(text: "Fastest", symbol: "bolt.fill", tint: .green)) }
        if option.hasTraffic { tags.append(Fact(text: "Traffic ahead", symbol: "car.side.and.exclamationmark", tint: .orange)) }
        // Tolls are said here, calmly, before the trip: on the road there is only the marker
        // at the gantry and the voice line.
        if option.hasTolls == true { tags.append(Fact(text: "Tolls", symbol: "dollarsign.circle.fill", tint: .secondary)) }
        if option.passesReportedIncident { tags.append(Fact(text: "Reported incident", symbol: "exclamationmark.triangle.fill", tint: .orange)) }
        if viewModel.mode == .cycling, option.requiresWalking { tags.append(Fact(text: "Some walking", symbol: "figure.walk", tint: .orange)) }
        if let fare = option.fare { tags.append(Fact(text: fare, symbol: "creditcard", tint: .secondary)) }
        if !option.summary.isEmpty {
            let via = option.summary.lowercased().hasPrefix("via ") ? option.summary : "via \(option.summary)"
            tags.append(Fact(text: via, symbol: nil, tint: .secondary))
        }
        return tags
    }

    private func chip(_ text: String, systemImage: String? = nil, tint: Color = .secondary) -> some View {
        HStack(spacing: 4) {
            if let systemImage { Image(systemName: systemImage).font(.caption2.weight(.bold)) }
            Text(text).lineLimit(1)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(tint == .secondary ? Color.primary.opacity(0.75) : tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(tint.opacity(tint == .secondary ? 0.12 : 0.16), in: Capsule())
    }

    private func primaryButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: unlessPulled {
            Haptics.commit()
            action()
        }) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    LinearGradient(colors: [Color(red: 0.16, green: 0.78, blue: 0.40), Color(red: 0.10, green: 0.64, blue: 0.34)],
                                   startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .shadow(color: Color.green.opacity(0.25), radius: 8, y: 4)
        }
        .buttonStyle(.pressableCard(cornerRadius: 16))
        .accessibilityIdentifier("goButton")
    }

    // MARK: Alternates

    /// At rest, a row of chips to switch between routes; on the open display and when pulled up,
    /// a full list with the facts of each.
    @ViewBuilder
    private var alternates: some View {
        let routes = displayedRoutes
        if routes.count > 1 {
            if listsAlternates {
                VStack(alignment: .leading, spacing: 8) {
                    Text(viewModel.mode == .transit ? "All journeys" : "All routes")
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 4)
                    // Every route, the chosen one outlined, so pulling the card up is the overview.
                    ForEach(routes) { option in
                        alternateRow(option)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("routeList")
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(routes) { option in
                            alternateChip(option)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
                .accessibilityIdentifier("routePager")
            }
        }
    }

    private func alternateChip(_ option: RouteOption) -> some View {
        let isSelected = option.id == viewModel.selectedRoute?.id
        return Button(action: unlessPulled {
            Haptics.select()
            viewModel.select(option)
        }) {
            HStack(spacing: 6) {
                if viewModel.mode == .transit {
                    ForEach(Array(option.transitSteps.prefix(3).enumerated()), id: \.offset) { _, step in
                        LineBadge(step: step)
                    }
                }
                Text(option.shortDuration).fontWeight(.semibold)
                if viewModel.mode == .transit {
                    Text(MapboxJourneyTimeline.arrival(for: option)).foregroundStyle(.secondary)
                } else if !option.summary.isEmpty {
                    Text(option.summary.lowercased().hasPrefix("via ") ? option.summary : "via \(option.summary)")
                        .foregroundStyle(.secondary).lineLimit(1)
                } else {
                    Text(option.formattedETA).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Capsule())
            .overlay(Capsule().stroke(isSelected ? Color.accentColor : .clear, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel("\(option.spokenDuration), \(viewModel.mode == .transit ? MapboxJourneyTimeline.arrival(for: option) : option.formattedETA)")
        .accessibilityIdentifier("routeAlternateChip")
    }

    private func alternateRow(_ option: RouteOption) -> some View {
        let isSelected = option.id == viewModel.selectedRoute?.id
        return Button(action: unlessPulled {
            Haptics.select()
            viewModel.select(option)
        }) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(option.shortDuration)
                        .scaledFont(size: 20, weight: .bold, design: .rounded, relativeTo: .title3)
                        .foregroundStyle(option.hasTraffic ? .orange : .primary)
                    if viewModel.mode == .transit {
                        Text(MapboxJourneyTimeline.arrival(for: option))
                    } else {
                        Text("Arrive \(option.formattedETA) · \(option.formattedDistance)")
                    }
                    Spacer(minLength: 0)
                    if viewModel.mode == .transit, let tag = MapboxTransitTradeoffs.arrivalTag(option, among: viewModel.routeOptions) {
                        Text(tag).foregroundStyle(.secondary)
                    } else if isFastest(option) {
                        Text("Fastest").foregroundStyle(.green)
                    }
                }
                .font(.subheadline)
                if viewModel.mode == .transit {
                    HStack(spacing: 5) {
                        ForEach(Array(option.transitSteps.enumerated()), id: \.offset) { _, step in LineBadge(step: step) }
                        if let walk = MapboxTransitTradeoffs.walkingMinutes(option) {
                            Text("\(walk) min walk").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if let departure = option.departureText {
                            Text(departure).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    JourneyShapeStrip(option: option, compact: true, onTransfer: {})
                } else {
                    factChips(option)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("routeAlternateRow")
    }

    private func isFastest(_ option: RouteOption) -> Bool {
        if viewModel.mode == .transit {
            return MapboxTransitTradeoffs.ranked(viewModel.routeOptions, by: .fastest).first?.id == option.id
        }
        return viewModel.routeOptions.min(by: { $0.travelTime < $1.travelTime })?.id == option.id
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
        .font(.caption)
        .tint(.teal)
        .accessibilityIdentifier("transitPriorityPicker")
        .onChange(of: transitPreference) { _, _ in
            if let best = displayedRoutes.first { viewModel.select(best) }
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
                // A ride link has one drop-off, so stops can't be seen or edited in Ride. They're
                // kept, and come back with Drive. A stop dropped on the origin becomes the first
                // stop, on the destination the last.
                StopRows(items: viewModel.routedStops, title: { $0.title }, move: viewModel.moveStops) {
                    endpointRow(
                        symbol: "arrow.triangle.turn.up.right.circle.fill",
                        symbolColor: .blue,
                        text: "My Location",
                        isPlaceholder: false
                    )
                } last: {
                    endpointRow(
                        symbol: "mappin.circle.fill",
                        symbolColor: .red,
                        text: viewModel.destinationTitle,
                        isPlaceholder: false
                    )
                } row: { stop, grip in
                    endpointRow(
                        symbol: "mappin.circle.fill",
                        symbolColor: .orange,
                        text: stop.title,
                        isPlaceholder: false,
                        reorder: grip
                    ) {
                        unlessPulled { viewModel.removeStop(stop) }()
                    }
                }
                
                // Only driving supports waypoints — walking/transit routing can't
                // honour a stop in the middle, and Apple leaves the row out in those modes too.
                // Dropping it in transit also buys the route card the height it needs: with Add
                // Stop present the card overflowed the sheet, and an overflowing top-aligned
                // stack clips its header, which is what put the grabber through the "Directions"
                // title.
                if viewModel.mode == .automobile {
                    Divider().padding(.leading, 44)
                    Button(action: unlessPulled {
                        onAddStop()
                    }) {
                        endpointRow(
                            symbol: "plus.circle.fill",
                            symbolColor: .blue,
                            text: "Add Stop",
                            isPlaceholder: true,
                            showMic: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("addStopButton")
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
                Button(action: unlessPulled {
                    Haptics.tap()
                    Task { await viewModel.optimizeStopOrder() }
                }) {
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
        reorder: StopGrip? = nil,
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

            reorder

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        // A thumb's worth of target: out to the row's edge, and clear of the
                        // reorder grip, whose own reaches 8 pt past it. A near miss there picked
                        // the stop up instead.
                        .padding(.leading, 10)
                        .padding(.trailing, 14)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        .padding(.leading, -4)
                        .padding(.trailing, -14)
                        .padding(.vertical, -12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove stop")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        // Without this the row's hit region collapses to just its text — the accessibility frame
        // came back 19.8pt tall for a ~40pt row, and taps on "Add Stop" never reached the button.
        .contentShape(Rectangle())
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
                .foregroundStyle(step.badgeInk)
                .frame(width: 22, height: 22, alignment: .center)
                .background(bg, in: Circle())
        } else {
            Text(line)
                .scaledFont(size: 12, weight: .bold, relativeTo: .caption)
                .foregroundStyle(step.badgeInk)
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

// MARK: - Route swipe

/// A sideways swipe that leaves every other drag alone. A SwiftUI `DragGesture` claims a touch
/// whichever way it goes, so given priority over the hero it swallowed the scroll, the pull on
/// the sheet and the row of facts, and then threw the drag away. This one never begins unless the
/// finger sets off sideways, and not over something that itself scrolls sideways.
private struct SidewaysSwipe: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let step: (_ forward: Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> SidewaysPanRecognizer { SidewaysPanRecognizer() }

    func updateUIGestureRecognizer(_ recognizer: SidewaysPanRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: SidewaysPanRecognizer, context: Context) {
        guard recognizer.state == .ended else { return }
        if let forward = SidewaysPanRecognizer.step(translation: recognizer.translation(in: recognizer.view).x,
                                                    velocity: recognizer.velocity(in: recognizer.view).x) {
            step(forward)
        }
    }
}

final class SidewaysPanRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        delegate = self
        maximumNumberOfTouches = 1
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        let velocity = velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        guard let view, let hit = view.hitTest(location(in: view), with: nil) else { return true }
        return !sequence(first: hit, next: { $0 === view ? nil : $0.superview }).contains {
            guard let scroll = $0 as? UIScrollView else { return false }
            return scroll.isScrollEnabled && scroll.contentSize.width > scroll.bounds.width + 1
        }
    }

    /// The scroll view and the sheet wait the moment it takes to see which way the finger goes.
    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer || super.shouldBeRequiredToFail(by: other)
    }

    /// The next route (true) for a swipe left, the previous for one right, nil for neither: far
    /// enough, or a flick that hadn't turned back.
    nonisolated static func step(translation: CGFloat, velocity: CGFloat) -> Bool? {
        guard abs(translation) >= 28 || (abs(velocity) > 400 && translation * velocity > 0) else { return nil }
        return translation < 0
    }
}

// MARK: - Route swipe on the inline card

/// The scrolling and resting decks overlap during transitions. Keep the claim with
/// the mounted hero so a disappearing deck cannot release its replacement's frame.
private struct RouteSwipeRegistration: ViewModifier {
    let region: RouteSwipeRegion?
    let step: (Bool) -> Void
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        if let region {
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(RouteSwipeRegion.coordinateSpace))
                } action: { frame in
                    region.claim(frame, owner: owner, step: step)
                }
                .onDisappear { region.release(owner: owner) }
        } else {
            content
        }
    }
}

/// Where the route hero sits in the closed iPhone Duo's inline card, and how to step routes from it.
///
/// Below full height that card's pull is a high-priority gesture over everything in it, so a pull
/// that starts on a ride row, a mode, a route chip or an Add Stop suggestion cancels the button
/// instead of firing it when the finger lifts. The hero's own sideways swipe never gets the touch
/// there, so the card's drag hands a mostly sideways end that began on the hero to this.
/// Not observed: the hero writes it as it lays out, and only a finished drag reads it.
@MainActor
final class RouteSwipeRegion {
    static let coordinateSpace = "inlineCardContent"
    /// How far a finger has to travel sideways before it counts as a route swipe.
    static let minimumDistance: CGFloat = 28

    private(set) var frame: CGRect = .null
    private var owner: UUID?
    private var step: ((_ forward: Bool) -> Void)?

    func claim(_ frame: CGRect, owner: UUID, step: @escaping (_ forward: Bool) -> Void) {
        self.frame = frame
        self.owner = owner
        self.step = step
    }

    func release(owner: UUID) {
        guard self.owner == owner else { return }
        frame = .null
        self.owner = nil
        step = nil
    }

    /// A drag that began at `start` and moved by `translation`, both in `coordinateSpace`: a
    /// mostly sideways one from the hero steps one route. True when it did.
    @discardableResult
    func handleDragEnd(start: CGPoint, translation: CGSize) -> Bool {
        guard let step, frame.contains(start),
              abs(translation.width) > abs(translation.height),
              abs(translation.width) >= Self.minimumDistance else { return false }
        step(translation.width < 0)
        return true
    }
}

private struct RouteSwipeRegionKey: EnvironmentKey {
    static let defaultValue: RouteSwipeRegion? = nil
}

extension EnvironmentValues {
    var routeSwipeRegion: RouteSwipeRegion? {
        get { self[RouteSwipeRegionKey.self] }
        set { self[RouteSwipeRegionKey.self] = newValue }
    }
}

// MARK: - Taps and pulls

/// How far the finger on the card has gone, measured in the window: against the card or the list,
/// which follow it, it hasn't moved at all. Not observed: only a button's action asks.
@MainActor
final class TouchTravel {
    /// As far as a scroll view lets a finger wander before it scrolls.
    static let slop: CGFloat = 10

    /// Where each finger still down began.
    private var starts: [ObjectIdentifier: CGPoint] = [:]
    private var pulled = false
    private var ended: ContinuousClock.Instant?

    /// A second finger beside the first is no tap either, whichever lifts first.
    func began(_ finger: ObjectIdentifier, at point: CGPoint) {
        pulled = !starts.isEmpty
        starts[finger] = point
        ended = nil
    }

    func moved(_ finger: ObjectIdentifier, to point: CGPoint) {
        guard let start = starts[finger] else { return }
        if hypot(point.x - start.x, point.y - start.y) > Self.slop { pulled = true }
    }

    func lifted(_ finger: ObjectIdentifier, at now: ContinuousClock.Instant = .now) {
        guard starts.removeValue(forKey: finger) != nil, starts.isEmpty else { return }
        ended = now
    }

    /// The system took every touch away, or the card did.
    func reset() {
        guard !starts.isEmpty else { return }
        starts = [:]
        ended = .now
    }

    /// True from the moment a touch becomes a pull until just after it lifts, when the button it
    /// began on would fire. Later activations (VoiceOver, a keyboard) have no touch and pass.
    var isPull: Bool { isPull(at: .now) }

    func isPull(at now: ContinuousClock.Instant) -> Bool {
        guard pulled else { return false }
        guard let ended else { return true }
        return ended.duration(to: now) < .milliseconds(300)
    }
}

/// Watches the touch without ever taking it: every tap, scroll and pull goes on as before.
private struct TouchTravelReader: UIGestureRecognizerRepresentable {
    let travel: TouchTravel

    func makeUIGestureRecognizer(context: Context) -> TouchTravelRecognizer {
        let recognizer = TouchTravelRecognizer()
        recognizer.travel = travel
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: TouchTravelRecognizer, context: Context) {
        recognizer.travel = travel
    }
}

private final class TouchTravelRecognizer: UIGestureRecognizer {
    var travel: TouchTravel?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { travel?.began(ObjectIdentifier(touch), at: touch.location(in: nil)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { travel?.moved(ObjectIdentifier(touch), to: touch.location(in: nil)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches, event) }

    private func lift(_ touches: Set<UITouch>, _ event: UIEvent) {
        for touch in touches {
            travel?.moved(ObjectIdentifier(touch), to: touch.location(in: nil))
            travel?.lifted(ObjectIdentifier(touch))
        }
        // Until the last finger is up, so none goes unwatched.
        let left = event.touches(for: self)?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        if !left { state = .failed }
    }

    override func reset() {
        super.reset()
        travel?.reset()
    }
}

// MARK: - Pull from the top of the list

/// Whether every list in the card is at its top. The card's other views report the default, so
/// one scrolled list has to be enough to say no.
struct RouteListAtTop: PreferenceKey {
    static let defaultValue = true
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        // Read first: `&&` alone would skip it.
        let next = nextValue()
        value = value && next
    }
}

enum DirectionsPull {
    /// Whether a drag setting off with this velocity takes the card rather than the list.
    static func begins(velocity: CGPoint, atTop: Bool) -> Bool {
        atTop && velocity.y > abs(velocity.x)
    }

    static func distance(_ delta: CGSize) -> CGFloat { max(0, delta.height) }

    static func target(_ delta: CGSize, predicted: CGSize) -> PresentationDetent {
        let pull = distance(delta)
        return pull > 50 || (pull > 0 && predicted.height - pull > 120) ? .directionsRest : .large
    }
}

struct ListTopPull: UIGestureRecognizerRepresentable {
    enum Phase {
        case moved(CGSize)
        case ended(CGSize, predicted: CGSize)
        case cancelled
    }

    let isEnabled: Bool
    let atTop: () -> Bool
    let pulled: (Phase) -> Void

    func makeUIGestureRecognizer(context: Context) -> ListTopPullRecognizer { ListTopPullRecognizer() }

    func updateUIGestureRecognizer(_ recognizer: ListTopPullRecognizer, context: Context) {
        recognizer.atTop = atTop
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: ListTopPullRecognizer, context: Context) {
        // In the window: the card itself moves under the finger.
        let moved = recognizer.translation(in: nil), velocity = recognizer.velocity(in: nil)
        let translation = CGSize(width: moved.x, height: moved.y)
        switch recognizer.state {
        case .began, .changed:
            pulled(.moved(translation))
        case .ended:
            // How far a scroll at the normal rate would coast, as `predictedEndTranslation` has it.
            pulled(.ended(translation, predicted: CGSize(width: moved.x + velocity.x / 4, height: moved.y + velocity.y / 4)))
        case .cancelled:
            pulled(.cancelled)
        default:
            break
        }
    }
}

/// Holds the list's own pan until it has seen which way the finger goes, then either takes the
/// touch for itself (the list and the buttons lose it) or lets go of it for good.
final class ListTopPullRecognizer: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    var atTop: () -> Bool = { true }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        delegate = self
        maximumNumberOfTouches = 1
    }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        DirectionsPull.begins(velocity: velocity(in: nil), atTop: atTop())
    }

    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        (other.view as? UIScrollView)?.panGestureRecognizer === other || super.shouldBeRequiredToFail(by: other)
    }
}
