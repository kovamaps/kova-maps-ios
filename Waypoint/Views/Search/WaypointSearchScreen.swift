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

    @FocusState private var isFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Where iPhone Duo's status-bar column ends, in this page's coordinates; 0 on other phones.
    @State private var statusColumnBottom: CGFloat = 0
    @State private var headerHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            header
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            content
        }
        .background {
            GeometryReader { proxy in
                Color.clear.onChange(of: Self.statusColumnBottom(in: proxy), initial: true) { _, bottom in
                    statusColumnBottom = bottom
                }
            }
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
            try? await Task.sleep(for: .milliseconds(250))
            isFieldFocused = true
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
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                        Button {
                            Task { await viewModel.toggleVoiceSearch() }
                        } label: {
                            Image(systemName: viewModel.speechService.isRecording ? "waveform" : "mic")
                                .symbolEffect(.variableColor.iterative, isActive: viewModel.speechService.isRecording)
                                .foregroundStyle(viewModel.speechService.isRecording ? Color.accentColor : Color.primary)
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
            .padding(.horizontal, 12)

            HomeCategoryChips(activeCategory: viewModel.activeCategory) { category in
                isFieldFocused = false
                viewModel.browseCategory(
                    title: category.title,
                    symbol: category.symbol,
                    includedTypes: category.types,
                    near: currentLocation?.coordinate
                )
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if viewModel.activeCategory != nil {
            categoryPage
        } else {
            list
        }
    }

    /// Category results on iPhone Duo's closed screen: the title fills the space beside the
    /// status-bar column and the list starts below it, so the cards can take the full width
    /// without ever scrolling under the clock or changing size. Elsewhere it's a plain list.
    private var categoryPage: some View {
        let isBesideColumn = statusColumnBottom > headerHeight
        return VStack(spacing: 0) {
            if isBesideColumn {
                categoryTitle
                    .frame(height: statusColumnBottom - headerHeight + 8, alignment: .leading)
            }
            ScrollView {
                LazyVStack(spacing: 10) { categoryResults }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
            }
            .scrollDismissesKeyboard(.immediately)
            .ignoresSafeArea(.container, edges: isBesideColumn ? .horizontal : [])
        }
    }

    private var categoryTitle: some View {
        let count = SearchHomeSections.unique(viewModel.categoryResults).count
        return HStack(spacing: 6) {
            Text(viewModel.activeCategory ?? "").font(.headline)
            if count > 0 {
                Text("· \(count) places").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
    }

    /// Bottom of the clock and signal stack on iPhone Duo's closed screen, in points from the top
    /// of the screen. The occlusion region only covers the camera corner, not the clock, so no
    /// API reports this; it's measured from the device.
    private static let closedScreenStatusStackBottom: CGFloat = 165

    private static func statusColumnBottom(in proxy: GeometryProxy) -> CGFloat {
        // A wide trailing inset on a portrait window is the side status-bar column.
        guard proxy.safeAreaInsets.trailing >= 60, proxy.size.height > proxy.size.width else { return 0 }
        var bottom = closedScreenStatusStackBottom - proxy.frame(in: .global).minY
        if #available(iOS 27.1, *) {
            // A Live Activity grows the camera region; stay below it when it's taller than the stack.
            let regions = proxy.reservedRegions(kind: .occlusion).filter { $0.frame.maxY < proxy.size.height * 0.4 }
            bottom = max(bottom, regions.map(\.frame.maxY).max() ?? 0)
        }
        return bottom
    }

    private var list: some View {
        List {
            if viewModel.queryText.isEmpty {
                SearchHomeSections(
                    discover: viewModel.discover,
                    recents: viewModel.recentsStore.recents,
                    currentLocation: currentLocation,
                    onSelectPlace: { place in
                        viewModel.selectDiscover(place)
                        close()
                    },
                    onSelectRecent: { recent in
                        viewModel.selectRecent(recent)
                        close()
                    },
                    onShowAllRecents: nil
                )
                if !viewModel.discover.suggestedPlaces.isEmpty {
                    Section {
                        GoogleMapsAttribution().listRowSeparator(.hidden)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                suggestions
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: viewModel.activeCategory)
    }

    private var suggestions: some View {
        ForEach(Array(viewModel.suggestions.enumerated()), id: \.offset) { _, suggestion in
            SearchSuggestionRow(
                suggestion: suggestion,
                onSelect: { Task { await select(suggestion) } },
                onRoute: { Task { await route(suggestion) } }
            )
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
        }
    }

    @ViewBuilder
    private var categoryResults: some View {
        if viewModel.isLoadingCategory {
            HStack { Spacer(); ProgressView(); Spacer() }
                .padding(.vertical, 40)
        } else if let message = viewModel.categoryErrorMessage {
            ContentUnavailableView(message, systemImage: "mappin.slash")
        } else {
            ForEach(SearchHomeSections.unique(viewModel.categoryResults)) { place in
                VStack(alignment: .leading, spacing: 8) {
                    SuggestedRow(
                        place: place,
                        imageURL: viewModel.photoURL(forCategoryResult: place),
                        distance: distanceText(to: place)
                    ) {
                        viewModel.selectDiscover(place)
                        close()
                    }
                    ResultPhotoStrip(urls: viewModel.extraPhotoURLs(forCategoryResult: place)) {
                        viewModel.selectDiscover(place)
                        close()
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
        }
    }

    // MARK: - Actions

    private func select(_ suggestion: MKLocalSearchCompletion) async {
        isFieldFocused = false
        await viewModel.select(suggestion)
        close()
    }

    private func route(_ suggestion: MKLocalSearchCompletion) async {
        isFieldFocused = false
        await viewModel.select(suggestion)
        guard let result = viewModel.selectedResult else { return }
        onRoute(result)
        close()
    }

    /// Back out of search. Leaving with the back button drops what was typed; leaving by
    /// picking something keeps the category browse, so its pins stay on the map.
    private func close(clearing: Bool = false) {
        isFieldFocused = false
        if viewModel.speechService.isRecording { viewModel.speechService.stop() }
        if clearing {
            viewModel.clearCategory(clearingQuery: true)
            viewModel.queryText = ""
        }
        onClose()
    }

    private func distanceText(to place: DetailedPlace) -> String? {
        guard let currentLocation, let coordinate = place.coordinate else { return nil }
        let meters = currentLocation.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return Measurement(value: meters, unit: UnitLength.meters)
            .formatted(.measurement(width: .abbreviated, usage: .road))
    }
}

/// One live suggestion: a tinted glass icon, the place and its address, and a route button.
/// A row of the place's own photos under a result, like Google Maps' search list. Tapping one
/// opens the place, where the full gallery is.
private struct ResultPhotoStrip: View {
    let urls: [URL]
    let onOpen: () -> Void

    var body: some View {
        if !urls.isEmpty {
            HStack(spacing: 6) {
                ForEach(urls, id: \.self) { url in
                    GooglePhotoImage(url: url) { phase in
                        if case .success(let image) = phase {
                            image.resizable().aspectRatio(contentMode: .fill)
                        } else {
                            Rectangle().fill(.quaternary)
                        }
                    }
                    // minWidth 0: a filled photo's ideal width is its pixel width, and without
                    // this the row grew past the list and the glass card spilled off the edge.
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onOpen)
                }
            }
            .padding(.horizontal, 10)
            .accessibilityHidden(true)
        }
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
                        .frame(width: 40, height: 40)
                        .glassEffect(.regular.tint(icon.color), in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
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
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: Circle())
            .accessibilityLabel("Directions to \(suggestion.title)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
