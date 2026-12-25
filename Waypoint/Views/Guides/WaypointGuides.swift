import CoreLocation
import SwiftUI

// Waypoint Guides: Apple Maps' "Guides" idea in Waypoint's own glass dress. A guide is a themed
// set of top-rated places; it opens to a photo-led page, and "Show on Map" drops numbered pins for
// every place with a swipeable glass strip along the bottom that flies the map from one to the
// next. Renderer-independent SwiftUI — the pins themselves are drawn by MapScreen.

/// One guide as the UI sees it, whether it came from the themed guides or a city guide.
struct ActiveGuide: Identifiable {
    struct Stop: Identifiable {
        let number: Int
        let place: DetailedPlace
        let coordinate: CLLocationCoordinate2D
        var id: String { place.id }
    }

    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let footer: String
    let places: [DetailedPlace]
    let photoURL: (DetailedPlace, Int) -> URL?

    var stops: [Stop] {
        places.enumerated().compactMap { index, place in
            place.coordinate.map { Stop(number: index + 1, place: place, coordinate: $0) }
        }
    }

    var cover: DetailedPlace? { places.first }
}

private func guideDistance(_ place: DetailedPlace, from location: CLLocation?) -> String? {
    guard let location, let coordinate = place.coordinate else { return nil }
    let meters = location.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
    return Units.formatDistance(meters: meters)
}

// MARK: - Discover shelf

/// A shelf of tall photo cards, each with a glass title plate.
struct GuideShelf: View {
    let title: String
    let guides: [ActiveGuide]
    let onOpen: (ActiveGuide) -> Void

    var body: some View {
        if !guides.isEmpty {
            Section {
                Text(title)
                    .font(.title3.weight(.bold))
                    .padding(.horizontal, 16)
                    .accessibilityAddTraits(.isHeader)
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 0, trailing: 0))
                    .listRowSeparator(.hidden)
                ScrollView(.horizontal, showsIndicators: false) {
                    // Lazy: a card loads its photo only as it comes on screen, not the whole shelf at once.
                    LazyHStack(spacing: 12) {
                        ForEach(guides) { guide in
                            GuideCoverCard(guide: guide) { onOpen(guide) }
                        }
                    }
                }
                .safeAreaPadding(.horizontal, 16)
                .scrollClipDisabled()
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                .listRowSeparator(.hidden)
            }
        }
    }
}

private struct GuideCoverCard: View {
    let guide: ActiveGuide
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Color.clear
                .frame(width: 250, height: 320)
                .overlay {
                    if let cover = guide.cover {
                        PlaceThumbnail(url: guide.photoURL(cover, 700), place: cover, side: nil, cornerRadius: 30)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                .overlay(alignment: .topLeading) {
                    Image(systemName: guide.symbol)
                        .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                        .frame(width: 42, height: 42)
                        .glassEffect(.regular, in: Circle())
                        .padding(12)
                }
                .overlay(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(guide.title).font(.title3.weight(.bold)).lineLimit(2)
                        Text(guide.subtitle).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(10)
                }
                .contentShape(RoundedRectangle(cornerRadius: 30))
        }
        .buttonStyle(.pressableCard(cornerRadius: 30))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(guide.title), \(guide.subtitle)")
        .accessibilityIdentifier("guideCard-\(guide.id)")
    }
}

// MARK: - Guide page

struct GuideDetailScreen: View {
    let guide: ActiveGuide
    let currentLocation: CLLocation?
    let onShowOnMap: () -> Void
    let onSelectPlace: (DetailedPlace) -> Void
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                hero
                Button(action: onShowOnMap) {
                    Label("Show on Map", systemImage: "map.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .glassEffect(.regular.tint(.accentColor).interactive(), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("guideShowOnMap")

                GlassEffectContainer(spacing: 10) {
                    // Lazy: a card loads its photo only as it comes on screen, not the whole shelf at once.
                    LazyVStack(spacing: 10) {
                        ForEach(Array(guide.places.enumerated()), id: \.element.id) { index, place in
                            GuidePlaceRow(number: index + 1, place: place,
                                          url: guide.photoURL(place, 300),
                                          distance: guideDistance(place, from: currentLocation)) {
                                onSelectPlace(place)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)

                Text(guide.footer)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
            }
        }
        .ignoresSafeArea(edges: .top)
        .background(.background)
    }

    private var hero: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: 360)
            .overlay {
                if let cover = guide.cover {
                    PlaceThumbnail(url: guide.photoURL(cover, 1000), place: cover, side: nil, cornerRadius: 0)
                }
            }
            .clipped()
            .overlay(alignment: .topTrailing) {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .scaledFont(size: 16, weight: .bold, relativeTo: .body)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: Circle())
                }
                .buttonStyle(.plain)
                .padding(.top, 56)
                .padding(.trailing, 16)
                .accessibilityLabel("Close guide")
            }
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 4) {
                    Label(guide.title, systemImage: guide.symbol)
                        .font(.title.weight(.bold))
                    Text(guide.subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .padding(14)
            }
    }
}

private struct GuidePlaceRow: View {
    let number: Int
    let place: DetailedPlace
    let url: URL?
    let distance: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                PlaceThumbnail(url: url, place: place, side: 78, cornerRadius: 18)
                    .overlay(alignment: .topLeading) {
                        Text("\(number)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .frame(width: 24, height: 24)
                            .glassEffect(.regular, in: Circle())
                            .padding(4)
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(place.displayName?.text ?? "Place")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    GuideMeta(place: place, distance: distance)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(10)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 26))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("guidePlaceRow")
    }
}

private struct GuideMeta: View {
    let place: DetailedPlace
    let distance: String?

    var body: some View {
        let parts = [place.primaryTypeDisplayName?.text, distance].compactMap { $0 }.joined(separator: " · ")
        HStack(spacing: 4) {
            if let rating = place.rating {
                Text("\(Image(systemName: "star.fill")) \(String(format: "%.1f", rating))")
                    .foregroundStyle(.orange)
            }
            if !parts.isEmpty {
                Text(parts).foregroundStyle(.secondary)
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
    }
}

// MARK: - On the map

/// A numbered pin: glass at rest, tinted and larger when its card is the one in focus.
struct GuidePin: View {
    let number: Int
    let isFocused: Bool
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onTap) {
            Text("\(number)")
                .font((isFocused ? Font.headline : Font.subheadline).weight(.bold).monospacedDigit())
                .foregroundStyle(isFocused ? Color.white : Color.primary)
                .frame(width: isFocused ? 44 : 32, height: isFocused ? 44 : 32)
                .glassEffect(isFocused ? .regular.tint(.accentColor) : .regular, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: isFocused ? 8 : 3, y: 2)
                // Drawn at 32 pt out of focus, but always a 44 pt target.
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: isFocused)
        .accessibilityLabel("Stop \(number)")
    }
}

/// The glass strip over the map: a title bar with a close button, and place cards that page
/// sideways. Swiping changes `focus`, which the map answers by flying to that place.
struct GuideMapStrip: View {
    /// Two lines of name and one of details, at the text size in use.
    @ScaledMetric(relativeTo: .subheadline) private var cardTextHeight: CGFloat = 64
    private var cardHeight: CGFloat { max(92, cardTextHeight + 16) }

    let guide: ActiveGuide
    @Binding var focus: String?
    let currentLocation: CLLocation?
    let onOpen: (DetailedPlace) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Label(guide.title, systemImage: guide.symbol)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .glassEffect(.regular, in: Capsule())
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .scaledFont(size: 14, weight: .bold, relativeTo: .subheadline)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close guide")
                .accessibilityIdentifier("guideClose")
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(guide.stops) { stop in
                        Button { onOpen(stop.place) } label: {
                            HStack(spacing: 10) {
                                PlaceThumbnail(url: guide.photoURL(stop.place, 300), place: stop.place, side: 76, cornerRadius: 16)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(stop.number). \(stop.place.displayName?.text ?? "Place")")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    GuideMeta(place: stop.place, distance: guideDistance(stop.place, from: currentLocation))
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(8)
                            .frame(width: 300, height: cardHeight)
                            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(stop.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $focus)
            .safeAreaPadding(.horizontal, 16)
            .scrollClipDisabled()
            // A horizontal ScrollView is happy to take all the height it's offered, which put the
            // strip mid-screen; the cards are one height, which only the text size changes.
            .frame(height: cardHeight + 4)
        }
    }
}
