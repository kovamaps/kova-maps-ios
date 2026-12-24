import MapKit
import Observation

@Observable
final class SearchCompleterService: NSObject, MKLocalSearchCompleterDelegate {
    private(set) var suggestions: [MKLocalSearchCompletion] = []

    /// Made for the first thing typed: it is slow to set up, and every launch was waiting for it.
    @ObservationIgnored private var completer: MKLocalSearchCompleter?
    @ObservationIgnored private var region: MKCoordinateRegion?
    var hasCompleter: Bool { completer != nil }

    func updateQuery(_ fragment: String) {
        // Nothing typed yet, so nothing to clear.
        if completer == nil, fragment.isEmpty { return }
        ready().queryFragment = fragment
    }

    /// Where to look, kept for when there is something to look for.
    func updateRegion(_ region: MKCoordinateRegion) {
        self.region = region
        completer?.region = region
    }

    private func ready() -> MKLocalSearchCompleter {
        if let completer { return completer }
        let made = MKLocalSearchCompleter()
        made.delegate = self
        made.resultTypes = [.address, .pointOfInterest]
        if let region { made.region = region }
        completer = made
        return made
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        suggestions = completer.results
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        suggestions = []
    }
}
