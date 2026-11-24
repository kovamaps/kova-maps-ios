import CoreLocation
import MapboxMaps
import SwiftUI
import Testing
@testable import Waypoint

struct StreetPlaceStyleTests {
    private static let corner = CLLocationCoordinate2D(latitude: 40.6782, longitude: -73.9442)

    /// `metres` north of the corner (one degree of latitude is about 111 km).
    private static func north(_ metres: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: corner.latitude + metres / 111_000, longitude: corner.longitude)
    }

    private static func poi(_ name: String, _ hint: String?, at coordinate: CLLocationCoordinate2D = corner,
                            id: String? = nil) -> IndoorPOI {
        IndoorPOI(id: id ?? name, name: name, category: .shop, level: nil, coordinate: coordinate, hint: hint)
    }

    // MARK: Categories

    @Test func servicesGetTheirOwnGlyphsNotAGreyDot() {
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryBank", name: "Chase")?.family == .money)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryGasStation", name: "Shell")?.symbol == "fuelpump.fill")
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryFitnessCenter", name: "Blink")?.family == .fitness)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryPharmacy", name: "CVS")?.family == .health)
    }

    @Test func anchorsArePlacedBeforeSmallShops() throws {
        let supermarket = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryFoodMarket", name: "Key Food"))
        let hotel = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryHotel", name: "Hilton"))
        let cinema = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryMovieTheater", name: "AMC"))
        let salon = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryBeauty", name: "Nail Spa"))
        let laundry = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryLaundry", name: "Wash"))
        for anchor in [supermarket, hotel, cinema] {
            #expect(anchor.rank < salon.rank)
            #expect(anchor.rank < laundry.rank)
        }
    }

    @Test func whatIsNotAStorefrontIsDropped() {
        for hint in ["PublicTransport", "Park", "ATM", "Parking", "Restroom", "Mailbox", "Beach", "Airport"] {
            #expect(StreetPlaceStyle.look(forHint: "MKPOICategory\(hint)", name: "Somewhere") == nil, "\(hint)")
        }
    }

    @Test func storesTakeTheirGlyphFromTheName() {
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Trader Joe's")?.symbol == "cart.fill")
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Brooklyn Wine Exchange")?.symbol == "wineglass.fill")
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Greenlight Bookstore")?.symbol == "book.fill")
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Something Else")?.symbol == "bag.fill")
    }

    @Test func storeGlyphsMatchWholeWordsNotFragments() {
        #expect(StreetPlaceStyle.storeSymbol("Petite Boutique") == "tshirt.fill")
        #expect(StreetPlaceStyle.storeSymbol("Carpet World") == "bag.fill")
        #expect(StreetPlaceStyle.storeSymbol("Singapore Gifts") == "bag.fill")
        #expect(StreetPlaceStyle.storeSymbol("Brooklyn Pet Supply") == "pawprint.fill")
        #expect(StreetPlaceStyle.storeSymbol("Books Are Magic") == "book.fill")
        #expect(StreetPlaceStyle.storeSymbol("Lowe's Home Improvement") == "hammer.fill")
        #expect(StreetPlaceStyle.storeSymbol("T-Mobile") == "iphone")
        #expect(StreetPlaceStyle.storeSymbol("H&M") == "tshirt.fill")
        #expect(StreetPlaceStyle.storeSymbol("Booking Office") == "bag.fill")
        #expect(StreetPlaceStyle.storeSymbol("Garden of Eden") == "bag.fill")
    }

    @Test func aClearCueBeatsAHintAndTwoCuesGiveThePlainBag() {
        #expect(StreetPlaceStyle.storeSymbol("Market Street Books") == "book.fill")
        #expect(StreetPlaceStyle.storeSymbol("Corner Deli") == "cart.fill")
        #expect(StreetPlaceStyle.storeSymbol("Market Street Gifts") == "bag.fill")
        #expect(StreetPlaceStyle.storeSymbol("The Gap Gift Shop") == "bag.fill")
        #expect(StreetPlaceStyle.storeSymbol("Diamond Deli") == "cart.fill")        // a deli, not a jeweller
        #expect(StreetPlaceStyle.storeSymbol("Flower Deli") == "cart.fill")         // nor a florist
        #expect(StreetPlaceStyle.storeSymbol("Whole Foods Market") == "cart.fill")
        #expect(StreetPlaceStyle.storeSymbol("Key Food") == "cart.fill")
        #expect(StreetPlaceStyle.storeSymbol("Fresh Foods Pharmacy") == "cross.case.fill")
        #expect(StreetPlaceStyle.storeSymbol("Natural Foods Pet Supply") == "pawprint.fill")
        #expect(StreetPlaceStyle.storeSymbol("Wine & Books") == "bag.fill")
        // Apple's own category comes before any word in the name.
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryBakery", name: "Petite Books Bakery")?.symbol == "birthday.cake.fill")
    }

    @Test func namesTakeTheirFamilysColourReadableOnEitherMap() {
        for family in StreetPlaceStyle.Family.allCases {
            let base = family.rgb, dark = family.textRGB(dark: true), light = family.textRGB(dark: false)
            // Lighter than the disc on a dark map, darker on a light one.
            #expect(dark.red + dark.green + dark.blue > base.red + base.green + base.blue)
            #expect(light.red + light.green + light.blue < base.red + base.green + base.blue)
            #expect(family.textHex(dark: true).count == 7 && family.textHex(dark: true).hasPrefix("#"))
        }
        #expect(StreetPlaceStyle.Family.food.textHex(dark: false) == "#a65a1f")
    }

    @Test func uncategorisedAndUnknownPlacesStillGetAPlainPinDrawnLast() throws {
        let none = try #require(StreetPlaceStyle.look(forHint: nil, name: "Corner Shop"))
        let unknown = try #require(StreetPlaceStyle.look(forHint: "MKPOICategoryNewThing", name: "Thing"))
        #expect(none.symbol == "mappin")
        #expect(unknown.symbol == "mappin")
        #expect(none.rank == 3)
    }

    @Test func everyFamilyHasAValidColour() {
        for family in StreetPlaceStyle.Family.allCases {
            let rgb = family.rgb
            #expect((0...1).contains(rgb.red) && (0...1).contains(rgb.green) && (0...1).contains(rgb.blue))
        }
    }

    // MARK: Duplicates

    @Test func dottedInitialsRunTogether() {
        #expect(StreetPlaceStyle.normalized("T.J. Maxx") == "tj maxx")
        #expect(StreetPlaceStyle.normalized("TJ Maxx") == "tj maxx")
        #expect(StreetPlaceStyle.normalized("A.P.C.") == "apc")
        #expect(StreetPlaceStyle.normalized("H&M") == "h and m")
        #expect(StreetPlaceStyle.normalized("C-Town") == "c town")
    }

    @Test func aPlacesLookIsWorkedOutOnce() {
        let name = "Lookup Test \(UUID().uuidString)"
        #expect(!StreetPlaceStyle.isLookCached(forHint: "MKPOICategoryStore", name: name))
        let first = StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: name)
        #expect(StreetPlaceStyle.isLookCached(forHint: "MKPOICategoryStore", name: name))
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: name) == first)
    }

    @Test func namesNormalise() {
        #expect(StreetPlaceStyle.normalized("The Bean & Leaf Café") == "bean and leaf cafe")
        #expect(StreetPlaceStyle.normalized("Joe's Pizza") == "joes pizza")
        #expect(StreetPlaceStyle.normalized("Joe\u{2019}s Pizza") == "joes pizza")
        #expect(StreetPlaceStyle.normalized("The") == "the")
        #expect(StreetPlaceStyle.normalized("  ") == "")
    }

    @Test func aShopTheBaseMapAlreadyNamesNearbyIsNotDrawnTwice() {
        let places = [Self.poi("The Bean & Leaf Café", "MKPOICategoryCafe", at: Self.north(40))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Bean and Leaf Cafe", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func aSameNamedPinPastFiftyMetresIsAnotherBranch() {
        // Standard draws one Starbucks; Apple only has the next one, 70 m on: that one stays.
        let branch = [Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(70))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(branch, baseMap: base).count == 1)
        // The same shop with the two maps' pins 40 m apart is one.
        let drift = [Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(40))]
        #expect(StreetPlaceStyle.fillIns(drift, baseMap: base).isEmpty)
    }

    @Test func aChainsNextBranchIsStillDrawn() {
        let places = [Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(400))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Starbucks"])
    }

    @Test func aNameWithOnlyAQualifierAddedIsTheSamePlace() {
        let places = [
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(30)),
            Self.poi("Chase Bank", "MKPOICategoryBank", at: Self.north(50)),
        ]
        let base = [
            StreetPlaceStyle.BaseLabel(name: "Starbucks Coffee", coordinate: Self.corner),
            StreetPlaceStyle.BaseLabel(name: "Chase", coordinate: Self.north(45)),
        ]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func aDifferentBusinessSharingTheStartOfItsNameIsStillDrawn() {
        let places = [Self.poi("Joe's Pizza & Pasta", "MKPOICategoryRestaurant", at: Self.north(15))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Joe's Pizza", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Joe's Pizza & Pasta"])
        #expect(!StreetPlaceStyle.sameBusiness("joes pizza", "joes pizza and pasta"))
        #expect(StreetPlaceStyle.sameBusiness("chase", "chase bank"))
    }

    @Test func spellingsWithAndWithoutTheApostropheAreOnePlace() {
        let places = [Self.poi("Joes Pizza", "MKPOICategoryRestaurant", at: Self.north(20)),
                      Self.poi("McDonalds", "MKPOICategoryRestaurant", at: Self.north(200))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Joe's Pizza", coordinate: Self.corner),
                    StreetPlaceStyle.BaseLabel(name: "McDonald\u{2019}s", coordinate: Self.north(190))]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func twoLetterBrandsTakeAQualifierLikeAnyOther() {
        #expect(StreetPlaceStyle.sameBusiness("td", "td bank"))
        #expect(!StreetPlaceStyle.sameBusiness("td", "td garden"))
        let places = [Self.poi("TD Bank", "MKPOICategoryBank", at: Self.north(20))]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: [StreetPlaceStyle.BaseLabel(name: "TD", coordinate: Self.corner)]).isEmpty)
    }

    @Test func aStoresColourGoesWithItsGlyph() {
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "CVS")?.family == .health)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Corner Deli")?.family == .grocery)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Petite Boutique")?.family == .shopping)
        #expect(StreetPlaceStyle.look(forHint: "MKPOICategoryStore", name: "Something Else")?.family == .shopping)
    }

    @Test func aChainSpelledOutOnOneMapIsStillOnePlaceWhenClose() {
        let base = [StreetPlaceStyle.BaseLabel(name: "Chipotle", coordinate: Self.corner, category: "fast-food")]
        let near = [Self.poi("Chipotle Mexican Grill", "MKPOICategoryRestaurant", at: Self.north(20))]
        let far = [Self.poi("Chipotle Mexican Grill", "MKPOICategoryRestaurant", at: Self.north(80))]
        #expect(StreetPlaceStyle.fillIns(near, baseMap: base).isEmpty)
        #expect(StreetPlaceStyle.fillIns(far, baseMap: base).count == 1)
        // Without Standard saying what kind of place it is, a spelled-out name isn't enough.
        let unknown = [StreetPlaceStyle.BaseLabel(name: "Chipotle", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(near, baseMap: unknown).count == 1)
    }

    @Test func aSpelledOutNameOfAnotherKindIsAnotherBusiness() {
        // "Marlow" the shop beside "Marlow & Sons" the restaurant.
        let places = [Self.poi("Marlow", "MKPOICategoryStore", at: Self.north(20))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Marlow & Sons", coordinate: Self.corner, category: "restaurant")]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).count == 1)
        // And a qualifier doesn't pair a bank with a cafe.
        let bank = [Self.poi("Chase Bank", "MKPOICategoryBank", at: Self.north(20))]
        let cafe = [StreetPlaceStyle.BaseLabel(name: "Chase", coordinate: Self.corner, category: "cafe")]
        #expect(StreetPlaceStyle.fillIns(bank, baseMap: cafe).count == 1)
    }

    @Test func aVetFiledAsAnAnimalServiceIsTheClinicStandardNames() {
        // Apple files a vet under AnimalService (a service), Standard under `veterinary` (health).
        let base = [StreetPlaceStyle.BaseLabel(name: "Hudson Animal Hospital", coordinate: Self.corner,
                                               category: "veterinary")]
        let same = [Self.poi("Hudson Animal Hospital", "MKPOICategoryAnimalService", at: Self.north(15))]
        #expect(StreetPlaceStyle.fillIns(same, baseMap: base).isEmpty)
        // A differently named animal business next door is still its own fill-in.
        let groomer = [Self.poi("Wag Pet Grooming", "MKPOICategoryAnimalService", at: Self.north(15))]
        #expect(StreetPlaceStyle.fillIns(groomer, baseMap: base).map(\.name) == ["Wag Pet Grooming"])
    }

    @Test func aFamilyGuessedFromTheNameDoesNotSplitAnExactMatchAtOneSpot() {
        // Apple: a Store, its family guessed from "Pharmacy". Standard: a bakery. Same name, same door.
        let base = [StreetPlaceStyle.BaseLabel(name: "Bakery Pharmacy", coordinate: Self.corner, category: "bakery")]
        let here = [Self.poi("Bakery Pharmacy", "MKPOICategoryStore", at: Self.north(5))]
        #expect(StreetPlaceStyle.fillIns(here, baseMap: base).isEmpty)
        // Further than the tight radius, the disagreement still keeps them apart.
        let down = [Self.poi("Bakery Pharmacy", "MKPOICategoryStore", at: Self.north(40))]
        #expect(StreetPlaceStyle.fillIns(down, baseMap: base).count == 1)
        // Apple's own category (not a guess from the name) still vetoes, however close.
        let bank = [StreetPlaceStyle.BaseLabel(name: "Chase", coordinate: Self.corner, category: "cafe")]
        let chase = [Self.poi("Chase", "MKPOICategoryBank", at: Self.north(5))]
        #expect(StreetPlaceStyle.fillIns(chase, baseMap: bank).count == 1)
        // And another business next door is its own fill-in.
        let other = [Self.poi("Corner Pharmacy", "MKPOICategoryStore", at: Self.north(5))]
        #expect(StreetPlaceStyle.fillIns(other, baseMap: base).map(\.name) == ["Corner Pharmacy"])
    }

    @Test func standardsIconsSayWhatKindOfPlace() {
        #expect(StreetPlaceStyle.family(forMaki: "restaurant-pizza") == .food)
        #expect(StreetPlaceStyle.family(forMaki: "pharmacy") == .health)
        #expect(StreetPlaceStyle.family(forMaki: "nonsense") == nil)
        #expect(StreetPlaceStyle.compatible(.shopping, .health) == true)     // CVS
        #expect(StreetPlaceStyle.compatible(.money, .food) == false)
        #expect(StreetPlaceStyle.compatible(nil, .food) == nil)
    }

    @Test func ofTheMostPairsTheClosestAreTaken() {
        // Three branches (0, +40, −45 m) and labels at 0 and −21 m: the 0 m label is the 0 m
        // branch and the −21 m label the −45 m one, leaving +40 m (24 m in all, not 61 m).
        let places = [
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(0), id: "zero"),
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(40), id: "plus40"),
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(-45), id: "minus45"),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(0)),
                    StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(-21))]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["plus40"])
        #expect(StreetPlaceStyle.cheapestMostPairs([(0, 10, 0), (0, 11, 40), (0, 12, 45), (1, 10, 21), (1, 11, 61), (1, 12, 24)])
                == [0: 10, 1: 12])
    }

    @Test func aPlaceOfUnknownKindCanStillBeTheOneTheMapNames() {
        // No category from Apple: the plain pin says nothing against Mapbox's "restaurant".
        let places = [Self.poi("Joe's", nil, at: Self.north(20))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Joe's Restaurant", coordinate: Self.corner, category: "restaurant")]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
        #expect(StreetPlaceStyle.matchFamily(forHint: nil, name: "Joe's") == nil)
        #expect(StreetPlaceStyle.matchFamily(forHint: "MKPOICategoryBank", name: "Chase") == .money)
    }

    @Test func aLiquorStoreSpelledOutIsOnePlace() {
        let places = [Self.poi("Bottlerocket", "MKPOICategoryStore", at: Self.north(10))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Bottlerocket Wine & Spirit", coordinate: Self.corner, category: "alcohol-shop")]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func aQualifierThatSaysAnotherKindOfPlaceIsAnotherBusiness() {
        // The café "Union" and "Union Bar" next door.
        let cafe = [Self.poi("Union", "MKPOICategoryCafe", at: Self.north(30))]
        let bar = [StreetPlaceStyle.BaseLabel(name: "Union Bar", coordinate: Self.corner, category: "bar")]
        #expect(StreetPlaceStyle.fillIns(cafe, baseMap: bar).count == 1)
        // The bank "Chase" and Mapbox's "Chase Bank" are one.
        let bank = [Self.poi("Chase", "MKPOICategoryBank", at: Self.north(30))]
        let chase = [StreetPlaceStyle.BaseLabel(name: "Chase Bank", coordinate: Self.corner, category: "bank")]
        #expect(StreetPlaceStyle.fillIns(bank, baseMap: chase).isEmpty)
        #expect(!StreetPlaceStyle.qualifiersAgree("union", "union bar", plainFamily: .food))
        #expect(StreetPlaceStyle.qualifiersAgree("union", "union bar", plainFamily: nil))
    }

    @Test func aQualifierThatDisagreesStopsTheSpelledOutMatchToo() {
        // The café "Marlow" and "Marlow Bar" 20 m off: "bar" says another kind of place, at
        // every tier.
        let cafe = [Self.poi("Marlow", "MKPOICategoryCafe", at: Self.north(20))]
        let bar = [StreetPlaceStyle.BaseLabel(name: "Marlow Bar", coordinate: Self.corner, category: "bar")]
        #expect(StreetPlaceStyle.fillIns(cafe, baseMap: bar).count == 1)
    }

    @Test func aShopFiledAsAShopOnOneMapIsStillOnePlace() {
        // Apple's beauty shop, Standard's "shop".
        let places = [Self.poi("Sephora", "MKPOICategoryBeauty", at: Self.north(10))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Sephora", coordinate: Self.corner, category: "shop")]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func aDenseBlockIsMatchedQuickly() {
        // Nine full squares' worth: 1,000 Apple places and 300 Standard labels, names sharing
        // about 30 first words as Manhattan's do ("Joe's", "La", "Cafe"…), a third of them twins.
        let firsts = (0..<30).map { "Word\($0)" }
        var places: [IndoorPOI] = [], base: [StreetPlaceStyle.BaseLabel] = []
        for i in 0..<1_000 {
            let at = CLLocationCoordinate2D(latitude: 40.75 + Double(i % 50) * 0.0002, longitude: -73.99 + Double(i / 50) * 0.0002)
            let name = "\(firsts[i % 30]) Place \(i % 400)"
            places.append(IndoorPOI(id: "p\(i)", name: name, category: .shop, level: nil, coordinate: at, hint: "MKPOICategoryCafe"))
            if i % 3 == 0, base.count < 300 { base.append(StreetPlaceStyle.BaseLabel(name: name, coordinate: at, category: "cafe")) }
        }
        _ = StreetPlaceStyle.fillIns(Array(places.prefix(10)), baseMap: Array(base.prefix(5)))     // warm the caches
        let start = Date()
        let result = StreetPlaceStyle.fillIns(places, baseMap: base)
        // Generous for a Debug build on a busy machine; Release is far quicker.
        #expect(Date().timeIntervalSince(start) < 0.5)
        #expect(result.count == 700)
    }

    @Test func aCrowdOfOneNameIsPairedQuicklyAndFully() {
        // 20 Starbucks and 20 labels along one avenue, each label 15 m from its own: every pair
        // competes with its neighbours (one connected group), and all 20 still find their shop.
        var places: [IndoorPOI] = [], base: [StreetPlaceStyle.BaseLabel] = []
        for i in 0..<20 {
            places.append(Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(Double(i) * 30), id: "s\(i)"))
            base.append(StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(Double(i) * 30 + 15)))
        }
        let start = Date()
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
        #expect(Date().timeIntervalSince(start) < 0.5)
    }

    @Test func aRestaurantIsNotTheClothesShopThatSpellsOutItsName() {
        let restaurant = [Self.poi("Lucien", "MKPOICategoryRestaurant", at: Self.north(25))]
        let shop = [StreetPlaceStyle.BaseLabel(name: "Lucien Pellat Finet", coordinate: Self.corner, category: "clothing-store")]
        #expect(StreetPlaceStyle.fillIns(restaurant, baseMap: shop).count == 1)
        // Exact names still pair across a shop filing, and a liquor store still spells out.
        let sephora = [Self.poi("Sephora", "MKPOICategoryBeauty", at: Self.north(10))]
        #expect(StreetPlaceStyle.fillIns(sephora, baseMap: [StreetPlaceStyle.BaseLabel(name: "Sephora", coordinate: Self.corner,
                                                                                         category: "shop")]).isEmpty)
        let bottlerocket = [Self.poi("Bottlerocket", "MKPOICategoryStore", at: Self.north(10))]
        #expect(StreetPlaceStyle.fillIns(bottlerocket, baseMap: [StreetPlaceStyle.BaseLabel(
            name: "Bottlerocket Wine & Spirit", coordinate: Self.corner, category: "alcohol-shop")]).isEmpty)
        // A shop on one map, a bakery by name on the other.
        let levain = [Self.poi("Levain Bakery", "MKPOICategoryBakery", at: Self.north(15))]
        #expect(StreetPlaceStyle.fillIns(levain, baseMap: [StreetPlaceStyle.BaseLabel(name: "Levain", coordinate: Self.corner,
                                                                                        category: "shop")]).isEmpty)
    }

    @Test func oneNameForTwoKindsOfPlaceIsTwoBusinesses() {
        let places = [Self.poi("Union", "MKPOICategoryBank", at: Self.north(20))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Union", coordinate: Self.corner, category: "restaurant")]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).count == 1)
    }

    @Test func asManyLabelsAsPossibleFindTheirShop() {
        // Two Starbucks along a street (0 m, 70 m) and Mapbox pins for both (−40 m, 30 m). The
        // 30 m pin is nearest the first, but taking it would leave the −40 m pin without one.
        let places = [
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(0), id: "a"),
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(70), id: "b"),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(-40)),
                    StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(30))]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).isEmpty)
    }

    @Test func aCommonFirstWordIsNotEnough() {
        let places = [Self.poi("Golden Unicorn", "MKPOICategoryRestaurant", at: Self.north(10))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Golden Krust", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).count == 1)
        #expect(!StreetPlaceStyle.spellsOut("joes pizza", "joes pizza and pasta"))
    }

    @Test func neighboursThatPartAfterASharedStartAreTwoBusinesses() {
        let places = [Self.poi("Marlow & Daughters", "MKPOICategoryStore", at: Self.north(25))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Marlow & Sons", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).count == 1)
        #expect(StreetPlaceStyle.spellsOut("chipotle", "chipotle mexican grill"))
        #expect(!StreetPlaceStyle.spellsOut("marlow and sons", "marlow and daughters"))
        #expect(!StreetPlaceStyle.spellsOut("marlow", "marlow and sons"))           // "& Sons": another name
    }

    @Test func aSharedFirstWordPairsOnlyAfterBetterMatches() {
        // "Chipotle" on the map is Apple's "Chipotle" a little further off, not the "Chipotle
        // Catering" office beside it.
        let places = [
            Self.poi("Chipotle Catering", "MKPOICategoryRestaurant", at: Self.north(5)),
            Self.poi("Chipotle", "MKPOICategoryRestaurant", at: Self.north(30)),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Chipotle", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Chipotle Catering"])
    }

    @Test func oneBaseLabelAccountsForOnePlaceTheNearest() {
        // Two branches across a plaza, one named by Mapbox: the other is still drawn.
        let places = [
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(70), id: "far"),
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(10), id: "near"),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["far"])
        // The same label read twice still stands for one place.
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base + base).map(\.id) == ["far"])
    }

    @Test func anExactNameIsMatchedBeforeACloserLooseOne() {
        // "Chase" on the map is Apple's "Chase", not the "Chase Bank" ATM lobby nearer to it.
        let places = [
            Self.poi("Chase Bank", "MKPOICategoryBank", at: Self.north(5)),
            Self.poi("Chase", "MKPOICategoryBank", at: Self.north(40)),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Chase", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Chase Bank"])
    }

    @Test func theResultDoesNotDependOnTheOrderLabelsComeBackIn() {
        let places = [
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(10), id: "a"),
            Self.poi("Starbucks", "MKPOICategoryCafe", at: Self.north(60), id: "b"),
            Self.poi("Key Food", "MKPOICategoryFoodMarket", at: Self.north(30)),
        ]
        let base = [StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.corner), StreetPlaceStyle.BaseLabel(name: "Key Food", coordinate: Self.north(25)),
                    StreetPlaceStyle.BaseLabel(name: "Starbucks", coordinate: Self.north(70))]
        let forward = StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id)
        let backward = StreetPlaceStyle.fillIns(places, baseMap: base.reversed()).map(\.id)
        #expect(forward == backward)
        #expect(forward.isEmpty)
    }

    private static func coverage(_ corners: [(Double, Double)]) -> StreetPlaceStyle.Coverage {
        StreetPlaceStyle.Coverage(corners: corners.map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) },
                                  distance: 300, style: "explore")
    }

    @Test func coverageHoldsTheGroundInsideItsCorners() {
        // North up: top-left, top-right, bottom-right, bottom-left.
        let area = Self.coverage([(40.68, -73.95), (40.68, -73.94), (40.67, -73.94), (40.67, -73.95)])
        #expect(area.contains(Self.corner))
        #expect(!area.contains(Self.north(2_000)))
    }

    @Test func aMapTurnedRoundStillHoldsItsGround() {
        // Facing south the screen's top-left is the south-east corner: the same ground, wound the
        // other way round.
        let area = Self.coverage([(40.67, -73.94), (40.67, -73.95), (40.68, -73.95), (40.68, -73.94)])
        #expect(area.contains(Self.corner))
        #expect(!area.contains(Self.north(2_000)))
        // Turned 45°: a diamond. The box round it would take in its corners; the diamond doesn't.
        let diamond = Self.coverage([(40.685, -73.9442), (40.6782, -73.937), (40.671, -73.9442), (40.6782, -73.951)])
        #expect(diamond.contains(Self.corner))
        #expect(!diamond.contains(CLLocationCoordinate2D(latitude: 40.684, longitude: -73.938)))
    }

    @Test func aTiltedMapHoldsItsWiderFarEdge() {
        // Pitched: the far (top) edge spans more ground than the near one.
        let area = Self.coverage([(40.70, -73.97), (40.70, -73.92), (40.675, -73.94), (40.675, -73.95)])
        #expect(area.contains(Self.corner))
        #expect(area.contains(CLLocationCoordinate2D(latitude: 40.698, longitude: -73.965)))
        #expect(!area.contains(CLLocationCoordinate2D(latitude: 40.676, longitude: -73.965)))
    }

    @Test func aViewAcrossTheAntimeridianHoldsTogether() {
        let area = Self.coverage([(-16.0, 179.99), (-16.0, -179.99), (-16.01, -179.99), (-16.01, 179.99)])
        #expect(area.contains(CLLocationCoordinate2D(latitude: -16.005, longitude: 179.995)))
        #expect(area.contains(CLLocationCoordinate2D(latitude: -16.005, longitude: -179.995)))
        #expect(!area.contains(CLLocationCoordinate2D(latitude: -16.005, longitude: 0)))
    }

    @Test func aReadSpeaksOnlyForAMapDrawnNearlyTheSameWay() {
        func read(_ distance: Double, _ bearing: Double = 0, _ style: String = "explore", pitch: Double = 0) -> StreetPlaceStyle.Coverage {
            StreetPlaceStyle.Coverage(corners: [], distance: distance, bearing: bearing, pitch: pitch, style: style)
        }
        let now = read(300)
        #expect(read(300).speaks(for: now))
        #expect(read(330).speaks(for: now))                  // a nudge of the pinch
        #expect(!read(424).speaks(for: now))                 // half a zoom level further out
        #expect(!read(212).speaks(for: now))                 // half a level closer in
        #expect(read(300, 25).speaks(for: now))
        #expect(read(300, 350).speaks(for: read(300, 15)))   // across north
        #expect(!read(300, 90).speaks(for: now))             // turned a quarter
        #expect(!read(300, 0, "driving").speaks(for: now))
        #expect(read(300, pitch: 8).speaks(for: now))
        #expect(!read(300, pitch: 50).speaks(for: now))          // tilted: labels laid out afresh
    }

    @Test func groundMeetsASquareItOnlyCrossesTheEdgeOf() {
        // A thin turned strip crossing the box's corner region: no corner of either is inside
        // the other, but their edges cross.
        let strip = Self.coverage([(40.6805, -73.9500), (40.6807, -73.9498), (40.6757, -73.9448), (40.6755, -73.9450)])
        #expect(strip.meets(south: 40.6770, west: -73.9490, north: 40.6790, east: -73.9470))
        #expect(!strip.meets(south: 40.6900, west: -73.9300, north: 40.6920, east: -73.9280))
    }

    @Test func aLandmarkStandsAtItsPointOrTheMiddleOfItsOutline() {
        let point = MapboxBaseMapQuery.anchor(of: .point(Point(Self.corner)))
        #expect(point?.latitude == Self.corner.latitude)
        let square = [CLLocationCoordinate2D(latitude: 0, longitude: 0), CLLocationCoordinate2D(latitude: 0, longitude: 2),
                      CLLocationCoordinate2D(latitude: 2, longitude: 2), CLLocationCoordinate2D(latitude: 2, longitude: 0)]
        let middle = MapboxBaseMapQuery.anchor(of: .polygon(Polygon([square])))
        #expect(middle?.latitude == 1 && middle?.longitude == 1)
    }

    @Test func theSameReadSentAgainIsTheSameRead() {
        let corners = [(40.68, -73.95), (40.68, -73.94), (40.67, -73.94), (40.67, -73.95)].map {
            CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1)
        }
        let first = StreetPlaceStyle.Coverage(corners: corners, distance: 300, style: "explore", readAt: 100)
        let again = StreetPlaceStyle.Coverage(corners: corners, distance: 300, style: "explore", readAt: 105)
        #expect(first == again)
        #expect(first != StreetPlaceStyle.Coverage(corners: corners, distance: 300, bearing: 40, style: "explore"))
    }

    @Test func aReadWithNoCornersHoldsNothing() {
        #expect(!Self.coverage([]).contains(Self.corner))
        // Corners clamped to one point or a line (the horizon) hold nothing rather than everything.
        let c = (Self.corner.latitude, Self.corner.longitude)
        #expect(!Self.coverage([c, c, c, c]).contains(Self.corner))
        #expect(!Self.coverage([(40.67, -73.95), (40.68, -73.94), (40.68, -73.94), (40.67, -73.95)]).contains(Self.corner))
    }

    @Test func aTiltedReadVouchesOnlyForTheNearGround() {
        let size = CGSize(width: 400, height: 800)
        #expect(MapboxBaseMapQuery.heldGround(in: size, pitch: 0) == CGRect(x: 30, y: 30, width: 340, height: 740))
        #expect(MapboxBaseMapQuery.heldGround(in: size, pitch: 45)?.minY == 310)
        #expect(MapboxBaseMapQuery.heldGround(in: size, pitch: 70) == nil)
    }

    @Test func shortNamesNeedAnExactMatch() {
        // "Bar" is a prefix of "Bar Tabac", but four letters or fewer is too little to call it the same place.
        let places = [Self.poi("Bar", "MKPOICategoryNightlife", at: Self.north(20))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Bar Tabac", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Bar"])
    }

    @Test func aDifferentShopNextDoorIsStillDrawn() {
        let places = [Self.poi("Chase", "MKPOICategoryBank", at: Self.north(10))]
        let base = [StreetPlaceStyle.BaseLabel(name: "Key Food", coordinate: Self.corner)]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: base).map(\.id) == ["Chase"])
    }

    @Test func droppedCategoriesAndBlankNamesNeverFillIn() {
        let places = [
            Self.poi("Atlantic Av–Barclays Ctr", "MKPOICategoryPublicTransport"),
            Self.poi("Chase ATM", "MKPOICategoryATM"),
            Self.poi("  ", "MKPOICategoryCafe"),
            Self.poi("Corner Deli", "MKPOICategoryStore"),
        ]
        #expect(StreetPlaceStyle.fillIns(places, baseMap: []).map(\.id) == ["Corner Deli"])
    }

    @Test func everyFillInBecomesOneFeatureWithItsImage() {
        let places = [
            Self.poi("Chase", "MKPOICategoryBank"),
            Self.poi("Citibank", "MKPOICategoryBank", at: Self.north(100)),
            Self.poi("Shell", "MKPOICategoryGasStation", at: Self.north(200)),
            Self.poi("Bus stop", "MKPOICategoryPublicTransport", at: Self.north(300)),
        ]
        let result = StreetPlaceLayers.features(places, isDark: true)
        #expect(result.items.count == 3)
        // Two banks share one disc image.
        #expect(result.looks.count == 2)
    }

    // MARK: Map light

    @Test func labelsFollowTheMapsLightNotThePhones() {
        #expect(!MapLook.day.drawsDark(in: .dark))
        #expect(!MapLook.dawn.drawsDark(in: .dark))
        #expect(MapLook.night.drawsDark(in: .light))
        #expect(MapLook.dusk.drawsDark(in: .light))
        #expect(MapLook.auto.drawsDark(in: .dark))
        #expect(!MapLook.auto.drawsDark(in: .light))
    }
}

#if DEBUG
struct DebugCameraTests {
    @Test func readsADistanceAndAnOptionalPitch() throws {
        let camera = try #require(DebugCamera.parse("40.6782, -73.9442, 300"))
        #expect(camera.coordinate.latitude == 40.6782 && camera.coordinate.longitude == -73.9442)
        #expect(camera.distance == 300 && camera.zoom == nil && camera.pitch == 0)
        #expect(DebugCamera.parse("40.6782,-73.9442,300,45")?.pitch == 45)
    }

    @Test func readsAZoomWrittenWithAZ() throws {
        let camera = try #require(DebugCamera.parse("40.7128,-74.006,z16.5"))
        #expect(camera.zoom == 16.5 && camera.distance == nil && camera.pitch == 0)
        #expect(DebugCamera.parse("40.7128,-74.006,Z18,30")?.pitch == 30)
    }

    @Test func rejectsWhatIsMissingOrOutOfRange() {
        for raw in [nil, "", "40.7,-74", "40.7,-74,300,10,1", "91,-74,300", "40.7,-181,300", "40.7,-74,0",
                    "40.7,-74,z23", "40.7,-74,z", "40.7,-74,nan", "40.7,-74,300,90", "40.7,,300", "inf,-74,300"] {
            #expect(DebugCamera.parse(raw) == nil, "\(raw ?? "nil")")
        }
    }
}
#endif

/// The base-map read, driven by hand: what the map would answer, and when.
@MainActor
struct MapboxBaseMapQueryTests {
    @MainActor final class Reads {
        var answers: [MapboxBaseMapQuery.Answer] = []
        var cancelled = 0
        var reports: [(labels: [String], corners: Int, distance: Double)] = []
        var landmarkFlags: [Bool] = []
        var told = 0
    }

    struct Failure: Error {}

    private static let spot = CLLocationCoordinate2D(latitude: 40.7192, longitude: -73.9566)
    private static let square = [(0.002, -0.002), (0.002, 0.002), (-0.002, 0.002), (-0.002, -0.002)].map {
        CLLocationCoordinate2D(latitude: spot.latitude + $0.0, longitude: spot.longitude + $0.1)
    }

    private func start(_ query: MapboxBaseMapQuery, _ reads: Reads, distance: Double = 300, reporting: Bool = true) {
        var report: MapboxBaseMapQuery.Report?
        if reporting {
            report = { labels, area in
                let names = labels.map(\.name)
                reads.reports.append((labels: names, corners: area.corners.count, distance: area.distance))
            }
        }
        query.read(distance: distance, style: "explore", report: report,
                   corners: { Self.square },
                   query: { answer in
                       reads.answers.append(answer)
                       return { reads.cancelled += 1 }
                   })
    }

    /// Reports arrive on the main queue's next turn.
    private func settle(_ reads: Reads, until count: Int) async throws {
        let deadline = Date().addingTimeInterval(2)
        while reads.reports.count < count, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aReadReportsItsLabelsAndGround() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        start(query, reads)
        reads.answers[0](.success([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: Self.spot)]))
        try await settle(reads, until: 1)
        #expect(reads.reports.count == 1)
        #expect(reads.reports.first?.labels == ["Devoción"])
        #expect(reads.reports.first?.corners == 4)
    }

    @Test func aReadOvertakenByANewerOneIsDropped() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        start(query, reads)
        start(query, reads)
        #expect(reads.cancelled == 1)
        reads.answers[0](.success([StreetPlaceStyle.BaseLabel(name: "Old", coordinate: Self.spot)]))
        reads.answers[1](.success([StreetPlaceStyle.BaseLabel(name: "New", coordinate: Self.spot)]))
        try await settle(reads, until: 1)
        // The main queue runs in order, so the old answer had its turn before the new one.
        #expect(reads.reports.map { $0.labels } == [["New"]])
    }

    @Test func aReadStillOutWhenTheCameraMovesIsDropped() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        start(query, reads)
        query.invalidate()
        #expect(reads.cancelled == 1)
        reads.answers[0](.success([StreetPlaceStyle.BaseLabel(name: "Moved", coordinate: Self.spot)]))
        start(query, reads)
        reads.answers[1](.success([StreetPlaceStyle.BaseLabel(name: "Settled", coordinate: Self.spot)]))
        try await settle(reads, until: 1)
        #expect(reads.reports.map { $0.labels } == [["Settled"]])
        // Nothing out: moving again cancels nothing.
        query.invalidate()
        #expect(reads.cancelled == 1)
    }

    @Test func aReadSaysWhetherTheLandmarksWereReadToo() async throws {
        let query = MapboxBaseMapQuery()
        let reads = Reads()
        query.read(distance: 300, style: "explore", report: { _, area in reads.landmarkFlags.append(area.landmarksRead) },
                   corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        reads.answers[0](.success(StreetPlaceStyle.BaseRead(labels: [], landmarksRead: false)))
        let deadline = Date().addingTimeInterval(2)
        while reads.landmarkFlags.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reads.landmarkFlags == [false])
    }

    @Test func whileFollowingTheDotTheLabelsAreReadNowAndThen() {
        #expect(MapboxBaseMapQuery.readsWhileGliding(sinceLast: 2, movedPoints: nil))
        #expect(MapboxBaseMapQuery.readsWhileGliding(sinceLast: 2, movedPoints: 60))
        #expect(!MapboxBaseMapQuery.readsWhileGliding(sinceLast: 1, movedPoints: 60))     // too soon
        // Owed after a zoom or turn: read once the camera has held still, wherever its centre.
        #expect(MapboxBaseMapQuery.readsWhileGliding(sinceLast: 2, movedPoints: 0, owed: true, steadyFor: 0.5))
        #expect(!MapboxBaseMapQuery.readsWhileGliding(sinceLast: 2, movedPoints: 0, owed: true, steadyFor: 0.1))
        // Never still (a heading-up map turning with the compass): read anyway after 3 s.
        #expect(MapboxBaseMapQuery.readsWhileGliding(sinceLast: 3.1, movedPoints: 0, owed: true, steadyFor: 0))
        // Owed, never still, but walked on 40 pt: read.
        #expect(MapboxBaseMapQuery.readsWhileGliding(sinceLast: 2, movedPoints: 60, owed: true, steadyFor: 0))
        #expect(!MapboxBaseMapQuery.readsWhileGliding(sinceLast: 5, movedPoints: 10))     // hardly moved
    }

    @Test func thePairOfReadsAnswersOnceWithBoth() {
        final class Answers: @unchecked Sendable { var got: [Result<StreetPlaceStyle.BaseRead, any Error>] = [] }
        let label = StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: Self.spot)
        let mark = StreetPlaceStyle.BaseLabel(name: "Williamsburgh Savings Bank Tower", coordinate: Self.spot, isLandmark: true)

        let both = MapboxQueryPair(), bothAnswers = Answers()
        both.pois = .success([label])
        both.finish { bothAnswers.got.append($0) }
        #expect(bothAnswers.got.isEmpty)                                  // waits for the landmarks
        both.landmarks = .success([mark])
        both.finish { bothAnswers.got.append($0) }
        both.finish { bothAnswers.got.append($0) }
        #expect(bothAnswers.got.count == 1)
        #expect((try? bothAnswers.got.first?.get())?.labels.count == 2)

        let noMarks = MapboxQueryPair(), noMarksAnswers = Answers()
        noMarks.pois = .success([label]); noMarks.landmarks = .failure(Failure())
        noMarks.finish { noMarksAnswers.got.append($0) }
        #expect((try? noMarksAnswers.got.first?.get())?.landmarksRead == false)

        let noPlaces = MapboxQueryPair(), noPlacesAnswers = Answers()
        noPlaces.pois = .failure(Failure()); noPlaces.landmarks = .success([mark])
        noPlaces.finish { noPlacesAnswers.got.append($0) }
        #expect(noPlacesAnswers.got.count == 1)
        if case .success = noPlacesAnswers.got.first { Issue.record("a read whose places failed must fail") }

        let cancelled = MapboxQueryPair(), cancelledAnswers = Answers()
        cancelled.cancel()
        cancelled.pois = .success([label]); cancelled.landmarks = .success([])
        cancelled.finish { cancelledAnswers.got.append($0) }
        #expect(cancelledAnswers.got.isEmpty)
    }

    @Test func staleIsMeasuredFromTheLastReadThatAnswered() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        func send(bearing: Double, pitch: Double) {
            query.read(distance: 300, bearing: bearing, pitch: pitch, style: "explore",
                       report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                       corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        }
        #expect(!query.needsStaleReport(bearing: 90, pitch: 0))                // nothing answered yet
        send(bearing: 0, pitch: 0)
        reads.answers[0](.success([]))
        try await settle(reads, until: 1)
        send(bearing: 25, pitch: 8)                                             // sent at 25°, then dropped
        query.invalidate()
        #expect(!query.needsStaleReport(bearing: 20, pitch: 5))
        #expect(query.needsStaleReport(bearing: 50, pitch: 0))                 // 50° from the 0° on show
        #expect(!query.needsStaleReport(bearing: 60, pitch: 0))                // told once
        // Tilt, from a fresh answer at 0°.
        send(bearing: 0, pitch: 0)
        reads.answers[2](.success([]))
        try await settle(reads, until: 2)
        #expect(query.needsStaleReport(bearing: 0, pitch: 15))
    }

    @Test func aStaleSignalOvertakenByAnAnswerIsDropped() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        func send(bearing: Double) {
            query.read(distance: 300, bearing: bearing, style: "explore",
                       report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                       corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        }
        send(bearing: 0)
        reads.answers[0](.success([]))
        try await settle(reads, until: 1)
        send(bearing: 28)
        reads.answers[1](.success([]))                                 // answered, delivery queued
        query.raiseStale(bearing: 31, pitch: 0) { reads.told += 1 }    // 31° from the 0° on show
        try await settle(reads, until: 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reads.told == 0)                                       // the 28° answer landed first
    }

    /// A read that keeps failing at a still camera: retried by itself, a bounded number of times.
    private func sendRetrying(_ query: MapboxBaseMapQuery, _ reads: Reads) {
        query.read(distance: 300, style: "explore",
                   report: { labels, area in reads.reports.append((labels.map { $0.name }, area.corners.count, 0)) },
                   retry: { [weak query] in if let query { sendRetrying(query, reads) } },
                   corners: { Self.square },
                   query: { answer in reads.answers.append(answer); return { reads.cancelled += 1 } })
    }

    @Test func aFailedReadIsRetriedWithoutAnotherCameraEvent() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        query.retryDelay = 0.02
        sendRetrying(query, reads)
        reads.answers[0](.failure(Failure()))
        try await settle(reads, until: 1)
        #expect(reads.reports.last?.corners == 0)                      // the failure, reported as no ground
        let deadline = Date().addingTimeInterval(2)
        while reads.answers.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(reads.answers.count == 2)                              // tried again, nothing else moved
        reads.answers[1](.success([StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: Self.spot)]))
        try await settle(reads, until: 2)
        #expect(reads.reports.last?.labels == ["Devoción"])
        #expect(reads.reports.last?.corners == 4)                      // usable ground: fill-ins come back
    }

    @Test func retriesStopAfterTheirLimit() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        query.retryDelay = 0.005
        sendRetrying(query, reads)
        for attempt in 0...MapboxBaseMapQuery.maxRetries {
            let deadline = Date().addingTimeInterval(2)
            while reads.answers.count <= attempt, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
            reads.answers[attempt](.failure(Failure()))
            try await settle(reads, until: attempt + 1)
        }
        try await Task.sleep(for: .milliseconds(150))
        #expect(reads.answers.count == MapboxBaseMapQuery.maxRetries + 1)
    }

    @Test func aRetryIsCancelledByAMoveOrAReset() async throws {
        for cancel in [{ (q: MapboxBaseMapQuery) in q.invalidate() }, { (q: MapboxBaseMapQuery) in q.reset() }] {
            let query = MapboxBaseMapQuery(), reads = Reads()
            query.retryDelay = 0.05
            sendRetrying(query, reads)
            reads.answers[0](.failure(Failure()))
            try await settle(reads, until: 1)
            cancel(query)                                              // a gesture frame, a style reload
            try await Task.sleep(for: .milliseconds(200))
            #expect(reads.answers.count == 1)
        }
    }

    @Test func aFollowReadWaitsForTheMapToFinishDrawing() {
        let query = MapboxBaseMapQuery()
        #expect(query.renderSettled(at: 100))                          // nothing drawn yet says otherwise
        query.frameFinished(full: false, placementChanged: false, at: 100)
        #expect(!query.renderSettled(at: 100))                         // tiles still coming in
        #expect(!query.renderSettled(at: 110))                         // never read half-drawn, however long
        query.frameFinished(full: true, placementChanged: true, at: 110)
        #expect(!query.renderSettled(at: 110.2))                       // labels still fading in
        #expect(query.renderSettled(at: 110 + MapboxBaseMapQuery.placementSettle))
    }

    @Test func theFirstWholeFrameIsNotYetSettled() {
        // New ground: whole at last, but its labels may not be placed on that very frame.
        let query = MapboxBaseMapQuery()
        query.frameFinished(full: false, placementChanged: false, at: 100)
        query.frameFinished(full: true, placementChanged: false, at: 110)
        #expect(!query.renderSettled(at: 110.1))
        #expect(query.renderSettled(at: 110 + MapboxBaseMapQuery.placementSettle))
    }

    @Test func patienceStartsAfreshAfterARead() {
        let query = MapboxBaseMapQuery()
        query.frameFinished(full: true, placementChanged: true, at: 0)
        #expect(!query.renderSettled(at: 0))                           // waiting starts here
        query.read(distance: 300, style: "explore", report: nil, corners: { [] }, query: { _ in {} })
        query.frameFinished(full: true, placementChanged: true, at: 10)
        #expect(!query.renderSettled(at: 10))                          // not "waited 10 s already"
    }

    @Test func aMapThatKeepsReplacingItsLabelsIsReadAfterAWhile() {
        let query = MapboxBaseMapQuery()
        var now = 200.0
        query.frameFinished(full: true, placementChanged: true, at: now)
        #expect(!query.renderSettled(at: now))
        // A heading-up map turning slowly: placement changes every 0.3 s, never settling.
        while now < 200 + MapboxBaseMapQuery.placementPatience - 0.3 {
            now += 0.3
            query.frameFinished(full: true, placementChanged: true, at: now)
            #expect(!query.renderSettled(at: now))
        }
        now = 200 + MapboxBaseMapQuery.placementPatience
        query.frameFinished(full: true, placementChanged: true, at: now)
        #expect(query.renderSettled(at: now))
    }

    @Test func aReadWaitsForAFrameDrawnAfterTheCameraMoved() {
        let query = MapboxBaseMapQuery()
        var now = 100.0
        query.clock = { now }
        var sent = 0
        query.frameFinished(full: true, placementChanged: false, at: 100)  // an old, settled frame
        now = 101
        query.noteCameraMoved(at: 101)                                     // the camera moves on
        query.requestFrameRead { sent += 1 }
        #expect(sent == 0)                                                 // the old frame doesn't count
        now = 101.1
        query.frameFinished(full: false, placementChanged: false, at: 101.1)
        #expect(sent == 0)                                                 // drawn, but tiles missing
        now = 101.2
        query.frameFinished(full: true, placementChanged: true, at: 101.2)
        #expect(sent == 0)                                                 // labels just placed
        now = 101.6
        query.frameFinished(full: true, placementChanged: false, at: 101.6)
        #expect(sent == 1)                                                 // drawn and settled
        query.frameFinished(full: true, placementChanged: false, at: 101.7)
        #expect(sent == 1)                                                 // once
    }

    @Test func placesTurnedBackOnAreReadOnlyOnceStandardHasDrawnThem() {
        // Leaving a venue at a still camera: the last frame (drawn without Standard's places) is
        // newer than the last camera move, but says nothing about the places now turned on.
        let query = MapboxBaseMapQuery()
        var now = 299.0
        query.clock = { now }
        var sent = 0
        query.noteCameraMoved(at: 290)
        query.frameFinished(full: true, placementChanged: false, at: 299)
        now = 300
        query.requestFrameRead(afterNewFrame: true) { sent += 1 }
        #expect(sent == 0)                                                 // not on the old frame
        now = 300.1
        query.frameFinished(full: true, placementChanged: true, at: 300.1)
        now = 300.3
        query.frameFinished(full: true, placementChanged: false, at: 300.3)
        #expect(sent == 0)                                                 // still fading in
        now = 300.5
        query.frameFinished(full: true, placementChanged: false, at: 300.5)
        #expect(sent == 1)
    }

    @Test func aMapThatDrawsNothingNewLeavesTheGroundUncovered() async throws {
        // No frame after the change at all: judging from the old frame could name shops whose
        // Standard labels are about to appear, so the read waits (the next frame or idle sends it).
        let query = MapboxBaseMapQuery()
        var now = 400.0
        query.clock = { now }
        var sent = 0
        query.frameFinished(full: true, placementChanged: false, at: 399)
        query.requestFrameRead(afterNewFrame: true) { sent += 1 }
        now = 400 + MapboxBaseMapQuery.placementPatience + 0.1
        try await Task.sleep(for: .seconds(MapboxBaseMapQuery.placementSettle * 2.5))
        #expect(sent == 0)
        query.frameFinished(full: true, placementChanged: false, at: now)  // a frame at last: it starts
        #expect(sent == 0)                                                 // ...the settle wait
        now += MapboxBaseMapQuery.placementSettle
        query.frameFinished(full: true, placementChanged: false, at: now)
        #expect(sent == 1)
    }

    @Test func aFrameJustBeforeThePatienceRunsOutStillHasToSettle() {
        let query = MapboxBaseMapQuery()
        var now = 500.0
        query.clock = { now }
        var sent = 0
        query.frameFinished(full: false, placementChanged: false, at: 499)
        query.requestFrameRead(afterNewFrame: true) { sent += 1 }
        now = 502.9
        query.frameFinished(full: true, placementChanged: true, at: 502.9)
        now = 503.1
        query.frameFinished(full: true, placementChanged: false, at: 503.1)
        #expect(sent == 0)                                                 // 0.2 s whole: not yet
        now = 503.3
        query.frameFinished(full: true, placementChanged: false, at: 503.3)
        #expect(sent == 1)
    }

    @Test func droppingTheQueryOutKeepsTheReadWaitingToGo() {
        // A follow-mode turn drops the query in flight, not the read queued to recover from it.
        let query = MapboxBaseMapQuery()
        var now = 600.0
        query.clock = { now }
        var sent = 0
        query.frameFinished(full: false, placementChanged: false, at: 599.9)  // new ground loading
        query.noteCameraMoved(at: 600)
        query.requestFrameRead { sent += 1 }
        for step in 1...5 {                                                // still turning and moving
            now = 600 + Double(step) * 0.05
            query.noteCameraMoved(at: now)
            query.dropInFlight()
            query.frameFinished(full: true, placementChanged: false, at: now + 0.01)
        }
        #expect(sent == 0)                                                 // whole for 0.2 s only
        now = 601
        query.frameFinished(full: true, placementChanged: false, at: 601)
        #expect(sent == 1)                                                 // exactly one, once settled
        query.frameFinished(full: true, placementChanged: false, at: 601.5)
        #expect(sent == 1)
    }

    @Test func aTurningFollowCameraStillGetsItsReadWithinThePatience() {
        // Heading-up round a corner: the camera moves every step, the query out is dropped each
        // time, labels re-place all along. The queued read keeps its wait and goes once.
        let query = MapboxBaseMapQuery()
        var now = 0.0
        query.clock = { now }
        var sent: [Double] = []
        query.noteCameraMoved(at: 0)
        query.requestFrameRead { sent.append(now) }
        for step in 0...31 {
            now = Double(step) * 0.1
            if step == 15 { query.requestFrameRead { sent.append(now) } }  // a later request replaces it
            query.noteCameraMoved(at: now)
            query.dropInFlight()
            now += 0.01
            query.frameFinished(full: true, placementChanged: true, at: now)
        }
        #expect(sent.count == 1)
        #expect((sent.first ?? 0) >= MapboxBaseMapQuery.placementPatience)
    }

    @Test func aWaitingReadIsDroppedByAMove() {
        let query = MapboxBaseMapQuery()
        var sent = 0
        query.clock = { 50 }
        query.noteCameraMoved(at: 50)
        query.requestFrameRead { sent += 1 }
        query.invalidate()                                                 // a gesture frame
        query.frameFinished(full: true, placementChanged: false, at: 51)
        #expect(sent == 0)
    }

    @Test func aReadWhoseLandmarksFailedNamesWhatItCanAndTriesAgain() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        query.retryDelay = 0.02
        func send() {
            query.read(distance: 300, style: "explore",
                       report: { labels, area in
                           reads.reports.append((labels.map { $0.name }, area.corners.count, 0))
                           reads.landmarkFlags.append(area.landmarksRead)
                       },
                       retry: { send() },
                       corners: { Self.square },
                       query: { answer in reads.answers.append(answer); return {} })
        }
        send()
        let cafe = StreetPlaceStyle.BaseLabel(name: "Devoción", coordinate: Self.spot)
        reads.answers[0](.success(StreetPlaceStyle.BaseRead(labels: [cafe], landmarksRead: false)))
        try await settle(reads, until: 1)
        #expect(reads.reports[0].labels == ["Devoción"])                   // the POIs it got are used
        #expect(reads.landmarkFlags == [false])
        let deadline = Date().addingTimeInterval(2)
        while reads.answers.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(reads.answers.count == 2)                                  // tried again, camera still
        reads.answers[1](.success([cafe]))
        try await settle(reads, until: 2)
        #expect(reads.landmarkFlags == [false, true])                      // landmark-like places now judged
    }

    @Test func aStaleSignalOvertakenByAFailedReadStillLands() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        func send(bearing: Double) {
            query.read(distance: 300, bearing: bearing, style: "explore",
                       report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                       corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        }
        send(bearing: 0)
        reads.answers[0](.success([]))
        try await settle(reads, until: 1)
        send(bearing: 28)
        reads.answers[1](.failure(Failure()))                          // failed, delivery queued
        query.raiseStale(bearing: 31, pitch: 0) { reads.told += 1 }    // 31° from the 0° on show
        try await settle(reads, until: 2)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reads.told == 1)                                       // 0° is still what's on show
    }

    @Test func aFailedReadKeepsTheEarlierBaseline() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        func send(bearing: Double) {
            query.read(distance: 300, bearing: bearing, style: "explore",
                       report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                       corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        }
        send(bearing: 0)
        reads.answers[0](.success([]))
        try await settle(reads, until: 1)
        send(bearing: 25)
        reads.answers[1](.failure(Failure()))
        try await settle(reads, until: 2)
        // The fill-ins on show are still the 0° read's: 50° is past it.
        #expect(query.needsStaleReport(bearing: 50, pitch: 0))
    }

    @Test func aReadLandingAfterATiltPastSixtyIsDropped() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        query.read(distance: 300, pitch: 58, style: "explore",
                   report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                   corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        reads.answers[0](.success([StreetPlaceStyle.BaseLabel(name: "Late", coordinate: Self.spot)]))
        query.pitchChanged(to: 62)                                         // answered, not yet delivered
        try await Task.sleep(for: .milliseconds(50))
        #expect(reads.reports.isEmpty)                                     // the tilt alone dropped it
        // A fresh read answers and is delivered: the late one never was.
        query.pitchChanged(to: 50)
        query.read(distance: 300, pitch: 50, style: "explore",
                   report: { labels, _ in reads.reports.append((labels.map { $0.name }, 0, 0)) },
                   corners: { Self.square }, query: { answer in reads.answers.append(answer); return {} })
        reads.answers[1](.success([StreetPlaceStyle.BaseLabel(name: "Fresh", coordinate: Self.spot)]))
        try await settle(reads, until: 1)
        #expect(reads.reports.map { $0.labels } == [["Fresh"]])
    }

    @Test func aFailedReadReportsNoGroundButItsDistance() async throws {
        let query = MapboxBaseMapQuery(), reads = Reads()
        start(query, reads, distance: 250)
        reads.answers[0](.failure(Failure()))
        try await settle(reads, until: 1)
        #expect(reads.reports.count == 1)
        #expect(reads.reports.first?.labels == [])
        #expect(reads.reports.first?.corners == 0)
        #expect(reads.reports.first?.distance == 250)
    }

    @Test func nothingIsReadOutOfReachOrWithNobodyToTell() {
        let query = MapboxBaseMapQuery(), reads = Reads()
        start(query, reads, distance: StreetPlacesViewModel.maxCameraDistance + 1)
        start(query, reads, reporting: false)
        #expect(reads.answers.isEmpty)
        // And going out of reach drops a read that was out.
        start(query, reads)
        start(query, reads, distance: 5_000)
        #expect(reads.answers.count == 1)
        #expect(reads.cancelled == 1)
    }
}
