import Foundation
import OSLog
import Observation

@Observable
@MainActor
final class PlaceDetailViewModel {
    private(set) var place: DetailedPlace?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// The card fell back to MapKit because the proxy's signed-out allowance ran out; signing
    /// in would bring photos, ratings and hours back.
    private(set) var signInForMore = false

    #if DEBUG
    private var usesFixturePhoto: Bool {
        ClientCheckIn.isAutomatedRun && UserDefaults.standard.bool(forKey: "KovaStubPhotos")
    }
    #endif

    private let googleService: GooglePlacesService

    init(googleService: GooglePlacesService = GooglePlacesService()) {
        self.googleService = googleService
    }
    private let appleService = ApplePlacesService()

    /// Google is the only source that returns photos, ratings, reviews and hours, so the card
    /// asks it first. Apple is the fallback when there's no API key configured or the lookup
    /// fails — the card then renders name/category/address/phone only, which is genuinely all
    /// MapKit exposes, rather than showing an error over an otherwise usable place.
    /// Shows a place that is already in hand (a result from Add Stop's list) rather than
    /// looking it up again: the lookup is a paid request, and by name alone "bp" can miss.
    func adopt(_ known: DetailedPlace) {
        guard place?.id != known.id || enrichmentFailed else { return }
        enrichmentFailed = false
        loadGeneration &+= 1
        reviewsTask?.cancel()
        reviewsTask = nil
        detailsTask?.cancel()
        detailsTask = nil
        signInForMore = false
        errorMessage = nil
        isLoading = false
        place = known
        // A shelf or along-route result comes off the Pro-tier Nearby Search, which carries no
        // rating, hours, phone or Maps link (the proxy's Pro-tier Nearby mask). Show it at
        // once, then fill those in with the same single Details call a searched card makes.
        guard known.isFromGoogle, known.googleMapsUri == nil else { return }
        detailsTask = Task { [googleService] in
            let full = try? await googleService.details(placeID: known.id)
            guard !Task.isCancelled, self.place?.id == known.id else { return false }
            guard let full, full.id == known.id else {
                enrichmentFailed = true
                return false
            }
            self.place = full
            return true
        }
    }

    private var enrichmentFailed = false
    private var detailsTask: Task<Bool, Never>?
    /// Finds an address card's street line when it came without one (free: Apple's).
    var addressGeocoder: any BuildingGeocoder = AppleBuildingGeocoder()

    /// Which `load` is the card's own: one this card moved on from leaves the spinner alone.
    private var loadGeneration = 0

    func load(for result: SearchResult) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        enrichmentFailed = false
        isLoading = true
        errorMessage = nil
        signInForMore = false
        place = nil
        detailsTask?.cancel()
        detailsTask = nil
        reviewsTask?.cancel()
        reviewsTask = nil
        // A nearby business match could shift the directions destination away from the dock.
        // Nor is a restroom or a gate anything a search by name would find.
        if result.isBikeStation || result.isFacility {
            place = DetailedPlace(mapItem: result.mapItem)
            isLoading = false
            return
        }

        defer { if generation == loadGeneration { isLoading = false } }

        if result.isParkedCar {
            place = DetailedPlace(mapItem: result.mapItem)
            return
        }

        if let local = result.nycPlace {
            place = DetailedPlace(mapItem: result.mapItem, nycPlace: local)
            return
        }

        // A tapped building's address: Apple's own answer is the card, at no cost.
        if result.isAddress {
            var card = DetailedPlace(mapItem: result.mapItem, addressLine: result.addressLine)
            place = card
            // Saved before favourites kept the full address: Apple's (free) reverse lookup
            // gives the street line back.
            if card.formattedAddress == nil,
               let found = await SearchViewModel.lookUp(result.coordinate, with: addressGeocoder,
                                                        deadline: { try? await Task.sleep(for: SearchViewModel.buildingLookupTimeout) }),
               let line = found.fullAddress, !Task.isCancelled, place?.id == card.id {
                card.formattedAddress = line
                place = card
            }
            return
        }

        #if DEBUG
        // Exercise the real hero and lightbox controls with a locally drawn image. MapKit
        // supplies the selected place, but has no photo metadata of its own.
        if usesFixturePhoto {
            place = DetailedPlace(mapItem: result.mapItem, photos: [
                .init(name: "fixture", widthPx: 400, heightPx: 300, authorAttributions: nil)
            ])
            return
        }
        #endif

        if googleService.isConfigured {
            do {
                let found = try await Self.retryingOnce {
                    try await googleService.details(name: result.title, coordinate: result.coordinate)
                }
                // A lookup this card moved on from (another place tapped) doesn't overwrite it.
                guard !Task.isCancelled, generation == loadGeneration else { return }
                place = result.cardDetails(found)
                return
            } catch {
                // Moved on: no fallback lookup for a card nobody is looking at.
                if Task.isCancelled || generation != loadGeneration { return }
                signInForMore = GoogleCallGate.signingInWouldLift(.details) || GoogleCallGate.signingInWouldLift(.textSearch)
                Logger.places.error("Google Places details failed, falling back to MapKit: \(String(describing: error), privacy: .private)")
                // Fall through to MapKit rather than leaving the card empty.
            }
        }

        do {
            let found = try await appleService.findPlace(name: result.title, coordinate: result.coordinate)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            place = result.cardDetails(found)
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            if result.isIndoors {
                place = DetailedPlace(mapItem: result.mapItem)
            } else {
                errorMessage = "Couldn't load place details."
            }
        }
    }

    private var reviewsTask: Task<Void, Never>?

    /// Called when the card is scrolled near the reviews. One request per place, ever: the
    /// merged result goes back into the details cache.
    @discardableResult
    func loadReviews() -> Task<Void, Never>? {
        guard let place, place.isFromGoogle, place.reviews == nil, reviewsTask == nil else { return reviewsTask }
        let generation = loadGeneration
        reviewsTask = Task { [googleService, detailsTask] in
            // Add Stop's details already include reviews. Never cache a sparse nearby
            // record over the full response, even if the user scrolls immediately.
            defer { if generation == loadGeneration { reviewsTask = nil } }
            if let detailsTask, !(await detailsTask.value) { return }
            guard !Task.isCancelled else { return }
            guard let place = self.place, place.reviews == nil else { return }
            let merged = try? await googleService.reviews(for: place)
            guard !Task.isCancelled else { return }
            if let merged, self.place?.id == merged.id {
                self.place = merged
            }
        }
        return reviewsTask
    }

    /// One retry after a short pause: a single dropped request (radio waking up, a 5xx) used to
    /// land the card on the MapKit fallback, which has no photos, rating, hours or price.
    /// A real no-match fails the same way twice and still falls through.
    private static func retryingOnce<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch GooglePlacesError.noMatch {
            throw GooglePlacesError.noMatch
        } catch GooglePlacesError.disabled {
            // The spend gate said no; asking again 600ms later would only delay the fallback.
            throw GooglePlacesError.disabled
        } catch {
            // The card moved on: asking again would buy another Text Search for nobody.
            // (A shared lookup every other card left can end in CancellationError for this
            // still-open one: that is retried like any other failure.)
            if Task.isCancelled { throw error }
            try? await Task.sleep(for: .milliseconds(600))
            if Task.isCancelled { throw CancellationError() }
            return try await work()
        }
    }

    /// Only Google-sourced places carry photos; an Apple-sourced fallback has none, and this
    /// correctly returns nil for them rather than producing a dead URL.
    func photoURL(for photo: DetailedPlace.Photo, maxWidthPx: Int = 800) -> URL? {
        #if DEBUG
        if usesFixturePhoto, let place, let coordinate = place.coordinate {
            return PlacePhoto.url(matching: place.id, at: coordinate, maxWidthPx: maxWidthPx)
        }
        #endif
        return googleService.photoURL(photoName: photo.name, maxWidthPx: maxWidthPx)
    }
}
