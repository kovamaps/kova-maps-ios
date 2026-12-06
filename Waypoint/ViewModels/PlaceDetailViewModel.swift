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

    private let googleService = GooglePlacesService()
    private let appleService = ApplePlacesService()

    /// Google is the only source that returns photos, ratings, reviews and hours, so the card
    /// asks it first. Apple is the fallback when there's no API key configured or the lookup
    /// fails — the card then renders name/category/address/phone only, which is genuinely all
    /// MapKit exposes, rather than showing an error over an otherwise usable place.
    /// Shows a place that is already in hand (a result from Add Stop's list) rather than
    /// looking it up again: the lookup is a paid request, and by name alone "bp" can miss.
    func adopt(_ known: DetailedPlace) {
        guard place?.id != known.id else { return }
        reviewsTask?.cancel()
        reviewsTask = nil
        errorMessage = nil
        isLoading = false
        place = known
        // A shelf or along-route result comes off the Pro-tier Nearby Search, which carries no
        // rating, hours, phone or Maps link (the proxy's Pro-tier Nearby mask). Show it at
        // once, then fill those in with the same single Details call a searched card makes.
        guard known.isFromGoogle, known.googleMapsUri == nil else { return }
        detailsTask?.cancel()
        detailsTask = Task { [googleService] in
            guard let full = try? await googleService.details(placeID: known.id),
                  !Task.isCancelled, self.place?.id == full.id else { return }
            self.place = full
        }
    }

    private var detailsTask: Task<Void, Never>?

    func load(for result: SearchResult) async {
        isLoading = true
        errorMessage = nil
        signInForMore = false
        place = nil
        detailsTask?.cancel()
        detailsTask = nil
        reviewsTask?.cancel()
        reviewsTask = nil
        defer { isLoading = false }

        if googleService.isConfigured {
            do {
                place = try await Self.retryingOnce {
                    try await googleService.details(name: result.title, coordinate: result.coordinate)
                }
                return
            } catch {
                signInForMore = GoogleCallGate.signingInWouldLift(.details) || GoogleCallGate.signingInWouldLift(.textSearch)
                Logger.places.error("Google Places details failed, falling back to MapKit: \(String(describing: error), privacy: .public)")
                // Fall through to MapKit rather than leaving the card empty.
            }
        }

        do {
            place = try await appleService.findPlace(name: result.title, coordinate: result.coordinate)
        } catch {
            errorMessage = "Couldn't load place details."
        }
    }

    private var reviewsTask: Task<Void, Never>?

    /// Called when the card is scrolled near the reviews. One request per place, ever: the
    /// merged result goes back into the details cache.
    func loadReviews() {
        guard let place, place.isFromGoogle, place.reviews == nil, reviewsTask == nil else { return }
        reviewsTask = Task { [googleService] in
            if let merged = try? await googleService.reviews(for: place), self.place?.id == merged.id {
                self.place = merged
            }
            reviewsTask = nil
        }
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
            try? await Task.sleep(for: .milliseconds(600))
            return try await work()
        }
    }

    /// Only Google-sourced places carry photos; an Apple-sourced fallback has none, and this
    /// correctly returns nil for them rather than producing a dead URL.
    func photoURL(for photo: DetailedPlace.Photo, maxWidthPx: Int = 800) -> URL? {
        googleService.photoURL(photoName: photo.name, maxWidthPx: maxWidthPx)
    }
}
