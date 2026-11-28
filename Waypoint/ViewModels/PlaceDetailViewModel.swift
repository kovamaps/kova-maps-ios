import Foundation
import OSLog
import Observation

@Observable
@MainActor
final class PlaceDetailViewModel {
    private(set) var place: DetailedPlace?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// Photo name → tab, filled in a moment after the card appears. Photos Vision couldn't place
    /// are simply absent and only show under All.
    private(set) var photoCategories: [String: PhotoCategory] = [:]

    /// The load whose results the card shows; older ones finish silently.
    private var currentLoad: UUID?

    private let googleService = GooglePlacesService()
    private let appleService = ApplePlacesService()

    /// Google is the only source that returns photos, ratings, reviews and hours, so the card
    /// asks it first. Apple is the fallback when there's no API key configured or the lookup
    /// fails — the card then renders name/category/address/phone only, which is genuinely all
    /// MapKit exposes, rather than showing an error over an otherwise usable place.
    func load(for result: SearchResult) async {
        // The card's task is cancelled when another place opens, but a superseded load could
        // still finish afterwards: it must not clear the next place's spinner or write its photos.
        // A task already cancelled (its place was left while Look Around loaded) must not take
        // over: it would replace the newer place's load and then discard both answers.
        guard !Task.isCancelled else { return }
        let generation = UUID()
        currentLoad = generation
        isLoading = true
        errorMessage = nil
        place = nil
        photoCategories = [:]
        defer { if currentLoad == generation { isLoading = false } }

        if googleService.isConfigured {
            do {
                let details = try await googleService.details(name: result.title, coordinate: result.coordinate)
                guard currentLoad == generation, !Task.isCancelled else { return }
                place = details
                await categorizePhotos(generation)
                return
            } catch {
                // Leaving the place cancels the lookup: that isn't a Google failure, and there's
                // no card left to fill from MapKit.
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
                Logger.places.error("Google Places details failed, falling back to MapKit: \(error.localizedDescription)")
                // Fall through to MapKit rather than leaving the card empty.
            }
        }

        do {
            let found = try await appleService.findPlace(name: result.title, coordinate: result.coordinate)
            guard currentLoad == generation, !Task.isCancelled else { return }
            place = found
        } catch {
            guard currentLoad == generation, !Task.isCancelled else { return }
            errorMessage = "Couldn't load place details."
        }
    }

    /// Only Google-sourced places carry photos; an Apple-sourced fallback has none, and this
    /// correctly returns nil for them rather than producing a dead URL.
    func photoURL(for photo: DetailedPlace.Photo, maxWidthPx: Int = 800) -> URL? {
        googleService.photoURL(photoName: photo.name, maxWidthPx: maxWidthPx)
    }

    /// Looks at each photo at the same size the shelf shows, so it comes from the cache the
    /// thumbnails fill rather than costing a second request.
    private func categorizePhotos(_ generation: UUID) async {
        guard let photos = place?.photos else { return }
        let urls = photos.prefix(10).compactMap { photo in photoURL(for: photo).map { (photo.name, $0) } }
        // Two photos at a time: when the place is left, the ones not yet started never are.
        await withTaskGroup(of: (String, PhotoCategory?).self) { group in
            var pending = urls[...]
            func startNext() {
                guard let (name, url) = pending.popFirst() else { return }
                group.addTask {
                    guard !Task.isCancelled, let image = await PhotoCache.shared.load(url), !Task.isCancelled else { return (name, nil) }
                    return (name, await PhotoCategorizer.category(of: image))
                }
            }
            startNext(); startNext()
            for await (name, category) in group {
                guard currentLoad == generation, !Task.isCancelled else { group.cancelAll(); return }
                if let category { photoCategories[name] = category }
                startNext()
            }
        }
    }
}
