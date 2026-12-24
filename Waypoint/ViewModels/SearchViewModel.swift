import MapKit
import Observation
import SwiftUI

@Observable
@MainActor
final class SearchViewModel {
    var queryText: String = "" {
        didSet {
            completerService.updateQuery(queryText)
            if queryText != oldValue {
                updateOfflinePlaces()
                if queryText.isEmpty { outdateSuggestion() }
            }
            // Typing a search outdates a building's address still on its way: landing, it would
            // open over the search and replace what was typed. (A card's own title, set as it
            // opens, comes after its lookup has finished.)
            if queryText != oldValue, buildingLookup != nil, queryText != selectedResult?.title { cancelBuildingLookup() }
        }
    }

    private(set) var offlinePlaces: [NYCPlace] = []
    @ObservationIgnored private var offlineTask: Task<Void, Never>?

    private func updateOfflinePlaces() {
        offlineTask?.cancel()
        offlinePlaces = []
        let query = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let center = lastRegionCenter
        guard query.count >= 3 else { return }
        if let center, !(40.2...41.2).contains(center.latitude) || !(-74.6 ... -73.3).contains(center.longitude) {
            return
        }
        offlineTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(175))
            guard !Task.isCancelled else { return }
            let matches = await NYCPlaces.shared.search(query, near: center)
            guard !Task.isCancelled else { return }
            self?.offlinePlaces = matches
        }
    }

    private(set) var selectedResult: SearchResult? {
        // Chosen on the phone with the car connected: the car offers the trip there too.
        didSet {
            // Any selection or dismiss outdates a building's address still being looked up.
            cancelBuildingLookup()
            suggestionToken += 1
            if selectedResult != nil { selections += 1 }
            if let selectedResult, !selectedResult.isParkedCar {
                carHandoff.post(name: selectedResult.title, coordinate: selectedResult.coordinate)
            }
        }
    }

    /// Finds a tapped building's address (`selectBuilding(at:)`).
    var buildingGeocoder: any BuildingGeocoder = AppleBuildingGeocoder()
    /// Bumped by every newer selection, dismiss or map teardown, so an address that lands after
    /// one is dropped instead of opening a card over it.
    private var buildingToken = 0
    /// The same for a suggestion being resolved (`select(_:)`): on a slow network the first pick
    /// came back after the second, or after search had been closed, and opened over it.
    private var suggestionToken = 0
    /// Back in the field for another search (or it was cleared): a suggestion still being looked
    /// up no longer opens over it. Not on any change of the text: picking one ends the typing,
    /// which can still correct a word or add a spoken one.
    func outdateSuggestion() { suggestionToken += 1 }
    /// Something newer was asked for (by Siri, or a route began): no pick still being looked up
    /// opens over it.
    func dropPendingPicks() {
        outdateSuggestion()
        cancelBuildingLookup()
    }
    /// Things picked by hand that `selectedResult` doesn't show, or not until a lookup answers (a
    /// suggestion, a building, a category, a guide), counted as they are picked: something slower asked for before, like Siri's, mustn't land over one.
    private(set) var picks = 0
    /// Places opened so far. One opened and closed again leaves `selectedResult` as it was and,
    /// picked straight from a list, isn't in `picks`; it was still a choice (`MapScreen.IntentContext`).
    private(set) var selections = 0
    /// A choice made on the map itself (a directory place, another stop of the guide).
    func pickedOnMap() {
        dropPendingPicks()
        picks += 1
    }
    /// Lookups begun, so only the latest one's end turns the spinner off.
    private var suggestionLookups = 0
    /// Resolves a suggestion to its place. Swapped in tests.
    var resolveSuggestion: @MainActor (MKLocalSearchCompletion) async throws -> MKMapItem? = {
        try await MKLocalSearch(request: MKLocalSearch.Request(completion: $0)).start().mapItems.first
    }
    private(set) var isSearching = false
    private(set) var errorMessage: String?
    
    /// Tracks where the search was initiated so we can show "Search Here" when user pans away.
    var lastSearchCenter: CLLocationCoordinate2D?
    var showSearchHereButton = false
    /// The guide currently laid out on the map, and which of its stops is in focus.
    var activeGuide: ActiveGuide?
    var guideFocusID: String? {
        didSet { if guideFocusID != nil, guideFocusID != oldValue { pickedOnMap() } }
    }

    /// Apple's completer hands back the same place more than once for a landmark (the building,
    /// its business listing, its observation deck), so the list showed "Empire State Building"
    /// three times. One row per title and address.
    var suggestions: [MKLocalSearchCompletion] {
        var seen = Set<String>()
        return completerService.suggestions.filter { seen.insert($0.title + "|" + $0.subtitle).inserted }
    }

    let recentsStore = RecentSearchesStore()
    let favoritesStore = FavoritesStore()
    let speechService = SpeechRecognitionService()
    let nearbyService = NearbyPlacesService()
    let discover = DiscoverViewModel()
    let guides = GuidesViewModel()
    let cityGuides = CityGuidesViewModel()
    let syncCoordinator: SyncCoordinator
    private let carHandoff: CarHandoff

    private let completerService = SearchCompleterService()
    private(set) var lastRegionCenter: CLLocationCoordinate2D?
    private var regionUpdateTask: Task<Void, Never>?

    // MARK: Category browse

    /// Which category pill is showing results, if any. Tapping "Restaurants" in Apple Maps
    /// *browses* a category — it runs a real nearby search and lists what's around you. Ours
    /// used to just type the word into the search field, which handed it to the autocomplete
    /// completer instead, so you got literal name matches ("Restaurant Depot", a "Restaurants
    /// Zone" in Israel) with the keyboard still up rather than the restaurants near you.
    private(set) var activeCategory: String?
    /// SF Symbol for the map pins of the active category — a fork on a gas station would be
    /// worse than no icon.
    private(set) var categorySymbol = "mappin"
    /// Kept so "Search Here" can rerun the same category at the new map centre. The title alone
    /// isn't enough to search with — the Google place types are what the request actually needs.
    private var activeCategoryTypes: [String] = []
    private(set) var categoryResults: [DetailedPlace] = [] {
        didSet { categoryPins = categoryResults.compactMap { CategoryPin(place: $0) } }
    }
    /// The same hits, each paired with the `MKMapItem` its marker is selected by.
    ///
    /// Derived here rather than inside the map's content closure, because that closure re-runs
    /// on every location fix — a fix a second, minting twenty fresh `MKMapItem`s to draw twenty
    /// pins that haven't moved. Selection also compares map items, and a rebuilt item is a
    /// different object every time, so the map would have dropped the selection on the next fix.
    private(set) var categoryPins: [CategoryPin] = []
    private(set) var isLoadingCategory = false
    private(set) var categoryErrorMessage: String?

    private let placesService = GooglePlacesService()
    private var categoryTask: Task<Void, Never>?
    private let categorySearch: @MainActor ([String], CLLocationCoordinate2D) async throws -> [DetailedPlace]

    func photoURL(forCategoryResult place: DetailedPlace, maxWidthPx: Int = 200) -> URL? {
        // Category results mostly come from Apple, with no Google photo: `PlacePhoto` matches
        // them to their Google place, so the row shows its photo without being tapped.
        PlacePhoto.url(for: place, maxWidthPx: maxWidthPx)
    }

    /// Tapping the open category again closes it, matching how the rest of the card's toggles
    /// behave rather than stacking state.
    func browseCategory(
        title: String,
        symbol: String,
        includedTypes: [String],
        near coordinate: CLLocationCoordinate2D?
    ) {
        guard activeCategory != title else {
            clearCategory()
            return
        }
        guard let coordinate = coordinate ?? lastRegionCenter else {
            categoryErrorMessage = "Waiting for your location."
            return
        }
        categoryTask?.cancel()
        // A building's address still on its way would replace this search when it lands.
        dropPendingPicks()
        picks += 1
        activeCategory = title
        activeCategoryTypes = includedTypes
        categorySymbol = symbol
        categoryResults = []
        categoryErrorMessage = nil
        lastSearchCenter = coordinate
        showSearchHereButton = false
        // Apple puts the category name in the field while browsing. Setting it here also feeds
        // the completer, but the category results take precedence over suggestions in the list,
        // and typing anything else drops the category (see SearchSheet's queryText onChange).
        queryText = title
        runCategorySearch(title: title, includedTypes: includedTypes, coordinate: coordinate)
    }

    /// "Search Here" for a category: the same query, re-centred, without the toggle-off behaviour
    /// `browseCategory` has when you tap an already-active pill.
    private func refreshActiveCategory(at coordinate: CLLocationCoordinate2D) {
        guard let title = activeCategory else { return }
        categoryTask?.cancel()
        lastSearchCenter = coordinate
        runCategorySearch(title: title, includedTypes: activeCategoryTypes, coordinate: coordinate)
    }

    private func runCategorySearch(title: String, includedTypes: [String], coordinate: CLLocationCoordinate2D) {
        isLoadingCategory = true
        categoryErrorMessage = nil
        categoryTask = Task {
            // A cancelled task may not have started yet, or may finish after its replacement.
            guard !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { isLoadingCategory = false }
            }
            do {
                let places = try await categorySearch(includedTypes, coordinate)
                if Task.isCancelled { return }
                categoryResults = places.filtered(primarilyOf: includedTypes)
                if places.isEmpty {
                    categoryErrorMessage = "No \(title.lowercased()) found within 30 miles."
                }
            } catch {
                if Task.isCancelled { return }
                categoryErrorMessage = "Couldn't load nearby \(title.lowercased())."
            }
        }
    }

    func clearCategory(clearingQuery: Bool = false) {
        categoryTask?.cancel()
        suggestionToken += 1
        if clearingQuery, queryText == activeCategory {
            queryText = ""
        }
        activeCategory = nil
        activeCategoryTypes = []
        categoryResults = []
        categoryErrorMessage = nil
        isLoadingCategory = false
    }

    // Explicit so `syncCoordinator` can wire itself into `favoritesStore`/`recentsStore` after
    // their own (default-valued) initializers have already run.
    init(carHandoff: CarHandoff = .shared,
         categorySearch: (@MainActor ([String], CLLocationCoordinate2D) async throws -> [DetailedPlace])? = nil) {
        self.carHandoff = carHandoff
        self.categorySearch = categorySearch ?? { types, coordinate in
            // Category chips are a list of names and pins, so Apple answers them for free.
            // Opening one still builds the full Google card (photos, rating, reviews, hours)
            // through `PlaceDetailViewModel.load`. Google's Pro Nearby Search only steps in
            // when Apple finds nothing — rural areas, odd categories.
            let apple = (try? await ApplePlacesService().searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 5000, maxResults: 20
            )) ?? []
            if !apple.isEmpty || Task.isCancelled { return apple }
            let service = GooglePlacesService()
            let places = try await service.searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 5000, maxResults: 20
            )
            // Outside a city 5 km can be empty fields. Widen once, to Google's 50 km maximum,
            // so a rural search still finds the nearest town instead of a dead end.
            guard places.isEmpty, !Task.isCancelled else { return places }
            return try await service.searchNearby(
                includedTypes: types, coordinate: coordinate, radius: 50_000, maxResults: 20
            )
        }
        syncCoordinator = SyncCoordinator(favoritesStore: favoritesStore, recentsStore: recentsStore)
    }

    /// `movedByHand` is false while the app itself is moving the map (flying to a place,
    /// following a drive); only a person dragging the map away earns a "Search Here".
    func updateSearchRegion(_ region: MKCoordinateRegion, movedByHand: Bool = true) {
        // While searching near you, the map's region is kept for the switch back rather than
        // pulling the search away from you.
        if searchesNearMe {
            mapRegionBeforeNearMe = region
            return
        }
        lastRegion = region
        completerService.updateRegion(region)
        let newCenter = region.center
        if let last = lastSearchCenter {
            let distance = CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: newCenter.latitude, longitude: newCenter.longitude))
            // Only once there's an actual place-anchored search on screen — a selected result
            // or a browsed category — not just because there's leftover text in the search
            // field. That text sat in the field for browsing too (`queryText = title` above),
            // so this used to pop up on any 400m pan whether or not you'd actually searched
            // anything, which is not what Apple's own "Search Here" does.
            if movedByHand, distance > 400 && (selectedResult != nil || activeCategory != nil) {
                showSearchHereButton = true
            }
        }
        lastRegionCenter = newCenter

        // Settle for a beat before asking for nearby points of interest. A pan fires this
        // continuously, and every intermediate region was starting its own `MKLocalSearch` only to
        // be thrown away by the next one. Nothing billed is saved here — that lookup is Apple's,
        // not Google's — but it stops a drag across the city from queueing dozens of searches.
        regionUpdateTask?.cancel()
        regionUpdateTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            if !queryText.isEmpty, selectedResult == nil { updateOfflinePlaces() }
            await nearbyService.refresh(around: region)
        }
    }
    
    /// Where search looks: around the map (the default) or around you, picked from the search
    /// page's area button. Useful once the map has been panned somewhere else.
    private(set) var searchesNearMe = false
    private var lastRegion: MKCoordinateRegion?
    private var mapRegionBeforeNearMe: MKCoordinateRegion?

    func setSearchesNearMe(_ nearMe: Bool, location: CLLocationCoordinate2D?) {
        guard nearMe != searchesNearMe else { return }
        if nearMe {
            guard let location else { return }
            mapRegionBeforeNearMe = lastRegion
            let region = MKCoordinateRegion(center: location, latitudinalMeters: 5000, longitudinalMeters: 5000)
            updateSearchRegion(region, movedByHand: false)
            searchesNearMe = true
        } else {
            searchesNearMe = false
            if let region = mapRegionBeforeNearMe { updateSearchRegion(region, movedByHand: false) }
            mapRegionBeforeNearMe = nil
        }
        if activeCategory != nil, let center = lastRegionCenter { refreshActiveCategory(at: center) }
        Task { [weak self] in
            guard let self, let center = self.lastRegionCenter else { return }
            await self.discover.loadIfNeeded(around: center)
        }
    }

    func searchInCurrentRegion(center: CLLocationCoordinate2D) {
        showSearchHereButton = false
        cancelBuildingLookup()
        if activeCategory != nil {
            // The one case with an actual query to rerun: browsing a category, re-centred.
            // A single selected place has nothing to search again — it's already the one result.
            refreshActiveCategory(at: center)
        } else {
            lastSearchCenter = center
        }
        if let region = lastRegionCenter {
            let mkRegion = MKCoordinateRegion(center: region, latitudinalMeters: 5000, longitudinalMeters: 5000)
            updateSearchRegion(mkRegion)
        }
    }

    /// `fallback` is for callers with no map behind them (the Discover tab): the map's own centre
    /// wins when there is one, so the shelves match what Explore is showing.
    func loadDiscover(fallback: CLLocationCoordinate2D? = nil) {
        // A unit-test run hosts the whole app: its map's first settle mustn't search for shelves.
        guard ClientCheckIn.channel != "test" else { return }
        guard let center = lastRegionCenter ?? fallback else { return }
        Task { await discover.loadIfNeeded(around: center) }
        Task { await guides.loadIfNeeded(around: center) }
        Task { await cityGuides.loadIfNeeded(around: center) }
    }

    func toggleVoiceSearch() {
        if speechService.isSessionActive {
            speechService.stop()
        } else {
            queryText = ""
            speechService.start()
        }
    }

    /// The place it opened, or nil: not found, or outdated by a newer pick or a dismiss while it
    /// was being looked up. Callers go on with what is returned, never with `selectedResult`,
    /// which after a failure is still the place chosen before.
    @discardableResult
    func select(_ completion: MKLocalSearchCompletion) async -> SearchResult? {
        cancelBuildingLookup()
        suggestionToken += 1
        let token = suggestionToken
        suggestionLookups += 1
        picks += 1
        let lookup = suggestionLookups
        isSearching = true
        errorMessage = nil
        defer { if lookup == suggestionLookups { isSearching = false } }

        do {
            let item = try await resolveSuggestion(completion)
            guard token == suggestionToken else { return nil }
            guard let item else {
                errorMessage = "No results found."
                return nil
            }
            let result = SearchResult(mapItem: item)
            selectResult(result)
            return result
        } catch {
            if token == suggestionToken { errorMessage = "Couldn't find that place. Try again." }
            return nil
        }
    }

    func selectResult(_ result: SearchResult) {
        selectedResult = result
        lastSearchCenter = result.coordinate
        showSearchHereButton = false
        recentsStore.add(result)
        queryText = result.title
    }

    func selectRecent(_ recent: RecentSearch) {
        selectedResult = Self.reopened(recent)
        queryText = recent.title
    }

    func selectFavorite(_ favorite: FavoritePlace) {
        selectedResult = Self.reopened(favorite)
        queryText = favorite.title
    }

    /// A recent as a result again, under the subtitle it was saved with, so a saved place
    /// reopened from Recents shows its star lit (`SearchResult.savedSubtitle`).
    nonisolated static func reopened(_ recent: RecentSearch) -> SearchResult {
        var result = syntheticResult(title: recent.title, coordinate: recent.coordinate)
        result.savedSubtitle = recent.subtitle
        return result
    }

    /// A favorite as a result again: the subtitle and full address it was saved with, so its star
    /// shows lit and unsaves it rather than saving a second copy.
    ///
    /// Deliberately by `favorite.title` (the real place name), not `displayTitle`: a custom
    /// nickname like "Mom's House" would go straight into Google's text search and fail to
    /// resolve. The nickname is a label for browsing the Favorites list, not a query.
    nonisolated static func reopened(_ favorite: FavoritePlace) -> SearchResult {
        if favorite.isAddress == true {
            // A saved building address opens as one again, street line and all: Apple's answer,
            // no Google lookup.
            return SearchResult(mapItem: addressItem(title: favorite.title, address: favorite.address,
                                                     coordinate: favorite.coordinate),
                                isAddress: true)
        }
        var result = favorite.address == nil
            ? syntheticResult(title: favorite.title, coordinate: favorite.coordinate)
            : SearchResult(mapItem: addressItem(title: favorite.title, address: favorite.address,
                                                coordinate: favorite.coordinate))
        result.savedSubtitle = favorite.subtitle
        result.isBikeStation = favorite.isBikeStation == true
        result.isFacility = favorite.isFacility == true
        return result
    }

    /// A saved address's map item: its short address as the name, its full address under it.
    nonisolated static func addressItem(title: String, address: String?, coordinate: CLLocationCoordinate2D) -> MKMapItem {
        let full = address?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mkAddress = full.flatMap { $0.isEmpty ? nil : MKAddress(fullAddress: $0, shortAddress: title) }
        let item = MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude),
                             address: mkAddress)
        item.name = title
        return item
    }

    /// The parked-car pin is a place like any other once selected: a card, directions, walking.
    func selectParkedCar(_ car: ParkedCar) {
        var result = Self.syntheticResult(title: "Parked Car", coordinate: car.coordinate)
        result.isParkedCar = true
        selectedResult = result
        queryText = "Parked Car"
    }

    /// Lays a guide out on the map; `place` is the stop to start on (the first by default).
    func showGuide(_ guide: ActiveGuide, focusing place: DetailedPlace? = nil) {
        dropPendingPicks()
        picks += 1
        activeGuide = guide
        guideFocusID = (place ?? guide.stops.first?.place)?.id
    }

    func closeGuide() {
        activeGuide = nil
        guideFocusID = nil
    }

    func selectBikeStation(_ item: MKMapItem) {
        show(SearchResult(mapItem: item, isBikeStation: true))
    }

    func selectDiscover(_ place: DetailedPlace) {
        guard let coordinate = place.coordinate, let name = place.displayName?.text else { return }
        let result = Self.syntheticResult(title: name, coordinate: coordinate)
        selectedResult = result
        recentsStore.add(result)
        queryText = name
    }

    /// Opens the place card for one of *our* markers — the search-result pin, or a pin from a
    /// category browse.
    ///
    /// The map hands back the `MKMapItem` the marker was built from, which already carries the
    /// name and coordinate the Google details lookup keys off, so this costs nothing extra.
    func selectMapItem(_ item: MKMapItem, keepsCamera: Bool = false, isIndoors: Bool = false, isFacility: Bool = false,
                       airportSpot: AirportSpot? = nil) {
        guard !justClosedACard else { return }
        // The pin of the card already up: selected again as what it is (raising a minimised
        // card), so a building's address card doesn't turn into a billed Google lookup.
        if let current = selectedResult, current.mapItem === item {
            show(SearchResult(mapItem: item, isAddress: current.isAddress, keepsCamera: true, isFacility: current.isFacility,
                              airportSpot: current.airportSpot,
                              isBikeStation: current.isBikeStation))
            return
        }
        show(SearchResult(mapItem: item, keepsCamera: keepsCamera, isIndoors: isIndoors, isFacility: isFacility, airportSpot: airportSpot))
    }

    /// Nothing to call it: no card, rather than "Unknown Place" in the card, Recents and the
    /// search field. (MapKit calls an item it has no name for "Unknown Location".)
    nonisolated static func isNameless(_ item: MKMapItem) -> Bool {
        guard let name = item.name?.trimmingCharacters(in: .whitespacesAndNewlines) else { return true }
        return name.isEmpty || isPlaceholderName(name)
    }

    /// What MapKit (and this app) call something with no name.
    nonisolated static func isPlaceholderName(_ name: String) -> Bool {
        name == "Unknown Location" || name == "Unknown Place"
    }

    /// Every map tap's card goes through here, a building's address included.
    private func show(_ result: SearchResult) {
        guard !Self.isNameless(result.mapItem) else { return }
        selectedResult = result
        lastSearchCenter = result.coordinate
        showSearchHereButton = false
        // Recents cannot preserve the local-only card type for addresses, bike stations or facilities.
        if !result.isAddress && !result.isBikeStation && !result.isFacility { recentsStore.add(result) }
        queryText = result.title
    }

    /// A building on the map was tapped: its card is its address, once the address is found.
    /// Nothing opens when none is (a warning haptic says the tap was heard but found nothing):
    /// a nameless card would
    /// be "Unknown Place", and its Google lookup a billed request for nothing.
    func selectBuilding(at coordinate: CLLocationCoordinate2D) {
        // At tap time: the touch that closed a card can land on the building under its X.
        guard !justClosedACard, allowsBuildingSelection() else { return }
        dropPendingPicks()
        picks += 1
        let token = buildingToken
        let geocoder = buildingGeocoder
        let deadline = buildingLookupDeadline
        buildingLookup = Task { [weak self] in
            let found = await Self.lookUp(coordinate, with: geocoder, deadline: deadline)
            // Still this tap's to answer: no newer selection, dismiss or gesture, no card just
            // closed, and not since a route preview or a trip began.
            guard let self, !Task.isCancelled, self.buildingToken == token,
                  !self.justClosedACard, self.allowsBuildingSelection() else { return }
            guard let item = MapboxTapSelection.buildingItem(at: coordinate, found: found),
                  !Self.isNameless(item) else {
                Haptics.warning()
                return
            }
            self.show(SearchResult(mapItem: item, isAddress: true, keepsCamera: true))
        }
    }

    /// Whether a building's card may open now: not on a route preview or a trip. Set by the map.
    var allowsBuildingSelection: @MainActor () -> Bool = { true }

    /// The building lookup on its way, if any (tests wait on it).
    private(set) var buildingLookup: Task<Void, Never>?

    /// How long a building's address may take before the tap is given up on.
    nonisolated static let buildingLookupTimeout: Duration = .seconds(3)
    /// Returns when the lookup's time is up (tests end it when they say, not on a clock).
    /// Cancelled once the lookup is answered.
    var buildingLookupDeadline: @Sendable () async -> Void = { try? await Task.sleep(for: SearchViewModel.buildingLookupTimeout) }

    /// The geocoder's answer, or nil at the deadline. The answer comes at the deadline itself, not
    /// once the lookup has wound down: the lookup is cancelled, and whatever it says later is
    /// dropped. Cancelling the caller ends it the same way.
    nonisolated static func lookUp(_ coordinate: CLLocationCoordinate2D, with geocoder: any BuildingGeocoder,
                                   deadline: @escaping @Sendable () async -> Void) async -> BuildingAddress? {
        let race = FirstAnswer<BuildingAddress?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.install(continuation)
                let work = Task {
                    let found = await geocoder.address(at: coordinate)
                    race.answer(found)
                }
                let timer = Task {
                    await deadline()
                    // Cancelled: answered already, or the caller gave up (also answered).
                    guard !Task.isCancelled else { return }
                    work.cancel()
                    race.answer(nil)
                }
                race.onAnswer { work.cancel(); timer.cancel() }
            }
        } onCancel: {
            race.answer(nil)
        }
    }

    /// Drops a building lookup on its way: a newer selection, a dismiss, the map going away.
    func cancelBuildingLookup() {
        buildingToken += 1
        buildingLookup?.cancel()
        buildingLookup = nil
    }

    /// A route preview or a trip began: a building's card shouldn't open over it.
    func routeDidStart() {
        dropPendingPicks()
    }

    /// When the last card was closed. The same touch that closes a card can also land on a
    /// pin or a store name lying under the card's X (after Directions the place's own pin
    /// often sits right there), and the map would open that place again in the same instant:
    /// the X lit up and the card stayed. A map tap this soon after a close is that touch.
    private var selectionClearedAt = Date.distantPast
    nonisolated static let reselectGuardSeconds: TimeInterval = 0.4
    private var justClosedACard: Bool {
        Self.isWithinReselectGuard(clearedAt: selectionClearedAt, now: Date())
    }
    nonisolated static func isWithinReselectGuard(clearedAt: Date, now: Date) -> Bool {
        let elapsed = now.timeIntervalSince(clearedAt)
        return elapsed >= 0 && elapsed < reselectGuardSeconds
    }

    func clearSelection() {
        selectionClearedAt = Date()
        // Panning away sets this; without clearing it here the pill stayed on screen forever
        // once you dismissed the search that raised it.
        showSearchHereButton = false
        selectedResult = nil
        clearCategory()
    }

    nonisolated private static func syntheticResult(title: String, coordinate: CLLocationCoordinate2D) -> SearchResult {
        let placemark = MKPlacemark(coordinate: coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = title
        return SearchResult(mapItem: mapItem)
    }
}

/// A category-browse hit paired with the map item its pin is selected by.
///
/// `DetailedPlace` is Google's record and has no `MKMapItem` in it; the map needs one, because
/// selection on a MapKit map is by map item and that's what makes our own pins tappable at all.
/// The two are kept together so the tap can go straight back to the Google place it came from.
struct CategoryPin: Identifiable {
    let place: DetailedPlace
    let mapItem: MKMapItem

    var id: String { place.id }
    var coordinate: CLLocationCoordinate2D { mapItem.placemark.coordinate }

    /// Nil for a hit Google returned without coordinates — there's nowhere to put the pin.
    init?(place: DetailedPlace) {
        guard let coordinate = place.coordinate else { return nil }
        self.place = place
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = place.displayName?.text ?? "Place"
        self.mapItem = item
    }
}

/// The first of several answers, delivered once; later ones are dropped.
final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value??
    private var done = false
    private var cleanup: (@Sendable () -> Void)?

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        let pending: Value?? = lock.withLock {
            if let early { done = true; return early }
            self.continuation = continuation
            return nil
        }
        if let pending { continuation.resume(returning: pending!) }
    }

    func onAnswer(_ cleanup: @escaping @Sendable () -> Void) {
        let run = lock.withLock { () -> Bool in
            if done { return true }
            self.cleanup = cleanup
            return false
        }
        if run { cleanup() }
    }

    func answer(_ value: Value) {
        let (waiting, cleanup) = lock.withLock { () -> (CheckedContinuation<Value, Never>?, (@Sendable () -> Void)?) in
            guard !done, early == nil else { return (nil, nil) }
            guard let continuation else { early = .some(value); return (nil, nil) }
            done = true
            self.continuation = nil
            defer { self.cleanup = nil }
            return (continuation, self.cleanup)
        }
        waiting?.resume(returning: value)
        cleanup?()
    }
}
