import CoreLocation
import SwiftUI

// What the search page shows before you type: Waypoint's own take on Apple's photo-led search
// home. Photos carry the page and Liquid Glass sits *on* them — the info plates, rank badges and
// recents capsules refract whatever is behind them instead of sitting in grey cards.
// Renderer-independent; same view models as the Discover tab.

/// The empty-query sections of the search list: glass recents, a "Near You" photo carousel and a
/// trending photo grid. Each is a List `Section` so it drops into SearchSheet's list as is.
struct SearchHomeSections: View {
    let discover: DiscoverViewModel
    let recents: [RecentSearch]
    let currentLocation: CLLocation?
    let onSelectPlace: (DetailedPlace) -> Void
    let onSelectRecent: (RecentSearch) -> Void
    let onShowAllRecents: (() -> Void)?

    var body: some View {
        if !recents.isEmpty {
            Section {
                SearchHomeHeader(title: "Recents", action: onShowAllRecents)
                RecentsGlassRow(recents: Array(recents.prefix(12)), onSelect: onSelectRecent)
            }
            .searchHomeRow()
        }

        if discover.isUsingFallbackData {
            Section {
                Label("Photos and ratings are unavailable right now.", systemImage: "photo.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
            }
            .searchHomeRow()
        }

        let nearby = Self.unique(discover.suggestedPlaces)
        if !nearby.isEmpty {
            Section {
                SearchHomeHeader(title: "Near You")
                NearYouCarousel(
                    places: nearby,
                    photoURL: { discover.photoURL(for: $0, maxWidthPx: 900) },
                    distance: distanceText(to:),
                    onSelect: onSelectPlace
                )
            }
            .searchHomeRow()
        }

        let trending = Self.unique(discover.trendingRestaurants)
        if !trending.isEmpty {
            Section {
                SearchHomeHeader(title: "Trending Nearby")
                TrendingGrid(
                    places: Array(trending.prefix(6)),
                    photoURL: { discover.photoURL(for: $0, maxWidthPx: 500) },
                    distance: distanceText(to:),
                    onSelect: onSelectPlace
                )
            }
            .searchHomeRow()
        }
    }

    /// The fallback data source can hand back the same chain twice under different IDs; one card
    /// per name reads right.
    static func unique(_ places: [DetailedPlace]) -> [DetailedPlace] {
        var seen = Set<String>()
        return places.filter { seen.insert($0.displayName?.text ?? $0.id).inserted }
    }

    private func distanceText(to place: DetailedPlace) -> String? {
        guard let currentLocation, let coordinate = place.coordinate else { return nil }
        let meters = currentLocation.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return Units.formatDistance(meters: meters)
    }
}

private extension View {
    /// Full-bleed, unseparated list rows — these sections lay themselves out.
    func searchHomeRow() -> some View {
        listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}

private struct SearchHomeHeader: View {
    let title: String
    var action: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title).font(.title3.weight(.bold))
            Spacer()
            if let action {
                Button("See All", action: action)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 16)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Recents as one strip of glass capsules rather than a grey list card.
private struct RecentsGlassRow: View {
    let recents: [RecentSearch]
    let onSelect: (RecentSearch) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(recents) { recent in
                        Button { onSelect(recent) } label: {
                            Label(recent.title, systemImage: "clock.arrow.circlepath")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .glassEffect(.regular.interactive(), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .safeAreaPadding(.horizontal, 16)
        .scrollClipDisabled()
    }
}

/// Full-width photo cards that page sideways, each with a floating glass plate over the photo.
private struct NearYouCarousel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let places: [DetailedPlace]
    let photoURL: (DetailedPlace) -> URL?
    let distance: (DetailedPlace) -> String?
    let onSelect: (DetailedPlace) -> Void
    @State private var current: String?

    var body: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                // Lazy: a card loads its photo only as it comes on screen, not the whole shelf at once.
                LazyHStack(spacing: 12) {
                    ForEach(places) { place in
                        NearYouCard(place: place, url: photoURL(place), distance: distance(place)) {
                            onSelect(place)
                        }
                        .containerRelativeFrame(.horizontal)
                        .id(place.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $current)
            .safeAreaPadding(.horizontal, 16)

            if places.count > 1 {
                HStack(spacing: 6) {
                    ForEach(places.prefix(10)) { place in
                        Capsule()
                            .fill(place.id == (current ?? places.first?.id) ? Color.primary : Color.secondary.opacity(0.35))
                            .frame(width: place.id == (current ?? places.first?.id) ? 16 : 6, height: 6)
                    }
                }
                .animation(reduceMotion ? nil : .snappy, value: current)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct NearYouCard: View {
    let place: DetailedPlace
    let url: URL?
    let distance: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 250)
                .overlay { PlaceThumbnail(url: url, place: place, side: nil, cornerRadius: 28) }
                .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(place.displayName?.text ?? "Place")
                            .font(.headline)
                            .lineLimit(1)
                        PlaceMetaLine(place: place, distance: distance)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(10)
                }
                .contentShape(RoundedRectangle(cornerRadius: 28))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// A 2-column photo grid, each tile with a glass rank badge and a glass name plate.
private struct TrendingGrid: View {
    let places: [DetailedPlace]
    let photoURL: (DetailedPlace) -> URL?
    let distance: (DetailedPlace) -> String?
    let onSelect: (DetailedPlace) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            ForEach(Array(places.enumerated()), id: \.element.id) { index, place in
                Button { onSelect(place) } label: {
                    // A fill-mode photo sizes itself to the image, not the column; laying it over a
                    // fixed clear frame is what keeps it inside its tile.
                    Color.clear
                        .frame(maxWidth: .infinity)
                        .frame(height: 180)
                        .overlay { PlaceThumbnail(url: photoURL(place), place: place, side: nil, cornerRadius: 22) }
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(alignment: .topLeading) {
                            Text("\(index + 1)")
                                .font(.subheadline.weight(.bold).monospacedDigit())
                                .frame(width: 32, height: 32)
                                .glassEffect(.regular, in: Circle())
                                .padding(8)
                        }
                        .overlay(alignment: .bottom) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(place.displayName?.text ?? "Restaurant")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                if let distance = distance(place) {
                                    Text(distance).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(7)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 22))
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Number \(index + 1), \(place.displayName?.text ?? "Restaurant")")
            }
        }
        .padding(.horizontal, 16)
    }
}

/// "Café · 0.4 mi · Open till 9 PM · ★ 4.6" — whichever parts are known.
private struct PlaceMetaLine: View {
    let place: DetailedPlace
    let distance: String?

    var body: some View {
        HStack(spacing: 4) {
            Text([place.primaryTypeDisplayName?.text, distance].compactMap { $0 }.joined(separator: " · "))
                .foregroundStyle(.secondary)
            if let status = place.currentOpeningHours?.statusLine {
                Text("·").foregroundStyle(.secondary)
                Text(status.text).foregroundStyle(status.isOpen ? Color.green : Color.orange)
            }
            if let rating = place.rating {
                Text("·").foregroundStyle(.secondary)
                Text("\(Image(systemName: "star.fill")) \(String(format: "%.1f", rating))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
    }
}
