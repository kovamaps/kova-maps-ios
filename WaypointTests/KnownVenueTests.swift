import CoreLocation
import XCTest
@testable import Waypoint

final class KnownVenueTests: XCTestCase {
    func testAirportIsReadFromMapboxStructureName() {
        let center = CLLocationCoordinate2D(latitude: 28.4148, longitude: -81.3135)
        let venue = KnownVenue.airport(fromStructureName: "MCO Terminal C", center: center)
        XCTAssertEqual(venue?.shortName, "MCO")
        XCTAssertEqual(venue?.kind, .airport)
        XCTAssertTrue(venue?.isAirport ?? false)
        XCTAssertNil(KnownVenue.airport(fromStructureName: "Parking", center: center))
        XCTAssertNil(KnownVenue.airport(fromStructureName: "Terminal 4", center: center))
    }

    func testOnlyAirportsMapboxMapsInsideKeepOurPlanOff() {
        let center = CLLocationCoordinate2D(latitude: 26.0721, longitude: -80.144)
        var fll = KnownVenue(name: "Fort Lauderdale", shortName: "FLL", center: center, radius: 900, kind: .airport)
        XCTAssertTrue(fll.usesMapboxPlan)            // not told either way: as before
        fll.hasMapboxPlan = false
        XCTAssertFalse(fll.usesMapboxPlan)           // listed as OpenStreetMap only: ours draws
        fll.hasMapboxPlan = true
        XCTAssertTrue(fll.usesMapboxPlan)
        var mall = KnownVenue(name: "Mall", shortName: "Mall", center: center, radius: 200, kind: .mall)
        mall.hasMapboxPlan = true
        XCTAssertFalse(mall.usesMapboxPlan)          // only airports have Mapbox plans
    }

    func testSmallestVenueWinsWhereTheyOverlap() {
        let big = KnownVenue(name: "Big", shortName: "Big", center: CLLocationCoordinate2D(latitude: 40.7, longitude: -74), radius: 1_000, kind: .mall)
        let small = KnownVenue(name: "Small", shortName: "Small", center: CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), radius: 100, kind: .station)
        let found = KnownVenue.at(CLLocationCoordinate2D(latitude: 40.7005, longitude: -74), in: [big, small])
        XCTAssertEqual(found?.shortName, "Small")
        XCTAssertNil(KnownVenue.at(CLLocationCoordinate2D(latitude: 41, longitude: -74), in: [big, small]))
    }

    /// Royal Hawaiian Center and International Market Place are 260 m apart on Kalakaua Avenue:
    /// each mall's edge nearest the other (inside its OpenStreetMap outline) is still that mall.
    func testNeighbouringWaikikiMallsEachKeepTheirOwnOutline() {
        let venues = KnownVenue.bundled
        let royalHawaiianEastEnd = CLLocationCoordinate2D(latitude: 21.27765, longitude: -157.82752)
        let marketPlaceWestEdge = CLLocationCoordinate2D(latitude: 21.27869, longitude: -157.82720)
        XCTAssertEqual(KnownVenue.at(royalHawaiianEastEnd, in: venues)?.name, "Royal Hawaiian Center")
        XCTAssertEqual(KnownVenue.at(marketPlaceWestEdge, in: venues)?.name, "International Market Place")
    }

    /// Four centers around one crossroads in Lake Forest, whose circles overlap. Each named place in
    /// their cells that stands on one center's ground belongs to it, wherever the map came from.
    func testLakeForestStoresBelongToTheirOwnCenter() {
        let stores: [(String, String, Double, Double)] = [
            ("The Arbors", "Baskin-Robbins", 33.61855, -117.70374),
            ("The Arbors", "BevMo!", 33.61959, -117.70379),
            ("The Arbors", "Board & Brew", 33.61964, -117.70239),
            ("The Arbors", "Bye Bye Sugar Bakery", 33.61980, -117.70396),
            ("The Arbors", "CBS Boardshop", 33.61975, -117.70390),
            ("The Arbors", "Chipotle", 33.61888, -117.70348),
            ("The Arbors", "Detail Garage", 33.62085, -117.70306),
            ("The Arbors", "Dollar Tree", 33.62040, -117.70245),
            ("The Arbors", "El Pollo Loco", 33.62001, -117.70191),
            ("The Arbors", "El Toro Mailboxes", 33.62072, -117.70287),
            ("The Arbors", "Handel's Homemade Ice Cream", 33.62063, -117.70276),
            ("The Arbors", "Headlines Hair Studio", 33.62032, -117.70450),
            ("The Arbors", "Hydration Room IV and Injection Therapy", 33.61777, -117.70466),
            ("The Arbors", "Jolanda's Cafe & Catering", 33.62090, -117.70311),
            ("The Arbors", "Kingslayer Games & Trading Cards", 33.62081, -117.70300),
            ("The Arbors", "Kowalik Family Chiropractic", 33.61769, -117.70454),
            ("The Arbors", "Laura's House Resale Store", 33.61991, -117.70405),
            ("The Arbors", "Love Scrubs Medical Uniforms", 33.62066, -117.70283),
            ("The Arbors", "Luna Grill", 33.61907, -117.70295),
            ("The Arbors", "Lunar Orthodontics", 33.61766, -117.70472),
            ("The Arbors", "Massage Envy", 33.61945, -117.70361),
            ("The Arbors", "Mobility City", 33.61917, -117.70280),
            ("The Arbors", "Mountainside Dental Group", 33.61773, -117.70449),
            ("The Arbors", "NutriShop", 33.61985, -117.70399),
            ("The Arbors", "OC Carpet & More", 33.62020, -117.70434),
            ("The Arbors", "OC Urgent Care", 33.61813, -117.70424),
            ("The Arbors", "Ono Hawaiian BBQ", 33.61871, -117.70353),
            ("The Arbors", "Paris Baguette", 33.61967, -117.70230),
            ("The Arbors", "Pinoy Pam's Best", 33.62006, -117.70421),
            ("The Arbors", "Planet Fitness", 33.62065, -117.70454),
            ("The Arbors", "Ronaldo's Taco Shop", 33.62112, -117.70336),
            ("The Arbors", "SABA Beauty School", 33.62041, -117.70456),
            ("The Arbors", "Smart & Final Extra!", 33.62102, -117.70401),
            ("The Arbors", "Sport Clips", 33.61861, -117.70364),
            ("The Arbors", "T-Mobile", 33.61887, -117.70370),
            ("The Arbors", "Teriyaki Madness", 33.61865, -117.70356),
            ("The Arbors", "The Bagel Shack", 33.61820, -117.70416),
            ("The Arbors", "The Home Depot", 33.61941, -117.70533),
            ("The Arbors", "The Joint Chiropractic", 33.61912, -117.70289),
            ("The Arbors", "Therapeutic Martial Arts Tae Kwon Do", 33.62095, -117.70315),
            ("The Arbors", "Twin Peaks Barber Shop", 33.62098, -117.70319),
            ("The Arbors", "Twin Peaks Dental", 33.62026, -117.70441),
            ("The Arbors", "Twins Nails & Spa", 33.62079, -117.70295),
            ("The Arbors", "Veggos", 33.62108, -117.70330),
            ("The Arbors", "Visionworks", 33.61924, -117.70273),
            ("The Arbors", "Wagyu Factory", 33.61975, -117.70222),
            ("The Arbors", "Watch-Tech", 33.61859, -117.70368),
            ("The Arbors", "Wells Fargo External ATM", 33.61784, -117.70520),
            ("The Arbors", "Wells Fargo In-branch ATM", 33.61791, -117.70524),
            ("The Arbors", "Zane Pharmacy", 33.61806, -117.70433),
            ("The Orchard", "America's Best Contacts & Eyeglasses", 33.61945, -117.70131),
            ("The Orchard", "Asurion Appliance Repair", 33.61957, -117.70111),
            ("The Orchard", "Banfield Pet Hospital", 33.61898, -117.70017),
            ("The Orchard", "California Fish Grill", 33.61786, -117.70217),
            ("The Orchard", "Carter's", 33.61800, -117.70117),
            ("The Orchard", "Crimson Coward", 33.61758, -117.70147),
            ("The Orchard", "Daiso Japan", 33.61864, -117.70058),
            ("The Orchard", "European Wax Center", 33.61864, -117.70220),
            ("The Orchard", "Firestone Complete Auto Care", 33.61597, -117.70296),
            ("The Orchard", "Five Below", 33.61814, -117.70109),
            ("The Orchard", "GoldUnion", 33.61815, -117.70177),
            ("The Orchard", "Goodwill", 33.61625, -117.70283),
            ("The Orchard", "Goodwill Boutique", 33.61612, -117.70289),
            ("The Orchard", "Hand & Stone Massage and Facial Spa", 33.61740, -117.70161),
            ("The Orchard", "HomeGoods", 33.61837, -117.70083),
            ("The Orchard", "Jamba", 33.61832, -117.70212),
            ("The Orchard", "Kabab Express", 33.61782, -117.70120),
            ("The Orchard", "Lee's Sandwiches", 33.61770, -117.70125),
            ("The Orchard", "Makenna Koffee Company", 33.61832, -117.70275),
            ("The Orchard", "My Kid's Dentist & Orthodontics of Lake Forest", 33.61746, -117.70157),
            ("The Orchard", "OshKosh B'gosh", 33.61794, -117.70121),
            ("The Orchard", "OverCloud Kitchen & Bath", 33.61821, -117.70278),
            ("The Orchard", "PetSmart Pet Grooming Salon", 33.61897, -117.70042),
            ("The Orchard", "Pho Ha Noi", 33.61776, -117.70122),
            ("The Orchard", "Prime Shabu Ramen", 33.61763, -117.70129),
            ("The Orchard", "Red Wing", 33.61951, -117.70122),
            ("The Orchard", "Sky Cigars & Gifts + Smoke", 33.61872, -117.70211),
            ("The Orchard", "Spectrum", 33.61779, -117.70193),
            ("The Orchard", "Staples", 33.61716, -117.70167),
            ("The Orchard", "Symphony 9 School", 33.61751, -117.70155),
            ("The Orchard", "The Finest Nails", 33.61962, -117.70103),
            ("The Orchard", "The Habit Burger Grill", 33.61858, -117.70229),
            ("The Orchard", "Ulta Beauty", 33.61880, -117.70051),
            ("The Orchard", "Yunnan Restaurant", 33.61878, -117.70204),
            ("The Orchard", "uBreakiFix by Asurion", 33.61953, -117.70107),
            ("Lake Forest Marketplace", "Aficionado Cigar Bar", 33.61718, -117.70648),
            ("Lake Forest Marketplace", "Bank of America", 33.61675, -117.70614),
            ("Lake Forest Marketplace", "Bank of America ATM", 33.61666, -117.70608),
            ("Lake Forest Marketplace", "Dunkin'", 33.61723, -117.70546),
            ("Lake Forest Marketplace", "El Toro Dental", 33.61727, -117.70659),
            ("Lake Forest Marketplace", "El Toro Medical Clinic", 33.61724, -117.70655),
            ("Lake Forest Marketplace", "Frank's BBQ & Chinese Cuisine", 33.61658, -117.70632),
            ("Lake Forest Marketplace", "Guitar Center", 33.61821, -117.70683),
            ("Lake Forest Marketplace", "Harbor Freight Tools", 33.61762, -117.70701),
            ("Lake Forest Marketplace", "Island Pacific Seafood Market", 33.61804, -117.70700),
            ("Lake Forest Marketplace", "Krak Boba", 33.61835, -117.70652),
            ("Lake Forest Marketplace", "Lisa Beauty Salon", 33.61839, -117.70660),
            ("Lake Forest Marketplace", "Metro by T-Mobile", 33.61830, -117.70645),
            ("Lake Forest Marketplace", "Oasis Relax Center", 33.61848, -117.70673),
            ("Lake Forest Marketplace", "Payday Money Centers", 33.61740, -117.70549),
            ("Lake Forest Marketplace", "PhilHouse", 33.61789, -117.70698),
            ("Lake Forest Marketplace", "QJ Kitchen Asian Food", 33.61859, -117.70689),
            ("Lake Forest Marketplace", "San Honoré Panaderia", 33.61800, -117.70685),
            ("Lake Forest Marketplace", "Simply Pho", 33.61731, -117.70560),
            ("Lake Forest Marketplace", "T-Shirts Plus", 33.61741, -117.70671),
            ("Lake Forest Marketplace", "The Elevated Post", 33.61827, -117.70651),
            ("Lake Forest Marketplace", "The Village Hookah Lounge", 33.61731, -117.70662),
            ("Lake Forest Marketplace", "Tustin Vapor", 33.61843, -117.70665),
            ("Lake Forest Marketplace", "Twilight Massage", 33.61852, -117.70678),
            ("Bell Tower Plaza", "Baby Nutritional Center", 33.62055, -117.70199),
            ("Bell Tower Plaza", "Bell Tower Barber Shop", 33.62110, -117.70192),
            ("Bell Tower Plaza", "Casa de Empanadas Argentinian Food", 33.62049, -117.70194),
            ("Bell Tower Plaza", "CityDentalCenters", 33.62129, -117.70176),
            ("Bell Tower Plaza", "Denny's", 33.62013, -117.70165),
            ("Bell Tower Plaza", "El Progreso Articulos Para el Hogar", 33.62059, -117.70205),
            ("Bell Tower Plaza", "El Progreso Mexican Restaurant", 33.62064, -117.70211),
            ("Bell Tower Plaza", "Endurance Body Sculpting+", 33.62120, -117.70185),
            ("Bell Tower Plaza", "Express Fix Computers", 33.62113, -117.70186),
            ("Bell Tower Plaza", "Ghost Wolf Tattoo", 33.62105, -117.70210),
            ("Bell Tower Plaza", "Glacier Water", 33.62121, -117.70179),
            ("Bell Tower Plaza", "H&Q Day Spa", 33.62108, -117.70205),
            ("Bell Tower Plaza", "Jim's Shoe Repair", 33.62106, -117.70197),
            ("Bell Tower Plaza", "Johnny's Up In Smoke", 33.62071, -117.70218),
            ("Bell Tower Plaza", "Lake Forest Montessori Preschool", 33.62087, -117.70225),
            ("Bell Tower Plaza", "Omar's Exotic Birds", 33.62053, -117.70114),
            ("Bell Tower Plaza", "Pankaj R. Narkhede, DDS", 33.62094, -117.70211),
            ("Bell Tower Plaza", "Pearl Hair & Nails", 33.62098, -117.70207),
            ("Bell Tower Plaza", "Perlita's Beauty Salon", 33.62132, -117.70171),
            ("Bell Tower Plaza", "Psychic Reader", 33.62117, -117.70194),
            ("Bell Tower Plaza", "Sunny Dumpling House", 33.62076, -117.70220),
            ("Bell Tower Plaza", "Valentina Market & Carniceria", 33.62125, -117.70174),
        ]
        let venues = KnownVenue.bundled
        let centers = ["The Arbors", "The Orchard", "Lake Forest Marketplace", "Bell Tower Plaza"].map { name in venues.first { $0.name == name }! }
        for (center, store, latitude, longitude) in stores {
            let here = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            XCTAssertEqual(KnownVenue.at(here, in: venues)?.name, center, store)
            for from in centers {
                XCTAssertEqual(IndoorZoomGate.venue(at: here, current: from, in: venues)?.name, center, "\(store), coming from \(from.name)")
            }
        }
    }

    /// Warsaw's central station and the mall across the street touch underground: the shops in the station's
    /// northern gallery are nearer the mall's centre, and Multikino in the mall is nearer the station's.
    /// The last station place, Costa, is in its western passage, on neither one's ground.
    func testWarsawsStationShopsAreNotTheMalls() {
        let places: [(String, String, Double, Double)] = [
            ("Warszawa Centralna", "PKP Intercity", 52.22941, 21.00337),
            ("Warszawa Centralna", "top press", 52.22944, 21.00357),
            ("Warszawa Centralna", "Pawłowicz", 52.22947, 21.00369),
            ("Warszawa Centralna", "Fryzurka", 52.22949, 21.00378),
            ("Warszawa Centralna", "Warszawska Garmażerka", 52.22942, 21.00389),
            ("Warszawa Centralna", "U Anny", 52.22946, 21.00408),
            ("Warszawa Centralna", "Nostalgia", 52.22947, 21.00417),
            ("Warszawa Centralna", "Lotto", 52.22937, 21.00322),
            ("Warszawa Centralna", "Teleakces.com", 52.22925, 21.00258),
            ("Warszawa Centralna", "Galeria północna", 52.22956, 21.00438),
            ("Warszawa Centralna", "iSmoking", 52.22963, 21.00454),
            ("Warszawa Centralna", "tanifilm.pl", 52.22976, 21.00516),
            ("Warszawa Centralna", "Costa", 52.22896, 21.00144),
            ("Złote Tarasy", "Rossmann", 52.22955, 21.00310),
            ("Złote Tarasy", "Krakowski kredens", 52.22959, 21.00300),
            ("Złote Tarasy", "So! coffee", 52.22965, 21.00294),
            ("Złote Tarasy", "Max", 52.22943, 21.00257),
            ("Złote Tarasy", "Multikino", 52.22938, 21.00183),
            ("Złote Tarasy", "Empik", 52.22953, 21.00276),
        ]
        let venues = KnownVenue.bundled
        let both = ["Warszawa Centralna", "Złote Tarasy"].map { name in venues.first { $0.name == name }! }
        for (venue, place, latitude, longitude) in places {
            let here = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            XCTAssertEqual(KnownVenue.at(here, in: venues)?.name, venue, place)
            for from in both {
                XCTAssertEqual(IndoorZoomGate.venue(at: here, current: from, in: venues)?.name, venue, "\(place), coming from \(from.name)")
            }
        }
    }

    /// Side by side the nearest centre wins, not the smaller circle, and whichever venue the map came
    /// from. All of these are inside a smaller neighbour's circle too.
    func testNeighboursAreToldApartByTheirCentres() {
        let venues = KnownVenue.bundled
        let places: [(String, String, String, Double, Double)] = [
            ("Melbourne Central", "Starbucks", "QV Melbourne", -37.81002, 144.96361),
            ("Melbourne Central", "Swarovski", "Emporium Melbourne", -37.81117, 144.96334),
            ("Melbourne Central", "Pop Mart", "Emporium Melbourne", -37.81086, 144.96305),
            ("Euralille", "Sephora", "Lille Flandres", 50.63716, 3.07427),
            ("Złote Tarasy", "Empik", "Warszawa Centralna", 52.22953, 21.00276),
            ("Wroclavia", "Rituals", "Wrocław Główny", 51.09699, 17.03485),
        ]
        for (venue, place, neighbour, latitude, longitude) in places {
            let here = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            let from = venues.first { $0.shortName == neighbour }
            XCTAssertNotNil(from, neighbour)
            XCTAssertEqual(KnownVenue.at(here, in: venues)?.shortName, venue, place)
            XCTAssertEqual(IndoorZoomGate.venue(at: here, current: from, in: venues)?.shortName, venue, "\(place), coming from \(neighbour)")
        }
    }

    /// Jewel stands inside Changi's circle: it answers for its own places even where the airport's centre is nearer.
    func testAVenueInsideAnotherAnswersForItself() {
        let venues = KnownVenue.bundled
        let jewel = venues.first { $0.shortName == "Jewel Changi" }!, changi = venues.first { $0.shortName == "SIN" }!
        let between = CLLocationCoordinate2D(latitude: jewel.center.latitude + (changi.center.latitude - jewel.center.latitude) * 0.6,
                                             longitude: jewel.center.longitude + (changi.center.longitude - jewel.center.longitude) * 0.6)
        XCTAssertLessThan(changi.distance(to: between), jewel.distance(to: between))
        XCTAssertEqual(KnownVenue.at(between, in: venues), jewel)
        XCTAssertEqual(KnownVenue.at(changi.center, in: venues), changi)
    }
}
