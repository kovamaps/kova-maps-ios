import MapKit
import SwiftUI

struct DirectionsCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// Which ride apps are installed, asked of `canOpenURL` on appearing and on each return to
    /// the foreground rather than on every redraw.
    @State private var installedRideApps: Set<RideProvider> = []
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

    @Namespace private var modeNamespace
    @State private var showsTiming = false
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
                .padding(.top, isCollapsed ? 20 : 44)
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
                // Ride scrolls at rest too: its rows come first so both fit the resting height on
                // the smallest phones, and the editor and notes below them may not.
                if scrollsAtRest {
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
        .fixedSize(horizontal: false, vertical: !scrollsAtRest)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.mode)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.selectedRouteID)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: viewModel.isCalculating)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isExpanded)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: showsTiming)
        .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: isCollapsed)
        .onChange(of: dynamicTypeSize, initial: true) { _, size in
            if size.isAccessibilitySize { detent = .large }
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
    }

    private var scrollsAtRest: Bool {
        isExpanded || dynamicTypeSize.isAccessibilitySize || viewModel.mode == .ride
    }

    private var contentStack: some View {
        VStack(spacing: 12) {
            modePicker
            if viewModel.mode == .ride {
                // First, under the modes, so both rows sit within the resting height.
                rideList
            }
            endpointsCard
            optimizeStopsRow
            if showsTiming, viewModel.mode != .ride {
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

            if viewModel.mode != .ride {
                if viewModel.isCalculating {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 20)
                } else if let errorMessage = viewModel.errorMessage {
                    errorView(errorMessage)
                } else if !viewModel.routeOptions.isEmpty {
                    if isExpanded {
                        if viewModel.mode == .transit {
                            transitList
                        } else {
                            routeList
                        }
                    } else {
                        pagedRoutes
                    }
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
            // Nothing about a ride is Waypoint's to share or set, so Ride has neither Share nor
            // Options, as in the Mapbox edition; a same-size gap keeps the title centred.
            if viewModel.mode == .ride {
                Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
            } else {
                ShareLink(item: shareSummary) {
                    headerCircleIcon("square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share directions")
            }

            Spacer(minLength: 0)

            VStack(spacing: 3) {
                Text("Directions")
                    .font(.headline)
                // Timing and avoidances don't travel with a ride link, so a ride has no options.
                if viewModel.mode != .ride { optionsMenu }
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
                
                // A ride link has one drop-off, so stops can't be seen or edited in Ride. They're
                // kept, and come back with Drive.
                ForEach(Array(viewModel.routedStops.enumerated()), id: \.element.id) { index, stop in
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

    // MARK: Ride

    /// Apple Maps' Ride tab: one row per ride app, each opening it with the trip filled in, and
    /// the drive time and distance Waypoint worked out. No price is shown — see `RideProvider`
    /// for why there's no quote to show.
    private var rideList: some View {
        let links = rideLinks
        return VStack(alignment: .leading, spacing: 8) {
            // The rows sit above the endpoints, so the drop-off is named here, where it's
            // visible at the resting height before the rider picks an app. (The Mapbox edition
            // has no such line on purpose: its Ride panel sits under the trip row, which names
            // the drop-off already.)
            Text("To \(viewModel.destinationTitle)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("rideDestination")
            Group {
                if viewModel.isCalculating {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Working out the drive…")
                    }
                } else if let route = viewModel.selectedRoute {
                    Text("\(route.shortDuration) by car · \(route.formattedDistance)")
                } else {
                    // The ride rows don't depend on the route, so they stay offered without it.
                    // With no fix yet, that's what the drive is waiting for, not a failure.
                    Text(viewModel.originCoordinate == nil ? "Finding your location…" : "Drive time unavailable")
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)

            if links.isEmpty {
                Text("Ride apps can't be offered for this place.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(links.enumerated()), id: \.element.provider) { index, link in
                        if index > 0 { Divider().padding(.leading, 64) }
                        rideRow(link)
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            Text(viewModel.stops.isEmpty
                 ? "Prices and pickup times are shown in each app."
                 : "Prices and pickup times are shown in each app. Ride apps take one drop-off, so stops aren't included.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("rideList")
        #if DEBUG
        .accessibilityValue(rideAttemptLog.joined(separator: ","))
        #endif
    }

    private var rideLinks: [RideLink] {
        guard let request = viewModel.rideRequest else { return [] }
        return RideLinkBuilder.links(for: request, installed: installedRideApps)
    }

    private func refreshInstalledRideApps() {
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
        return Button {
            Haptics.tap()
            if let trip { openRide(link, for: trip, preview: preview) }
        } label: {
            HStack(spacing: 12) {
                Text(String(link.provider.name.prefix(1)))
                    .scaledFont(size: 18, weight: .bold, design: .rounded, relativeTo: .body)
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(link.provider.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(link.isPending ? "Checking where you are…"
                         : link.opensApp ? "Pickup at your location" : "Not installed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                // App Store-style pill: "Open" for the app, "Get" without it.
                Text(link.actionTitle)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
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

    // MARK: Drive / Walk / Transit — route options

    /// At rest the card shows one route at a time; swiping sideways moves through the
    /// alternates and re-highlights the matching line on the map, like Apple Maps.
    private var pagedRoutes: some View {
        TabView(selection: pagedSelection) {
            ForEach(viewModel.routeOptions) { option in
                if viewModel.mode == .transit {
                    TransitCard(
                        option: option,
                        isSelected: false,
                        onSelect: { viewModel.select(option) },
                        onGo: {
                            viewModel.select(option)
                            onStartNavigation(option)
                        },
                        onShowDetails: {
                            viewModel.select(option)
                            onShowSteps(option)
                        }
                    )
                    .padding(.bottom, 14)
                    .tag(option.id)
                } else {
                    routeCard(option, isSelected: false)
                        // Route card sits just clear of the page dots.
                        .padding(.bottom, 14)
                        .tag(option.id)
                }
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
        .frame(height: viewModel.mode == .transit ? 170 : 140)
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

    // MARK: Transit — rich vertical list

    private var transitList: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(Array(viewModel.routeOptions.enumerated()), id: \.element.id) { _, option in
                    TransitCard(
                        option: option,
                        isSelected: option.id == viewModel.selectedRoute?.id,
                        onSelect: { viewModel.select(option) },
                        // GO starts the trip, same as every other mode. This used to call
                        // `onShowSteps`, which layered the itinerary sheet on top of a directions
                        // card that was still sitting there behind it.
                        onGo: {
                            viewModel.select(option)
                            onStartNavigation(option)
                        },
                        onShowDetails: {
                            viewModel.select(option)
                            onShowSteps(option)
                        }
                    )
                }
            }
            .padding(.bottom, 8)
        }
        .frame(maxHeight: .infinity)
        .scrollIndicators(.hidden)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.orange)
            Text(message).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 20)
    }
}

// MARK: - Transit card

private struct TransitCard: View {
    let option: RouteOption
    let isSelected: Bool
    let onSelect: () -> Void
    let onGo: () -> Void
    /// Tapping the card body opens the itinerary; GO starts the trip.
    let onShowDetails: () -> Void

    /// "Departs 1:55 PM · 2:40 ETA", dropping the departure half when Google didn't give one.
    private var subtitle: String {
        let eta = "\(option.formattedETA) ETA"
        guard let departure = option.departureText else { return eta }
        return "\(departure) · \(eta)"
    }

    var body: some View {
        Button(action: onShowDetails) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(option.shortDuration)
                                .scaledFont(size: 28, weight: .bold, relativeTo: .title)
                                .foregroundStyle(.primary)

                            // Only when Google actually priced the trip. The fallback here used
                            // to be a hardcoded "$3.00", which is a guess dressed up as a fare.
                            if let fare = option.fare {
                                Text(fare)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                        }

                        // One plain "Departs … · … ETA" line, like Apple's. The old version
                        // padded this out with a hardcoded "Now 11:41 PM" and a wifi glyph that
                        // were literals, not live data — they read as a realtime feed while
                        // showing the same clock time on every route, forever.
                        Text(subtitle)
                            .font(.subheadline.weight(.regular))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    GoButton(action: onGo)
                }

                TransitLegRow(legs: option.transitLegs)
                    .padding(.top, 2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18))
            .overlay(
                RoundedRectangle(cornerRadius: 18)
                    .stroke(isSelected ? Color.blue : .clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct TransitLegRow: View {
    let legs: [DirectionsLeg]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 6) {
                ForEach(Array(legs.enumerated()), id: \.offset) { index, leg in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .scaledFont(size: 10, weight: .bold, relativeTo: .caption2)
                            .foregroundStyle(.secondary)
                    }
                    switch leg {
                    case .walk(let minutes):
                        HStack(alignment: .center, spacing: 2) {
                            Image(systemName: "figure.walk")
                                .scaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                            Text("\(minutes)")
                                .font(.caption2.weight(.bold))
                        }
                        .foregroundStyle(.secondary)
                    case .transit(let step):
                        HStack(alignment: .center, spacing: 5) {
                            LineBadge(step: step)
                            Image(systemName: step.vehicleSymbol)
                                .scaledFont(size: 12, weight: .semibold, relativeTo: .caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: 26)
        }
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
