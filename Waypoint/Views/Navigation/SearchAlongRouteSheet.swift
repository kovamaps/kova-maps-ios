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
                                    symbol: viewModel.selectedCategory?.symbol) {
                    guard let coordinate = result.place.coordinate else { return }
                    onAddStop(coordinate)
                    dismiss()
                }
            }
            .listStyle(.plain)
        }
    }
}

private struct AlongRouteResultRow: View {
    let place: DetailedPlace
    let position: AlongRoute.Position
    /// The chosen category's symbol: a fuel pump beside every gas station, not a plain pin.
    var symbol: String? = nil
    let onAdd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            let icon = PlaceCategoryIcon.icon(for: place.displayName?.text ?? "")
            ZStack {
                Circle().fill(icon.color.gradient).frame(width: 40, height: 40)
                Image(systemName: symbol ?? icon.symbol).font(.subheadline).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(place.displayName?.text ?? "Unknown")
                    .font(.body)
                    .lineLimit(1)
                Text(AlongRoute.text(for: position))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let rating = place.rating {
                        HStack(spacing: 2) {
                            Image(systemName: "star.fill").font(.caption2).foregroundStyle(.yellow)
                            Text(String(format: "%.1f", rating))
                        }
                    }
                    if let open = place.currentOpeningHours?.openNow {
                        Text(open ? "Open" : "Closed").foregroundStyle(open ? .green : .red)
                    }
                    if let address = place.formattedAddress {
                        Text(address).lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Add", action: onAdd)
                .buttonStyle(.glassProminent)
                .accessibilityIdentifier("addAlongRouteStop-\(place.id)")
        }
        .padding(.vertical, 4)
    }
}
