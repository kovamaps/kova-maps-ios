import CoreLocation
import SwiftUI

/// Categories, then the places of that kind on the road ahead, nearest first, each with how far
/// ahead it is and how far off the route. Tapping Add makes it a stop on the active trip.
///
/// Opens on a grid of categories, as Google's does, rather than a row of chips over an empty
/// screen asking for one to be picked.
struct SearchAlongRouteSheet: View {
    let remainingCoordinates: [CLLocationCoordinate2D]
    let onAddStop: (CLLocationCoordinate2D) -> Void
    /// Search for any place as a stop, not only the kinds listed here.
    var onSearchAnywhere: () -> Void = {}

    @State private var viewModel = SearchAlongRouteViewModel()
    /// The place tapped into, shown on its own page with its photos before it is added.
    @State private var opened: SearchAlongRouteViewModel.Result?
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
                if let opened {
                    AlongRouteStopDetail(
                        place: opened.place, position: opened.position,
                        symbol: viewModel.selectedCategory?.symbol ?? "mappin",
                        photoURLs: (opened.place.photos ?? []).prefix(3).compactMap {
                            viewModel.photoURL(photoName: $0.name, maxWidthPx: 800)
                        }
                    ) {
                        guard let coordinate = opened.place.coordinate else { return }
                        onAddStop(coordinate)
                        dismiss()
                    }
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
                                    onOpen: { opened = result }) {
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

/// One place on the way, opened from the list: its photos, how far it is, its hours, and the
/// button that adds it. Enough to tell this bp from the next one without leaving the trip.
private struct AlongRouteStopDetail: View {
    let place: DetailedPlace
    let position: AlongRoute.Position
    let symbol: String
    let photoURLs: [URL]
    let onAdd: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                photos
                VStack(alignment: .leading, spacing: 6) {
                    Text(place.displayName?.text ?? "Unknown").font(.title2.bold())
                    if let type = place.primaryTypeDisplayName?.text {
                        Text(type).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text(AlongRoute.text(for: position)).font(.subheadline.weight(.medium))
                    AlongRouteFacts(place: place)
                    if let address = place.formattedAddress {
                        Label(address, systemImage: "mappin.and.ellipse").font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let today = todaysHours {
                        Label(today, systemImage: "clock").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal)
                if place.isFromGoogle { GoogleMapsAttribution().padding(.horizontal) }
            }
            .padding(.vertical)
        }
        .safeAreaInset(edge: .bottom) {
            Button(action: onAdd) {
                Label("Add Stop", systemImage: "plus").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .padding()
            .accessibilityIdentifier("addOpenedAlongRouteStop")
        }
        .navigationTitle(place.displayName?.text ?? "Stop")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private var photos: some View {
        if photoURLs.isEmpty {
            let icon = PlaceCategoryIcon.icon(for: place.displayName?.text ?? "")
            ZStack {
                Rectangle().fill(icon.color.gradient)
                Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.white)
            }
            .frame(height: 150)
            .clipShape(.rect(cornerRadius: 18))
            .padding(.horizontal)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(photoURLs, id: \.self) { url in
                        GooglePhotoImage(url: url) { phase in
                            if case .success(let image) = phase {
                                image.resizable().scaledToFill()
                            } else {
                                Rectangle().fill(.quaternary)
                            }
                        }
                        .frame(width: photoURLs.count == 1 ? 340 : 280, height: 200)
                        .clipShape(.rect(cornerRadius: 18))
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    /// Google lists the week Monday first; today's line is the one a driver needs.
    private var todaysHours: String? {
        guard let lines = place.currentOpeningHours?.weekdayDescriptions, lines.count == 7 else { return nil }
        let weekday = Calendar.current.component(.weekday, from: Date())   // 1 is Sunday
        return lines[(weekday + 5) % 7]
    }
}
