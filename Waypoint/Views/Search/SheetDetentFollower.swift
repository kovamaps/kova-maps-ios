import SwiftUI
import UIKit

/// Takes the sheet it sits in to `detent` when SwiftUI doesn't.
///
/// With the card docked beside the map (`presentationPlacement(.leading)`, a phone on its side)
/// iOS 27 reports a pull back through the detent selection, but ignores a selection the app sets
/// itself: a tap on the smallest card changed the selection and the card stayed small (#194).
/// UIKit's own sheet controller does take the change. Where SwiftUI did its part this finds the
/// sheet already there and leaves it alone.
struct SheetDetentFollower: UIViewRepresentable {
    let detent: PresentationDetent
    let animates: Bool

    final class Coordinator {
        var detent: PresentationDetent?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        // Only a new selection counts. An update for any other reason can land while a pull is
        // ending, before its height is reported, and would throw the card back.
        guard context.coordinator.detent != detent else { return }
        let isFirst = context.coordinator.detent == nil
        context.coordinator.detent = detent
        guard !isFirst else { return }
        let coordinator = context.coordinator
        Task { @MainActor [weak view] in
            guard let view, coordinator.detent == detent else { return }
            follow(from: view)
        }
    }

    private func follow(from view: UIView) {
        guard let sheet = Self.sheet(holding: view),
              let target = Self.identifier(for: detent, among: sheet.detents.map { $0.identifier }),
              sheet.selectedDetentIdentifier != target
        else { return }
        if animates {
            sheet.animateChanges { sheet.selectedDetentIdentifier = target }
        } else {
            sheet.selectedDetentIdentifier = target
        }
    }

    private static func sheet(holding view: UIView) -> UISheetPresentationController? {
        var responder: UIResponder? = view
        while let current = responder {
            if let controller = current as? UIViewController { return controller.sheetPresentationController }
            responder = current.next
        }
        return nil
    }

    /// UIKit's name for one of the card's heights. SwiftUI names a custom detent after its type
    /// and a fixed one after its height; a name it no longer uses matches nothing, and the card
    /// is left where it is.
    static func identifier(for detent: PresentationDetent,
                           among identifiers: [UISheetPresentationController.Detent.Identifier])
        -> UISheetPresentationController.Detent.Identifier? {
        let name: String
        switch detent {
        case .large: return identifiers.first { $0 == .large }
        case .directionsRest: name = "\(DirectionsRestDetent.self)"
        case .home: name = "\(HomeDetent.self)"
        case .collapsedBar: name = "\(CollapsedBarDetent.self)"
        case .directionsCollapsed: name = "Height:78.0"
        default: return nil
        }
        return identifiers.first { $0.rawValue.hasSuffix(name) }
    }
}
