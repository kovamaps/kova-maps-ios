import XCTest
@testable import Waypoint

/// The map data licences screen: Apache-2.0 and CDLA-Permissive-2.0 ask for their full text to go
/// with the data, so both must ship in the app bundle and load.
final class DataLicenceTests: XCTestCase {
    func testBundledLicenceTextsLoad() throws {
        let foursquare = try XCTUnwrap(DataLicence.all.first { $0.id == "foursquare" })
        let apache = try XCTUnwrap(foursquare.text, "Apache-2.0.txt is missing from the bundle")
        XCTAssertTrue(apache.contains("Apache License"))
        XCTAssertTrue(apache.contains("Version 2.0, January 2004"))
        XCTAssertTrue(apache.contains("END OF TERMS AND CONDITIONS"))

        let overture = try XCTUnwrap(DataLicence.all.first { $0.id == "overture" })
        let cdla = try XCTUnwrap(overture.text, "CDLA-Permissive-2.0.txt is missing from the bundle")
        XCTAssertTrue(cdla.contains("Community Data License Agreement - Permissive - Version 2.0"))
    }

    func testEverySourceWithAFileHasItsText() {
        for licence in DataLicence.all where licence.textFile != nil {
            XCTAssertNotNil(licence.text, "\(licence.id) names a licence file that isn't bundled")
        }
        XCTAssertEqual(Set(DataLicence.all.map(\.id)).count, DataLicence.all.count)
    }

    /// ODbL 4.3 and 4.6: the offline places index is named as a derivative database and offered.
    func testOfflinePlacesDatabaseIsNamedAndOffered() throws {
        let osm = try XCTUnwrap(DataLicence.all.first { $0.id == "osm" })
        XCTAssertTrue(osm.notice.contains("NYCPlaces.sqlite"))
        let url = try XCTUnwrap(osm.databaseURL, "NYCPlaces.sqlite is missing from the bundle")
        XCTAssertEqual(url.lastPathComponent, "NYCPlaces.sqlite")
        XCTAssertNil(DataLicence.all.first { $0.id == "foursquare" }?.databaseURL)

        // The Spanish notice must carry the same key, or Spanish readers see the English text.
        let es = try XCTUnwrap(Bundle.main.path(forResource: "es", ofType: "lproj").flatMap(Bundle.init(path:)))
        let spanish = es.localizedString(forKey: osm.notice, value: "missing", table: nil)
        XCTAssertNotEqual(spanish, "missing")
        XCTAssertTrue(spanish.contains("NYCPlaces.sqlite"))
    }
}
