import CoreLocation
import MapKit
import SwiftUI

/// Categories, then the places of that kind on the road ahead, nearest first, each with how far
/// ahead it is and how far off the route. Tapping Add makes it a stop on the active trip.
///
/// Opens on a grid of categories, as Google's does, rather than a row of chips over an empty
/// screen asking for one to be picked.
struct SearchAlongRouteSheet: View {
    let remainingCoordinates: [CLLocationCoordinate2D]
    /// What the full place card needs when a result is opened.
    let currentLocation: CLLocation?
    let directionsViewModel: DirectionsViewModel
    let favoritesStore: FavoritesStore
    let onAddStop: (CLLocationCoordinate2D) -> Void
    /// Search for any place as a stop, not only the kinds listed here.
    var onSearchAnywhere: () -> Void = {}

    @State private var viewModel = SearchAlongRouteViewModel()
    /// The place tapped into, shown on its own page with its photos before it is added.
    @State private var opened: SearchAlongRouteViewModel.Result?
    /// Made once per opening: a `SearchResult` has a new identity each time it is built, and
    /// the card reloads whenever that changes.
    @State private var openedResult: SearchResult?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if viewModel.selectedCategory == nil {
                    categoryGrid
                } else {
                    categoryRow
                    Divider()
                    resultsList
                }
            }
            .navigationTitle("Add Stop")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
                if let opened, let openedResult, let coordinate = opened.place.coordinate {
                    // The same card a place gets anywhere else in the app, with Add Stop where
                    // Directions would be.
                    PlaceDetailContent(
                        result: openedResult,
                        currentLocation: currentLocation,
                        directionsViewModel: directionsViewModel,
                        favoritesStore: favoritesStore,
                        stopAction: {
                            onAddStop(coordinate)
                            dismiss()
                        },
                        knownPlace: opened.place,
                        onClose: { self.opened = nil }
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Search", systemImage: "magnifyingglass", action: onSearchAnywhere)
                        .accessibilityIdentifier("addStopSearchAnywhere")
                }
            }
        }
    }

    private static func searchResult(for place: DetailedPlace, at coordinate: CLLocationCoordinate2D) -> SearchResult {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = place.displayName?.text
        return SearchResult(mapItem: item)
    }

    private var categoryGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10) {
                ForEach(SearchAlongRouteViewModel.Category.allCases) { category in
                    Button {
                        viewModel.select(category, along: remainingCoordinates)
                    } label: {
                        VStack(spacing: 8) {
                            Image(systemName: category.symbol).font(.title2)
                            Text(category.label).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 76)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("alongRouteCategory-\(category.rawValue)")
                }
            }
            .padding()
            Text("Places on the road ahead, nearest first.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var categoryRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(SearchAlongRouteViewModel.Category.allCases) { category in
                    Button {
                        viewModel.select(category, along: remainingCoordinates)
                    } label: {
                        Label(category.label, systemImage: category.symbol)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.glass)
                    .tint(viewModel.selectedCategory == category ? .accentColor : nil)
                    .accessibilityIdentifier("alongRouteCategory-\(category.rawValue)")
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var resultsList: some View {
        if viewModel.isLoading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage = viewModel.errorMessage {
            Text(errorMessage)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(viewModel.results) { result in
                AlongRouteResultRow(place: result.place, position: result.position,
                                    symbol: viewModel.selectedCategory?.symbol,
                                    photoURL: viewModel.photoURL(for: result.place),
                                    onOpen: {
                                        guard let coordinate = result.place.coordinate else { return }
                                        openedResult = Self.searchResult(for: result.place, at: coordinate)
                                        opened = result
                                    }) {
                    guard let coordinate = result.place.coordinate else { return }
                    onAddStop(coordinate)
                    dismiss()
                }
            }
            .listStyle(.plain)
        }
    }
}

/// The place's own photo where Google has one (a bp shows its forecourt and sign), else the
/// category's symbol. Photos are billed once and then kept on disk by `GooglePhotoImage`.
private struct AlongRouteThumbnail: View {
    let url: URL?
    let symbol: String
    let color: Color
    var side: CGFloat = 52

    var body: some View {
        GooglePhotoImage(url: url) { phase in
            if case .success(let image) = phase {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(color.gradient)
                    Image(systemName: symbol).font(.title3).foregroundStyle(.white)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(.rect(cornerRadius: 12))
    }
}

private struct AlongRouteResultRow: View {
    let place: DetailedPlace
    let position: AlongRoute.Position
    /// The chosen category's symbol: a fuel pump beside every gas station, not a plain pin.
    var symbol: String? = nil
    var photoURL: URL? = nil
    var onOpen: () -> Void = {}
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // The row opens the place; only the button adds it.
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    let icon = PlaceCategoryIcon.icon(for: place.displayName?.text ?? "")
                    AlongRouteThumbnail(url: photoURL, symbol: symbol ?? icon.symbol, color: icon.color)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(place.displayName?.text ?? "Unknown")
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(AlongRoute.text(for: position))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        AlongRouteFacts(place: place, showsAddress: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("openAlongRouteStop-\(place.id)")
            Button("Add", action: onAdd)
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("addAlongRouteStop-\(place.id)")
        }
        .padding(.vertical, 4)
    }
}

private struct AlongRouteFacts: View {
    let place: DetailedPlace
    var showsAddress = false

    var body: some View {
        HStack(spacing: 6) {
            if let rating = place.rating {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                    Text(String(format: "%.1f", rating))
                    if !showsAddress, let count = place.userRatingCount { Text("(\(count))") }
                }
            }
            if let open = place.currentOpeningHours?.openNow {
                Text(open ? "Open" : "Closed").foregroundStyle(open ? .green : .red)
            }
            if showsAddress, let address = place.formattedAddress {
                Text(address).lineLimit(1)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
