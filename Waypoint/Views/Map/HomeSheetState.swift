import SwiftUI

/// Which sheet the bare home screen has up. Not `@State` on `MapScreen`: its whole `body`, the map
/// included, was worked out again each time a sheet opened or closed. Only `HomeSheetPresenter`
/// reads it now.
@MainActor
@Observable
final class HomeSheetState {
    var sheet: MapScreen.HomeSheet?
}

private struct HomeSheetPresenter<SheetContent: View>: ViewModifier {
    @Bindable var state: HomeSheetState
    @ViewBuilder let sheetContent: (MapScreen.HomeSheet) -> SheetContent

    func body(content: Content) -> some View {
        content.sheet(item: $state.sheet) { sheetContent($0) }
    }
}

extension View {
    func homeSheet<SheetContent: View>(_ state: HomeSheetState,
                                       @ViewBuilder content: @escaping (MapScreen.HomeSheet) -> SheetContent) -> some View {
        modifier(HomeSheetPresenter(state: state, sheetContent: content))
    }
}
