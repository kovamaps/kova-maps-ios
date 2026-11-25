import MapKit
import SwiftUI

/// Apple's own place details (photos, ratings, hours, menu, contact) for a resolved
/// `MKMapItem`, embedded in Kova's card. Free with MapKit — no Google call. The map thumbnail
/// is off: the card already sits on Kova's map, and Kova's own Directions/Save row stays above.
struct AppleMapItemDetailView: UIViewControllerRepresentable {
    let mapItem: MKMapItem

    func makeUIViewController(context: Context) -> MKMapItemDetailViewController {
        let controller = MKMapItemDetailViewController(mapItem: mapItem, displaysMap: false)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: MKMapItemDetailViewController, context: Context) {
        if controller.mapItem != mapItem { controller.mapItem = mapItem }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapItemDetailViewControllerDelegate {
        /// Embedded, there's nothing to dismiss; Kova's own close button closes the card.
        func mapItemDetailViewControllerDidFinish(_ detailViewController: MKMapItemDetailViewController) {}
    }
}
