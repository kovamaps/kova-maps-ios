import CoreLocation
import MapKit
import SwiftUI

/// Waypoint's own search page, replacing the Apple-style "pull the card up to full height" flow.
///
/// A full-screen layer over a blurred map: a glass "Where to?" bar with a back button, the same
/// glass chips as the home screen, and below it either the photo-led browse content, live
/// suggestions (each with a one-tap route button), or a browsed category's photo results.
/// Choosing anything hands the place to the map, which opens its card — the bottom sheet is now
/// only for place details and directions.
struct WaypointSearchScreen: View {
    @Bindable var viewModel: SearchViewModel
    let currentLocation: CLLocation?
    /// Picked a place (the view model's `selectedResult` is already set).
    let onClose: () -> Void
    /// Picked "route" on a suggestion: resolve it, then go straight to directions.
    let onRoute: (SearchResult) -> Void
    /// Picked a completed trip (`TripHistory`): fresh directions to it, with its stops and mode.
    var onRepeatTrip: (RecentTrip) -> Void = { _ in }

    var isWideLayout = false
    var duoSearchTopInset: CGFloat = 0

    @ScaledMetric(relativeTo: .subheadline) private var contextChipHeight: CGFloat = 50
    /// The search-area chip has room beside the clock. True until measured, so it isn't shown twice.
    @State private var searchAreaChipFits = true
    @FocusState private var isFieldFocused: Bool
    /// The one sheet this page presents: SwiftUI only reliably honours one `.sheet` per view
    /// (see `SearchSheet.ActiveSheet`), so Departures and Ask Kova share it.
    private enum PageSheet: String, Identifiable {
        case departures, askKova
        var id: Self { self }
    }
    @State private var pageSheet: PageSheet?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            header
                // Over the keyboard at large text there is less room than all of it wants: the
                // results give way, not the search field and chips, which ran into each other.
                .fixedSize(horizontal: false, vertical: true)
            content
        }
        .measuresHorizontalSafeArea()
        .overlay(alignment: .topLeading) { searchAreaChip }
        // Near you is for this search only: the map behind takes over again once the page closes.
        .onDisappear {
            viewModel.speechService.stop()
            viewModel.setSearchesNearMe(false, location: nil)
        }
        .background {
            // The map stays faintly visible behind the page — the glass needs something to
            // refract, and it keeps you anchored to where you're searching.
            Rectangle().fill(.ultraThinMaterial).ignoresSafeArea()
        }
        .task {
            viewModel.loadDiscover(fallback: currentLocation?.coordinate)
            // Raise the keyboard unless a chip opened us — then the results are the point.
            guard viewModel.activeCategory == nil else { return }
            // Nor over a suggestion tapped meanwhile: focus would call its lookup off.
            let picks = viewModel.picks
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, viewModel.picks == picks else { return }
            isFieldFocused = true
        }
        // The map's own bottom sheet is never up while this page is, so this is the only sheet.
        .sheet(item: $pageSheet) { sheet in
            switch sheet {
            case .departures:
                NearbyDepartures(location: currentLocation, mapCenter: viewModel.lastRegionCenter)
            case .askKova:
                AskKovaSheet(signedIn: viewModel.syncCoordinator.isSignedIn,
                             suggest: AskKova(proxy: .shared).suggest) { category in
                    pageSheet = nil
                    viewModel.clearCategory()
                    viewModel.browseCategory(title: category.title, symbol: category.symbol,
                                             includedTypes: category.types, near: currentLocation?.coordinate)
                }
            }
        }
        .onChange(of: isFieldFocused) { _, focused in
            if focused { viewModel.outdateSuggestion() }
        }
        .onChange(of: viewModel.speechService.transcript) { _, newValue in
            guard viewModel.speechService.isRecording else { return }
            viewModel.queryText = newValue
        }
        .onChange(of: viewModel.queryText) { _, newValue in
            if let active = viewModel.activeCategory, newValue != active {
                viewModel.clearCategory()
            }
        }
    }

    // MARK: - Header

    /// Measure the unchanged page, not the chip: placing content into the top safe area
    /// must not change the geometry from which the occlusion is measured. Regions are in
    /// this proxy's coordinates, so the status pill above the page has a negative y origin.
    private var searchAreaChip: some View {
        GeometryReader { proxy in
            let width = searchAreaChipWidth(proxy)
            ZStack {
                if let width {
                    searchAreaButton
                        .frame(width: width, height: contextChipHeight)
                        .position(x: 16 + width / 2, y: -duoSearchTopInset / 2)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .onChange(of: width != nil, initial: true) { _, fits in searchAreaChipFits = fits }
        }
    }

    /// The room beside the status pill, or nil when the chip doesn't go there.
    private func searchAreaChipWidth(_ proxy: GeometryProxy) -> CGFloat? {
        guard #available(iOS 27.1, *), !isWideLayout, duoSearchTopInset >= contextChipHeight + 12 else { return nil }
        let cluster = proxy.reservedRegions(kind: .occlusion)
            .map(\.frame)
            .filter { $0.minY < 0 && $0.minX > proxy.size.width / 2 }
            .min { $0.minX < $1.minX }
        // The horizontal status bar may report only its hardware occlusion.
        // Reserve the right half for the clock and signal in that case.
        let width = min(240, (cluster?.minX ?? proxy.size.width / 2) - 28)
        return width >= 180 ? width : nil
    }

    /// In the page instead, where the chip has no room beside the clock (large text) on closed
    /// iPhone Duo, or the phone was opened with Near you on: that left no way to turn it off.
    private var showsSearchAreaInPage: Bool {
        !searchAreaChipFits && (viewModel.searchesNearMe || (!isWideLayout && duoSearchTopInset > 0))
    }

    private var searchAreaButton: some View {
        let nearMe = viewModel.searchesNearMe
        return Button {
            viewModel.setSearchesNearMe(!nearMe, location: currentLocation?.coordinate)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: nearMe ? "location.fill" : "map")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.teal)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SEARCH AREA")
                        .font(.caption2.weight(.semibold))
                        .tracking(1)
                        .foregroundStyle(.secondary)
                    Text(nearMe ? "Near you" : "Around this map")
                        .font(.subheadline.weight(.semibold))
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .layoutPriority(1)
                Spacer(minLength: 0)
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: contextChipHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .disabled(currentLocation == nil && !nearMe)
        .accessibilityLabel(nearMe ? "Search area: near you" : "Search area: around this map")
        .accessibilityHint(nearMe ? "Switches to searching around the map" : "Switches to searching near you")
        .accessibilityIdentifier("searchAreaChip")
    }

    private var header: some View {
        VStack(spacing: 12) {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        close(clearing: true)
                    } label: {
                        Image(systemName: "chevron.left")
                            .scaledFont(size: 18, weight: .semibold, relativeTo: .body)
                            .foregroundStyle(.primary)
                            .frame(width: 50, height: 50)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: Circle())
                    .accessibilityLabel("Back to map")
                    .accessibilityIdentifier("searchBackButton")

                    HStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Where to?", text: $viewModel.queryText)
                            .focused($isFieldFocused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("searchField")
                        if !viewModel.queryText.isEmpty {
                            Button {
                                viewModel.clearCategory(clearingQuery: true)
                                viewModel.queryText = ""
                                isFieldFocused = true
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                        Button {
                            viewModel.toggleVoiceSearch()
                        } label: {
                            Image(systemName: viewModel.speechService.isRecording ? "waveform" : "mic")
                                .symbolEffect(.variableColor.iterative, isActive: viewModel.speechService.isRecording)
                                .foregroundStyle(viewModel.speechService.isRecording ? Color.accentColor : Color.primary)
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(viewModel.speechService.isRecording ? "Stop voice search" : "Voice search")
                        .accessibilityIdentifier("micButton")
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 50)
                    .glassEffect(.regular.interactive(), in: Capsule())
                    .simultaneousGesture(TapGesture().onEnded { isFieldFocused = true })
                }
            }
            .padding(.horizontal, 16)

            HomeCategoryChips(
                activeCategory: viewModel.activeCategory,
                onSelect: { category in
                    isFieldFocused = false
                    viewModel.browseCategory(
                        title: category.title,
                        symbol: category.symbol,
                        includedTypes: category.types,
                        near: currentLocation?.coordinate
                    )
                },
                onDepartures: {
                    isFieldFocused = false
                    pageSheet = .departures
                },
                // Only when Kova's server can answer (not a direct-to-Google build, not without
                // Supabase): otherwise Ask Kova could never answer.
                onAsk: AskKova.isOffered(by: .shared) ? {
                    isFieldFocused = false
                    pageSheet = .askKova
                } : nil
            )

            if showsSearchAreaInPage {
                searchAreaButton
                    .frame(maxWidth: 360)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    // MARK: - Content

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: isWideLayout ? 2 : 1)
    }

    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if viewModel.activeCategory != nil {
                    categoryResults
                } else if viewModel.queryText.isEmpty {
                    browseContent
                } else {
                    suggestions
                }
            }
            .padding(16)
            .padding(.bottom, 20)
        }
        // On iPhone Duo's closed screen the safe area reserves the whole right edge for a status
        // cluster that only sits in the top corner, which boxed the results in short of the
        // edge. Run the content to the edge; the one row that can meet the cluster, the title,
        // steps around it on its own.
        .bleedsThroughHorizontalSafeArea()
        .scrollDismissesKeyboard(.immediately)
        .scrollIndicators(.hidden)
    }

    private func sectionTitle(_ title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clearsReservedRegions()
    }

    private var browseContent: some View {
        VStack(alignment: .leading, spacing: 24) {
            sectionTitle("Find your next stop", subtitle: "A familiar place. Or somewhere new.")
            if let car = ParkedCarStore.shared.parkedCar {
                Button {
                    viewModel.selectParkedCar(car)
                    close()
                } label: {
                    HStack {
                        Label("Parked Car", systemImage: "car.fill").font(.headline)
                        Spacer()
                        Text(car.parkedText).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .padding(.horizontal)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
                .clearsReservedRegions()
                .accessibilityHint("Show the saved parking location on the map")
                .contextMenu {
                    Button("Forget Parked Car", systemImage: "car.slash", role: .destructive) {
                        ParkedCarStore.shared.forget()
                    }
                }
            }
            // Only when the person turned history on and has completed a trip (#64).
            RecentTripsCard { trip in
                onRepeatTrip(trip)
                close()
            }
            .clearsReservedRegions()
            if !viewModel.recentsStore.recents.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("RECENT SEARCHES").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    ForEach(viewModel.recentsStore.recents.prefix(3)) { recent in
                        Button {
                            viewModel.selectRecent(recent)
                            close()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.teal)
                                Text(recent.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
                .padding(14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
            }
            CollectionsButton { place in
                viewModel.selectFavorite(place)
                close()
            }
            let nearby = SearchHomeSections.unique(viewModel.discover.suggestedPlaces)
            let trending = SearchHomeSections.unique(viewModel.discover.trendingRestaurants)
            if !nearby.isEmpty {
                sectionTitle("Near you", subtitle: "Make a little discovery")
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(nearby.prefix(6)) { place in
                        photoCard(place, url: viewModel.discover.photoURL(for: place, maxWidthPx: 700), identifier: "searchNearbyCard")
                    }
                }
            }
            if !trending.isEmpty {
                sectionTitle("Trending nearby")
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(trending.prefix(6)) { place in
                        photoCard(place, url: viewModel.discover.photoURL(for: place, maxWidthPx: 700), identifier: "searchTrendingCard")
                    }
                }
            }
            if nearby.isEmpty && trending.isEmpty {
                emptyState("Every trip starts here", detail: "Search a place or address, or choose a category above to explore nearby.", symbol: "map")
            } else {
                GoogleMapsAttribution()
            }
            if viewModel.discover.isUsingFallbackData {
                Text("Photos and ratings are unavailable right now.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var suggestions: some View {
        sectionTitle("Search results")
        if viewModel.suggestions.isEmpty && viewModel.offlinePlaces.isEmpty {
            emptyState("Find a place", detail: "Try a place name, street address or neighborhood. Suggestions appear here as you type.", symbol: "magnifyingglass")
        } else {
            LazyVStack(spacing: 0) {
                ForEach(Array(viewModel.suggestions.enumerated()), id: \.offset) { index, suggestion in
                    SearchSuggestionRow(
                        suggestion: suggestion,
                        onSelect: { Task { await select(suggestion) } },
                        onRoute: { Task { await route(suggestion) } }
                    )
                    if index < viewModel.suggestions.count - 1 { Divider().padding(.leading, 64) }
                }
            }
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22))
        }
        if FeatureFlags.liveSearch {
            LivePOIRows(query: viewModel.queryText).id(viewModel.queryText)
        }
        NYCPlaceRows(places: viewModel.offlinePlaces) { place in
            viewModel.selectResult(place.result())
            close()
        }
        if let error = viewModel.errorMessage {
            Text(error).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var categoryResults: some View {
        sectionTitle(viewModel.activeCategory ?? "Explore nearby", subtitle: "Around your location")
        if viewModel.isLoadingCategory {
            ProgressView("Looking nearby…").frame(maxWidth: .infinity).padding(40)
        } else if let message = viewModel.categoryErrorMessage {
            emptyState("Couldn't load places", detail: message, symbol: "wifi.exclamationmark")
        } else if viewModel.categoryResults.isEmpty {
            emptyState("A little further afield?", detail: "No nearby matches. Try another category or search by name.", symbol: "mappin.slash")
        } else {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(SearchHomeSections.unique(viewModel.categoryResults)) { place in
                    photoCard(place, url: viewModel.photoURL(forCategoryResult: place), identifier: "categoryResultCard")
                }
            }
            GoogleMapsAttribution()
        }
    }

    private func emptyState(_ title: String, detail: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 32, weight: .light)).foregroundStyle(.teal)
            Text(title).font(.title3.bold())
            Text(detail).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(24)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }

    /// `identifier` names the shelf the card sits in, for UI tests.
    private func photoCard(_ place: DetailedPlace, url: URL?, identifier: String) -> some View {
        Button {
            viewModel.selectDiscover(place)
            close()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(height: isWideLayout ? 120 : 156)
                    .overlay { PlaceThumbnail(url: url, place: place, side: nil, cornerRadius: 0) }
                    .clipped()
                    .overlay(alignment: .topTrailing) {
                        if let distance = distanceText(to: place) {
                            Text(distance).font(.caption2.weight(.semibold))
                                .padding(7).background(.regularMaterial, in: Capsule()).padding(8)
                        }
                    }
                VStack(alignment: .leading, spacing: 5) {
                    Text(place.displayName?.text ?? "Place").font(.subheadline.bold()).lineLimit(2)
                    HStack(spacing: 4) {
                        if let rating = place.rating {
                            Image(systemName: "star.fill").foregroundStyle(.orange)
                            Text(String(format: "%.1f", rating))
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right")
                    }.font(.caption).foregroundStyle(.secondary)
                }
                .padding(12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 20))
            .clipShape(RoundedRectangle(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Actions

    private func select(_ suggestion: MKLocalSearchCompletion) async {
        isFieldFocused = false
        guard await viewModel.select(suggestion) != nil else { return }
        close()
    }

    private func route(_ suggestion: MKLocalSearchCompletion) async {
        isFieldFocused = false
        guard let result = await viewModel.select(suggestion) else { return }
        onRoute(result)
        close()
    }

    /// Back out of search. Leaving with the back button drops what was typed; leaving by
    /// picking something keeps the category browse, so its pins stay on the map.
    private func close(clearing: Bool = false) {
        isFieldFocused = false
        viewModel.speechService.stop()
        if clearing {
            viewModel.clearCategory(clearingQuery: true)
            viewModel.queryText = ""
        }
        onClose()
    }

    private func distanceText(to place: DetailedPlace) -> String? {
        guard let currentLocation, let coordinate = place.coordinate else { return nil }
        let meters = currentLocation.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return Units.formatDistance(meters: meters)
    }
}

private struct SearchSuggestionRow: View {
    let suggestion: MKLocalSearchCompletion
    let onSelect: () -> Void
    let onRoute: () -> Void

    var body: some View {
        let icon = PlaceCategoryIcon.icon(for: suggestion.title)
        HStack(spacing: 12) {
            Button(action: onSelect) {
                HStack(spacing: 12) {
                    Image(systemName: icon.symbol)
                        .scaledFont(size: 16, weight: .semibold, relativeTo: .body)
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.tint(icon.color), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        if !suggestion.subtitle.isEmpty {
                            Text(suggestion.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onRoute) {
                Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                    .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel("Directions to \(suggestion.title)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
