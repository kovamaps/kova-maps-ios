import CoreLocation
import MapKit
import SwiftUI

struct PlaceDetailContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    let result: SearchResult
    let currentLocation: CLLocation?
    let directionsViewModel: DirectionsViewModel
    let favoritesStore: FavoritesStore
    /// Pulled down to the peek height: show the name and the three buttons, not a slice of
    /// the photo. Apple's peek is the title row, and the photo strip read as "trees".
    var isCollapsed = false
    /// Set when the card is opened from Add Stop on a trip: the main button then reads
    /// "Add Stop" and does this, since Directions would throw the running trip away.
    var stopAction: (() -> Void)? = nil
    /// The place, when the caller already holds Google's record of it.
    var knownPlace: DetailedPlace? = nil
    let onClose: () -> Void

    @State private var viewModel = PlaceDetailViewModel()
    @State private var scrollWidth: CGFloat = 0
    @State private var lightbox: LightboxSelection?
    @State private var lookAroundScene: MKLookAroundScene?
    @State private var isShowingLookAround = false
    /// Apple's own record of this place, resolved on demand for `mapItemDetailSheet`. Nil until
    /// someone asks for it — it costs a network round trip and most people never will.
    @State private var appleMapItem: MKMapItem?
    @State private var isShowingAppleCard = false
    @State private var isResolvingAppleCard = false
    /// Bumped as the card moves to another place, so an answer for the last one is dropped.
    @State private var cardGeneration = 0
    /// Which of the place's photos read as menu pages — see `MenuPhotoDetector`.
    @State private var menuPhotoNames: Set<String> = []
    /// Where the floating share button and the star/close pair sit, in `cardSurface` space.
    /// The hero photo is a button too, and it leaves these patches out of its tap area.
    @State private var leadingControlsFrame: CGRect = .null
    @State private var trailingControlsFrame: CGRect = .null
    /// A favorite holding Home or Work or a custom name, whose unsave from the star waits on a
    /// confirmation (`FavoritesStore.toggleUnlessConfirming`).
    @State private var pendingUnsave: FavoritePlace?

    /// The card's own coordinate space, shared by the floating controls (outside the scroll view)
    /// and the hero (inside it), so one can be measured against the other.
    private static let cardSurface = "placeCardSurface"

    var body: some View {
        Group {
            if isCollapsed {
                collapsedPeek
            } else {
                fullCard
            }
        }
        .confirmingUnsave($pendingUnsave, in: favoritesStore)
    }

    private var collapsedPeek: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                let name = viewModel.place?.displayName?.text ?? result.title
                Text(result.airportSpot?.title(name) ?? name)
                    .font(.headline)
                    .lineLimit(1)
                let kind = viewModel.place?.primaryTypeDisplayName?.text
                if let type = result.airportSpot?.subtitle(kind: kind) ?? kind ?? (result.subtitle.isEmpty ? nil : result.subtitle) {
                    Text(type).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            floatingHeaderControls
                .padding(0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: result.id) {
            if let knownPlace { viewModel.adopt(knownPlace) }
            if viewModel.place == nil { await viewModel.load(for: result) }
        }
    }

    private var fullCard: some View {
        ZStack(alignment: .top) {
            // Explicitly vertical: without this, any section that measures wider than the sheet
            // lets the whole card pan sideways.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    if let place = viewModel.place {
                        if let spot = result.airportSpot {
                            airportHeader(place, spot: spot)
                        } else {
                            heroHeader(place)
                                .bleedsThroughHorizontalSafeArea()
                            titleBlock(place)
                                .padding(.horizontal)
                                .padding(.top, 14)
                            primaryActionRow(place)
                                .padding(.horizontal)
                                .bleedsThroughHorizontalSafeArea()
                                .padding(.top, 16)
                        }
                        // A parked car is a pin, not a place to keep in a list.
                        if !result.isParkedCar {
                            CollectionsButton(result: result)
                                .tint(linkColor)
                                .padding(.horizontal)
                        }
                        // Photos straight under the actions, the way Google Maps leads with
                        // them — below the stats they were a scroll away on a short card.
                        if let photos = place.photos, !photos.isEmpty {
                            photoShowcase(photos)
                                .bleedsThroughHorizontalSafeArea()
                                .padding(.top, 18)
                        }

                        menuSection(place)

                        if result.airportSpot == nil {
                            statStrip(place)
                                .padding(.horizontal)
                                .bleedsThroughHorizontalSafeArea()
                                .padding(.top, 18)
                        }

                        lookAroundSection()

                        // Reviews and the blurb are fetched only once this point scrolls into
                        // reach (within a screen of the top), which is what keeps most opens out
                        // of Google's priciest tier.
                        Color.clear.frame(height: 1)
                            .onGeometryChange(for: Bool.self) { $0.frame(in: .named("placeDetailScroll")).minY < 900 } action: { near in
                                if near { viewModel.loadReviews() }
                            }

                        if !place.isFromGoogle, !result.isFacility {
                            appleCardPrompt
                            if viewModel.signInForMore {
                                Text("Sign in from your profile to see photos, ratings and hours here.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal)
                                    .padding(.top, 6)
                                    .accessibilityIdentifier("placeSignInForMore")
                            }
                        }
                        aboutSection(place)
                        ratingsSection(place)
                        goodToKnowSection(place)
                        hoursSection(place)
                        // A facility has a row there only if it came with an address.
                        if !result.isFacility || place.formattedAddress != nil { detailsSection(place) }
                        if place.isFromGoogle {
                            GoogleMapsAttribution()
                                .padding(.horizontal)
                                .padding(.top, 24)
                        }
                    } else if viewModel.isLoading {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 80)
                    } else if let errorMessage = viewModel.errorMessage {
                        VStack(spacing: 14) {
                            Text(result.title).font(.title2.weight(.bold))
                            Button(action: openDirections) {
                                Label(stopAction == nil ? "Directions" : "Add Stop", systemImage: stopAction == nil ? "car.fill" : "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            if !result.isParkedCar { CollectionsButton(result: result) }
                            appleCardPrompt
                            Text(errorMessage)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding()
                        .padding(.top, 40)
                    }
                }
                .padding(.bottom, 40)
                // Pin content to the scroll view's own width so no section can widen the card.
                // Measured live rather than `containerRelativeFrame`: that kept the width the
                // scroll view had when iPhone Duo's status rail was still up, and after a
                // fold the card's content sat 40pt narrower than the card.
                .frame(width: scrollWidth > 0 ? scrollWidth : nil)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scrollWidth = $0 }
            .scrollIndicators(.hidden)
            .scrollClipDisabled(false)
            .coordinateSpace(name: "placeDetailScroll")
            .measuresHorizontalSafeArea()

            floatingHeaderControls
                .clearsReservedRegions()
        }
        .coordinateSpace(name: Self.cardSurface)
        .task(id: result.id) {
            // The card is reused from one place to the next: the last place's Apple record and
            // menu pages must not answer for this one.
            cardGeneration &+= 1
            appleMapItem = nil
            isResolvingAppleCard = false
            menuPhotoNames = []
            if let knownPlace, knownPlace.isFromGoogle, !result.isParkedCar, !result.isFacility {
                viewModel.adopt(knownPlace)
            } else {
                await viewModel.load(for: result)
            }
        }
        // Beside the details, not before them: every card used to wait for Apple's street view
        // before it even asked for the place.
        .task(id: result.id) {
            lookAroundScene = nil
            // The street outside says nothing about a lift or a gate.
            guard !result.isParkedCar, !result.isFacility, result.airportSpot == nil else { return }
            let scene = try? await MKLookAroundSceneRequest(coordinate: result.coordinate).scene
            if !Task.isCancelled { lookAroundScene = scene }
        }
        .fullScreenCover(item: $lightbox) { selection in
            PhotoLightbox(
                photos: selection.photos,
                startIndex: selection.index,
                urlProvider: { viewModel.photoURL(for: $0, maxWidthPx: 1600) }
            )
        }
        .mapItemDetailSheet(isPresented: $isShowingAppleCard, item: appleMapItem)
        .fullScreenCover(isPresented: $isShowingLookAround) {
            if let lookAroundScene {
                // Navigation on here, unlike the inline preview: this is the actual Look Around,
                // and walking down the street is the entire point of opening it.
                ZStack(alignment: .topTrailing) {
                    LookAroundPreview(initialScene: lookAroundScene, badgePosition: .bottomTrailing)
                        .ignoresSafeArea()
                    Button {
                        isShowingLookAround = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white, .black.opacity(0.4))
                            .padding()
                            // The padding is part of the target: without a shape only the glyph
                            // answered, and a near miss went to the street view underneath.
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close Look Around")
                    .accessibilityIdentifier("closeLookAroundButton")
                }
            }
        }
    }

    private func openLightbox(_ photos: [DetailedPlace.Photo], at index: Int) {
        lightbox = LightboxSelection(photos: photos, index: index)
    }

    // MARK: Apple-style header

    /// Floating share/close buttons that sit over the hero photo, always reachable.
    ///
    /// The hero photo under them is itself a button (it opens the photo viewer), and on a phone
    /// a tap on the star or X landed on the photo instead. So each control answers a full 44pt
    /// square, and the hero leaves the patches measured here out of its own tap area — under a
    /// control there is nothing else to win the tap.
    private var floatingHeaderControls: some View {
        HStack {
            ShareLink(item: shareText) {
                floatingCircle("square.and.arrow.up")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("shareDetailButton")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.cardSurface)) } action: {
                // The collapsed peek has no hero and isn't inside the card's space.
                if !isCollapsed { leadingControlsFrame = $0 }
            }
            if !isCollapsed { Spacer() }
            // Default spacing (8pt) is less than the two targets' 10pt of bleed, so they share a
            // 2pt sliver, which the X (drawn later) wins. Wider spacing would move the star.
            HStack {
                Button {
                    pendingUnsave = favoritesStore.toggleUnlessConfirming(result)
                } label: {
                    floatingCircle(isFavorite ? "star.fill" : "star", tint: isFavorite ? .yellow : .primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isFavorite ? "Remove from Favorites" : "Add to Favorites")
                .accessibilityIdentifier("favoriteButton")
                Button(action: onClose) {
                    floatingCircle("xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("closeDetailButton")
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.cardSurface)) } action: {
                if !isCollapsed { trailingControlsFrame = $0 }
            }
        }
        // Right in the corners, the way Apple's close button sits: the card already measures the
        // status rail, and with the bar back to horizontal there's nothing in the corner to avoid.
        .padding(.horizontal, isCollapsed ? 0 : 8)
        .padding(.top, isCollapsed ? 0 : 8)
    }

    private var isFavorite: Bool {
        favoritesStore.isFavorite(result)
    }

    /// A 34pt circle that answers taps across a 44pt square. The negative padding hands the
    /// layout back its 34pt, so the buttons sit exactly where they always did (and nothing moves
    /// on iPhone Duo, whose corners are measured to the point).
    private func floatingCircle(_ systemName: String, tint: Color = .primary) -> some View {
        Image(systemName: systemName)
            .scaledFont(size: 15, weight: .bold, relativeTo: .subheadline)
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(.regularMaterial, in: Circle())
            .frame(width: Self.controlHitSide, height: Self.controlHitSide)
            .contentShape(Rectangle())
            .padding(-(Self.controlHitSide - 34) / 2)
    }

    /// Apple's minimum tap target. The extra 5pt on each side isn't part of the layout, so on
    /// iPhone Duo `clearsReservedRegions` still steps the 34pt circles clear of the clock and the
    /// invisible edge of a target may reach into the reserved region, which costs nothing.
    private static let controlHitSide: CGFloat = 44
    private static let heroExclusionMargin: CGFloat = 14

    /// The patches the hero leaves untappable: each control cluster's 44pt hit area plus a
    /// margin about a fingertip's radius wide, so a touch on a control's edge isn't shared
    /// with the photo either. A tap in the margin, off the controls, does nothing.
    private var heroExcludedRegions: [CGRect] {
        let grow = (Self.controlHitSide - 34) / 2 + Self.heroExclusionMargin
        let regions = [leadingControlsFrame, trailingControlsFrame]
            .filter { !$0.isNull && !$0.isEmpty }
            .map { $0.insetBy(dx: -grow, dy: -grow) }
        // Merged when they touch (a very narrow card): the hero's shape is even-odd filled, and
        // an overlap would read as photo again.
        if regions.count == 2, regions[0].intersects(regions[1]) { return [regions[0].union(regions[1])] }
        return regions
    }

    private var shareText: String {
        [viewModel.place?.displayName?.text ?? result.title, viewModel.place?.formattedAddress]
            .compactMap { $0 }
            .joined(separator: " — ")
    }

    /// Edge-to-edge hero photo with a gradient scrim, like Apple's place cards.
    ///
    /// Pulling down on an Apple place card stretches the photo to fill the overscroll instead of
    /// exposing empty space above it. `GeometryReader` reads how far the header has been dragged
    /// past its resting position (a positive `minY` in the scroll view's own coordinate space) and
    /// grows the photo by exactly that amount while pulling it back up by the same amount, so its
    /// bottom edge never moves — only the top stretches.
    @ViewBuilder
    private func heroHeader(_ place: DetailedPlace) -> some View {
        if let photo = place.photos?.first {
            GeometryReader { proxy in
                let stretch = max(0, proxy.frame(in: .named("placeDetailScroll")).minY)
                // The label's top-left in card space: the header's frame, lifted by the stretch.
                // The holes are in the label's own space, which relies on `.offset(y: -stretch)`
                // staying on the Button, outside the label's `contentShape`.
                let onCard = proxy.frame(in: .named(Self.cardSurface))
                let holes = heroExcludedRegions.map { $0.offsetBy(dx: -onCard.minX, dy: -(onCard.minY - stretch)) }
                Button {
                    openLightbox(place.photos ?? [], at: 0)
                } label: {
                    photoImage(photo, contentMode: .fill)
                        .frame(width: proxy.size.width, height: 230 + stretch)
                        .clipped()
                        .overlay(alignment: .bottom) {
                            // A light fade so the title reads over the photo's lower edge;
                            // the heavy black one made the whole card look dark.
                            LinearGradient(
                                colors: [.clear, .black.opacity(0.28)],
                                startPoint: .center,
                                endPoint: .bottom
                            )
                            .frame(height: 90)
                        }
                        // The tap area is the visible photo minus the floating controls. Without
                        // a shape the hit area was the image's own frame, which `.fill` grows
                        // past the clip on every side.
                        .contentShape(.interaction, HeroTapShape(holes: holes), eoFill: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Photos")
                .accessibilityHint("Opens the photo viewer")
                .accessibilityIdentifier("placeHeroPhoto")
                .offset(y: -stretch)
            }
            .frame(height: 230)
        } else if let cover = PlacePhoto.url(for: place, maxWidthPx: 400) {
            // No Google photos on this card yet (still loading, or Google is off for now): the
            // cover its list row already showed, from the phone only. Never a purchase of its
            // own, so it can't buy the photo the full card is about to fetch anyway.
            CachedCoverPhoto(url: cover)
        } else {
            Color.clear.frame(height: 56)
        }
    }

    /// A place inside an airport, laid out as Apple's card for one: its name between the share and close
    /// buttons, what and where it is, a row of small buttons, then its hours, rating and distance.
    private func airportHeader(_ place: DetailedPlace, spot: AirportSpot) -> some View {
        VStack(spacing: 0) {
            Text(spot.title(place.displayName?.text ?? result.title))
                .scaledFont(size: 24, weight: .bold, relativeTo: .title2)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                // Clear of the buttons over the card's corners, the wider pair on the right.
                .padding(.horizontal, 88)
                .padding(.top, 12)
                .frame(minHeight: 46)
            Text(spot.subtitle(kind: place.primaryTypeDisplayName?.text))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier("airportPlaceSubtitle")
            HStack(spacing: 12) {
                Button(action: openDirections) {
                    Label(stopAction == nil ? "Directions" : "Add Stop", systemImage: stopAction == nil ? "car.fill" : "plus")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 18)
                        .frame(minHeight: 44)
                        .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("getDirectionsButton")
                if let phone = place.internationalPhoneNumber, let url = RemoteConfig.webURL(phone, purpose: .phone) {
                    roundAction("phone.fill", label: "Call") { UIApplication.shared.open(url) }
                }
                if let website = place.websiteUri.flatMap({ RemoteConfig.webURL($0, purpose: .place) }) {
                    roundAction("safari.fill", label: "Website") { UIApplication.shared.open(website) }
                }
            }
            .padding(.top, 14)
            statStrip(place).padding(.top, 18)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    /// The app's teal, lighter for a card over an airport's navy ground at night, where it can't be read.
    private var linkColor: Color {
        result.airportSpot != nil && colorScheme == .dark ? .accentColor.mix(with: .white, by: 0.5) : .accentColor
    }

    private func roundAction(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                .foregroundStyle(linkColor)
                .frame(width: 44, height: 44)
                .background(.thinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Name, category · price, and neighborhood.
    private func titleBlock(_ place: DetailedPlace) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(place.displayName?.text ?? result.title)
                .scaledFont(size: 30, weight: .bold, relativeTo: .title)
                .lineLimit(2)
            HStack(spacing: 6) {
                if let type = place.primaryTypeDisplayName?.text {
                    Text(type)
                }
                if let price = place.priceIndicator {
                    Text("·")
                    Text(price)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Directions (filled blue, with ETA when known) + Call + Website, matching Apple.
    private func primaryActionRow(_ place: DetailedPlace) -> some View {
        HStack(spacing: 10) {
            Button(action: openDirections) {
                VStack(spacing: 3) {
                    Image(systemName: stopAction == nil ? "car.fill" : "plus").scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                    Text(stopAction == nil ? "Directions" : "Add Stop").font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityIdentifier("getDirectionsButton")
            Button {
                pendingUnsave = favoritesStore.toggleUnlessConfirming(result)
                if pendingUnsave == nil { Haptics.commit() }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: favoritesStore.isFavorite(result) ? "star.fill" : "star")
                        .scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                        .foregroundStyle(favoritesStore.isFavorite(result) ? Color.yellow : Color.accentColor)
                    Text(favoritesStore.isFavorite(result) ? "Saved" : "Save")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)

            if let phone = place.internationalPhoneNumber {
                secondaryAction(symbol: "phone.fill", title: "Call") {
                    if let url = RemoteConfig.webURL(phone, purpose: .phone) {
                        UIApplication.shared.open(url)
                    }
                }
            }
            if let website = place.websiteUri.flatMap({ RemoteConfig.webURL($0, purpose: .place) }) {
                secondaryAction(symbol: "safari.fill", title: "Website") {
                    UIApplication.shared.open(website)
                }
            }
        }
    }

    /// Shown when the card is built from Apple's data instead of Google's (Google unreachable,
    /// paused by `GoogleCallGate`, or no Google match): MapKit's own place card has Apple's
    /// photos, ratings and hours, so the user is one tap from them rather than left with a
    /// name and a phone number.
    private var appleCardPrompt: some View {
        Button {
            Task { await showAppleCard() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "apple.logo")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Photos, ratings and hours")
                        .font(.subheadline.weight(.semibold))
                    Text(isResolvingAppleCard ? "Loading…" : "View in Apple Maps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 16)
        .accessibilityHint("Opens Apple's place card")
    }

    /// Resolves and presents Apple's card for this place.
    ///
    /// The pin the rest of the card is built from is usually synthetic — a name and a coordinate
    /// we made an `MKMapItem` out of — and handed one of those, Apple's sheet can only show a
    /// street address, because there's no Apple place behind it. A tight local search around the
    /// coordinate is what turns it into Apple's actual record. If that finds nothing we present
    /// the synthetic item anyway: an address and a Directions button beats a dead button.
    private func showAppleCard() async {
        guard !isResolvingAppleCard else { return }
        if appleMapItem == nil {
            isResolvingAppleCard = true
            let asked = cardGeneration
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = result.title
            request.region = MKCoordinateRegion(
                center: result.coordinate, latitudinalMeters: 300, longitudinalMeters: 300
            )
            let matches = try? await MKLocalSearch(request: request).start().mapItems
            // Another place's card by now: its own state was reset when it opened.
            guard asked == cardGeneration else { return }
            appleMapItem = matches?.first ?? result.mapItem
            isResolvingAppleCard = false
        }
        isShowingAppleCard = true
    }

    private func secondaryAction(symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // Teal text on 15% teal over dark glass was unreadable on the Duo; the icon keeps
            // the tint, the label reads in the primary colour on real material.
            VStack(spacing: 3) {
                Image(systemName: symbol).scaledFont(size: 17, weight: .semibold, relativeTo: .body)
                    .foregroundStyle(Color.accentColor)
                Text(title).font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.pressableRow(cornerRadius: 14))
    }

    /// Hours / Rating / Distance columns under the action buttons.
    private func statStrip(_ place: DetailedPlace) -> some View {
        HStack(alignment: .top, spacing: 0) {
            if let openNow = place.currentOpeningHours?.openNow {
                statColumn(title: "Hours") {
                    Text(openNow ? "Open" : "Closed")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(openNow ? .green : .red)
                }
            }
            if let rating = place.rating {
                statColumn(title: "Google (\(place.userRatingCount ?? 0))") {
                    HStack(spacing: 3) {
                        Image(systemName: "star.fill").font(.caption).foregroundStyle(.orange)
                        Text(String(format: "%.1f", rating)).font(.subheadline.weight(.semibold))
                    }
                }
            }
            if let distance = distanceText(place) {
                statColumn(title: "Distance") {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                            .font(.caption2).foregroundStyle(.secondary)
                        Text(distance).font(.subheadline.weight(.semibold))
                    }
                }
            }
        }
    }

    private func statColumn<Content: View>(title: String, @ViewBuilder value: () -> Content) -> some View {
        VStack(spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            value()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        // Equal thirds that shrink text rather than widening the row.
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func distanceText(_ place: DetailedPlace) -> String? {
        guard let currentLocation, let coordinate = place.coordinate else { return nil }
        let meters = currentLocation.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return Units.formatDistance(meters: meters)
    }

    /// Horizontally scrolling photo cards, mirroring Apple's "From the Business / All Photos".
    private func photoShowcase(_ photos: [DetailedPlace.Photo]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // Lazy: every photo is a billed Google request. Only the cards on screen as the card
            // opens (the first one or two at 200 pt) load; the rest load as they're swiped to.
            // The per-device photo budget (`GoogleCallGate`) still caps them. Must stay lazy:
            // `PlacePhotoShowcaseTests` pins it.
            LazyHStack(spacing: 10) {
                ForEach(Array(photos.prefix(10).enumerated()), id: \.element.id) { index, photo in
                    Button {
                        openLightbox(photos, at: index)
                    } label: {
                        photoImage(photo, contentMode: .fill)
                            .frame(width: 200, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            // Clipping doesn't trim the hit area: a `.fill` photo answered taps
                            // well outside its card. The shape keeps the tap to what's visible.
                            .contentShape(.interaction, RoundedRectangle(cornerRadius: 14))
                            .overlay(alignment: .topLeading) {
                                if index == 0 {
                                    Text("All Photos")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .shadow(radius: 3)
                                        .padding(10)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    /// The place's Menu block, in glass: what a meal costs, the menu pages themselves, and a way
    /// to the full menu.
    ///
    /// The Places API gives apps no menu data and doesn't label which photos are menus, so the
    /// pages are found on device by `MenuPhotoDetector` reading the place's own photos for
    /// text and prices. The price is Google's typical spend per person. Shown for places that
    /// serve food, or that have a price range or menu pages to show regardless.
    @ViewBuilder
    private func menuSection(_ place: DetailedPlace) -> some View {
        let servesFood = place.dineIn == true || place.takeout == true || place.delivery == true
        let price = place.priceRange?.formatted
        let pages = (place.photos ?? []).filter { menuPhotoNames.contains($0.name) }
        let fullMenu = (place.googleMapsUri ?? place.websiteUri).flatMap({ RemoteConfig.webURL($0, purpose: .place) })
        if servesFood || price != nil || !pages.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Menu")
                        .font(.title2.weight(.bold))
                    Spacer()
                    if let price {
                        // Per person, as Google reports it — the number you actually budget by.
                        HStack(spacing: 4) {
                            Text(price).font(.subheadline.weight(.semibold))
                            Text("per person").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassEffect(.regular.tint(.accentColor.opacity(0.18)), in: Capsule())
                        .accessibilityElement(children: .combine)
                    }
                }

                if !pages.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(pages) { photo in
                                Button {
                                    openLightbox(pages, at: pages.firstIndex { $0.id == photo.id } ?? 0)
                                } label: {
                                    photoImage(photo, contentMode: .fill)
                                        .frame(width: 150, height: 200)
                                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                        .contentShape(.interaction, RoundedRectangle(cornerRadius: 16, style: .continuous))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                .strokeBorder(.white.opacity(0.35), lineWidth: 0.5)
                                        }
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Menu page")
                            }
                        }
                    }
                    .scrollClipDisabled()
                }

                if let fullMenu, servesFood {
                    Button {
                        openURL(fullMenu)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "menucard")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                            Text(pages.isEmpty ? "See the menu" : "Full menu")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(place.googleMapsUri != nil ? "Google Maps" : "Website")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(place.googleMapsUri != nil ? "Opens Google Maps" : "Opens the website")
                }
            }
            .padding(16)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.horizontal)
            .bleedsThroughHorizontalSafeArea()
            .padding(.top, 16)
            .task(id: place.id) {
                guard servesFood, let photos = place.photos, !photos.isEmpty else { return }
                let candidates = photos.prefix(10).compactMap { photo in
                    viewModel.photoURL(for: photo).map { (name: photo.name, url: $0) }
                }
                // Reads only photos already on the device (no billed fetch of its own), so it's
                // rerun as the showcase is swiped and more photos arrive.
                menuPhotoNames = Set(await MenuPhotoDetector.shared.menuPhotoNames(placeID: place.id, photos: candidates))
                let urls = Set(candidates.map(\.url))
                for await loaded in NotificationCenter.default.notifications(named: GooglePhotoLoader.didLoad) {
                    // Only this place's photos (at any width the detector would accept).
                    guard let url = loaded.object as? URL,
                          urls.contains(url) || candidates.contains(where: { GooglePhotoLoader.largerVariants(of: $0.url).contains(url) })
                    else { continue }
                    menuPhotoNames = Set(await MenuPhotoDetector.shared.menuPhotoNames(placeID: place.id, photos: candidates))
                }
            }
        }
    }

    /// Apple's Look Around block, as it appears on their own place cards.
    ///
    /// This used to be a bare 150pt preview with nothing around it, which read as a photo of the
    /// street rather than something you could walk down. Three things make the difference, and
    /// all three are how Apple presents it: a titled section so it's announced like every other
    /// block on the card, a taller frame so the street is actually legible, and tapping it going
    /// full screen. Navigation is off in the inline preview on purpose — dragging to look around
    /// inside a 200pt window sitting in a scroll view fights the scroll for the same gesture,
    /// and Apple doesn't let you steer the thumbnail either. You tap, then you look around.
    @ViewBuilder
    private func lookAroundSection() -> some View {
        if let scene = lookAroundScene {
            sectionContainer(title: "Look Around") {
                Button {
                    isShowingLookAround = true
                } label: {
                    LookAroundPreview(
                        initialScene: scene,
                        allowsNavigation: false,
                        badgePosition: .bottomTrailing
                    )
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .allowsHitTesting(false)
                    .overlay(alignment: .topLeading) {
                        Label(result.title, systemImage: "binoculars.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.45), in: Capsule())
                            .padding(10)
                    }
                }
                .buttonStyle(PressableCardStyle())
                .accessibilityIdentifier("placeLookAround")
                .accessibilityLabel("Look Around \(result.title)")
            }
        }
    }

    @ViewBuilder
    private func aboutSection(_ place: DetailedPlace) -> some View {
        if let description = place.descriptionText, !description.isEmpty {
            sectionContainer(title: "About") {
                Text(description)
                    .font(.body)
                    .foregroundStyle(.primary)
            }
        }
    }

    @ViewBuilder
    private func ratingsSection(_ place: DetailedPlace) -> some View {
        if let reviews = place.reviews, !reviews.isEmpty {
            sectionContainer(title: "Ratings & Reviews") {
                VStack(spacing: 14) {
                    ForEach(reviews.prefix(5)) { review in
                        ReviewRow(review: review)
                        if review.id != reviews.prefix(5).last?.id { Divider() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func goodToKnowSection(_ place: DetailedPlace) -> some View {
        let items = place.goodToKnow
        if !items.isEmpty {
            sectionContainer(title: "Good to Know") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items, id: \.label) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.symbol)
                                .scaledFont(size: 15, relativeTo: .subheadline)
                                .frame(width: 24)
                                .foregroundStyle(.primary)
                            Text(item.label).font(.body)
                            Spacer()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func hoursSection(_ place: DetailedPlace) -> some View {
        if let hours = place.currentOpeningHours, let descriptions = hours.weekdayDescriptions, !descriptions.isEmpty {
            sectionContainer(title: "Hours") {
                VStack(alignment: .leading, spacing: 8) {
                    if let openNow = hours.openNow {
                        Text(openNow ? "Open" : "Closed")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(openNow ? .green : .red)
                    }
                    ForEach(descriptions, id: \.self) { line in
                        Text(line)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func detailsSection(_ place: DetailedPlace) -> some View {
        sectionContainer(title: "Details") {
            VStack(spacing: 0) {
                if let phone = place.internationalPhoneNumber {
                    detailRow(label: "Phone", value: phone, isLink: true) {
                        if let url = RemoteConfig.webURL(phone, purpose: .phone) {
                            UIApplication.shared.open(url)
                        }
                    }
                    Divider()
                }
                if let websiteUri = place.websiteUri, let url = RemoteConfig.webURL(websiteUri, purpose: .place) {
                    detailRow(label: "Website", value: url.host ?? websiteUri, isLink: true) {
                        UIApplication.shared.open(url)
                    }
                    Divider()
                }
                if let local = result.nycPlace, local.id == place.id {
                    if let hours = local.hours {
                        detailRow(label: "Hours", value: hours, isLink: false, action: nil)
                        Divider()
                    }
                    // No tag means nobody mapped it, which is not the same as "no": leave the row out.
                    if let wheelchair = local.wheelchair {
                        detailRow(label: "Wheelchair access", value: wheelchair.capitalized,
                                  isLink: false, action: nil)
                    }
                    Link("Overture Maps · Foursquare OS Places",
                         destination: URL(string: "https://docs.overturemaps.org/attribution/")!)
                        .font(.caption)
                    Link(NYCPlaces.attribution,
                         destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                        .font(.caption)
                        .padding(.vertical, 8)
                    Divider()
                }
                if let address = place.formattedAddress {
                    detailRow(label: "Address", value: address, isLink: false, action: nil)
                    Divider()
                }
                // Apple's own place card, drawn by MapKit rather than by us: their photography,
                // their hours, their Look Around entry, in a sheet we don't lay out a pixel of.
                // It's the one piece of genuinely first-party Apple Maps UI a third-party app
                // can put on screen.
                //
                // A row down here rather than a chip in the action row at the top, because that
                // row sizes its buttons equally and a fifth one squeezed "Directions" — the one
                // thing everybody opens this card to press — down to a truncated stub. It also
                // belongs here on the merits: Google's reviews, photos and hours are richer in
                // most places anyone actually searches for, so Apple's card is the second
                // opinion, not the default. Both, not either.
                // Nothing for Apple to find by the name "Restroom" or "Gate C102".
                if !result.isFacility {
                    detailRow(
                        label: "Apple Maps",
                        value: isResolvingAppleCard ? "Loading…" : "View place card",
                        isLink: true
                    ) {
                        Task { await showAppleCard() }
                    }
                }
            }
        }
    }

    private func detailRow(label: String, value: String, isLink: Bool, action: (() -> Void)?) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Group {
                if let action {
                    Button(action: action) {
                        Text(value)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(isLink ? linkColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(value)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(.primary)
                }
            }
            .font(.body)
        }
        .padding(.vertical, 12)
    }

    private func sectionContainer<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.title2.weight(.bold))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .bleedsThroughHorizontalSafeArea()
        .padding(.top, 26)
    }

    // MARK: Shared

    private func photoImage(_ photo: DetailedPlace.Photo, contentMode: ContentMode) -> some View {
        Group {
            if let url = viewModel.photoURL(for: photo) {
                GooglePhotoImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().aspectRatio(contentMode: contentMode)
                    case .empty:
                        Rectangle().fill(.quaternary)
                    case .failure:
                        // Not the loading tile: a photo that won't come says so, as Apple's do.
                        Rectangle().fill(.quaternary)
                            .overlay {
                                Image(systemName: "photo")
                                    .font(.title2)
                                    .foregroundStyle(.tertiary)
                            }
                            .accessibilityLabel("Photo unavailable")
                    }
                }
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .clipped()
    }

    private func openDirections() {
        if let stopAction { return stopAction() }
        directionsViewModel.start(destination: result, from: currentLocation)
    }
}


/// A place card's cover from the phone's photo cache only: the photo its list row showed, at once,
/// while the card's own photos load. Nothing cached: the card keeps its short photo-less header.
private struct CachedCoverPhoto: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: .infinity)
                    .frame(height: 230)
                    .clipped()
                    .accessibilityIdentifier("placeCachedCoverPhoto")
            } else {
                Color.clear.frame(height: 56)
            }
        }
        .task(id: url) { image = await GooglePhotoLoader.cached(url) }
    }
}

/// The hero photo's tap area: its whole frame, with holes where the floating controls sit.
/// Filled even-odd, so each hole (kept inside the frame and apart from the others) is cut out.
private struct HeroTapShape: Shape {
    var holes: [CGRect]

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        for hole in holes {
            let clipped = hole.intersection(rect)
            if !clipped.isNull, !clipped.isEmpty { path.addRect(clipped) }
        }
        return path
    }
}

/// iOS 26 Maps-style action chip: soft rounded-rect card, icon in a tinted circle up top,
/// label below, evenly filling the row rather than floating bare circles.



private struct ReviewRow: View {
    let review: DetailedPlace.Review

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let photoUri = review.authorAttribution?.photoUri, let url = URL(string: photoUri) {
                    AsyncImage(url: url) { phase in
                        if case .success(let image) = phase {
                            image.resizable().scaledToFill()
                        } else {
                            Circle().fill(.quaternary)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .clipShape(Circle())
                } else {
                    Circle().fill(.quaternary).frame(width: 32, height: 32)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(review.authorAttribution?.displayName ?? "Anonymous")
                        .font(.subheadline.weight(.medium))
                    if let rating = review.rating {
                        RatingStarsView(rating: rating, size: 10)
                    }
                }
                Spacer()
                if let relative = review.relativePublishTimeDescription {
                    Text(relative)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let text = review.text?.text {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
        }
        .padding(.vertical, 4)
    }
}

struct RatingStarsView: View {
    let rating: Double
    var size: CGFloat = 12

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                Image(systemName: symbolName(for: index))
                    .font(.system(size: size))
                    .foregroundStyle(.yellow)
            }
        }
    }

    private func symbolName(for index: Int) -> String {
        let filled = Double(index + 1)
        if rating >= filled {
            return "star.fill"
        } else if rating >= filled - 0.5 {
            return "star.leadinghalf.filled"
        } else {
            return "star"
        }
    }
}

/// Asks before a star unsaves a favorite holding Home or Work or a name the person gave it
/// (`FavoritesStore.unsavingNeedsConfirmation`); a plain favorite unsaves at once, without this.
/// Confirming removes exactly the favorite asked about, by its id.
private struct UnsaveFavoriteConfirmation: ViewModifier {
    @Binding var pending: FavoritePlace?
    let favoritesStore: FavoritesStore

    func body(content: Content) -> some View {
        content.confirmationDialog(
            pending.map { "Remove \($0.displayTitle) from Favorites?" } ?? "",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { favorite in
            Button("Remove", role: .destructive) {
                favoritesStore.remove(favorite)
                Haptics.commit()
            }
            Button("Cancel", role: .cancel) {}
        } message: { favorite in
            Text(Self.message(for: favorite))
        }
    }

    static func message(for favorite: FavoritePlace) -> String {
        if let role = favorite.role {
            return "It's your \(role.title). Removing it also clears your \(role.title)."
        }
        return "The name you gave it is removed with it."
    }
}

extension View {
    /// See `UnsaveFavoriteConfirmation`.
    func confirmingUnsave(_ pending: Binding<FavoritePlace?>, in favoritesStore: FavoritesStore) -> some View {
        modifier(UnsaveFavoriteConfirmation(pending: pending, favoritesStore: favoritesStore))
    }
}
