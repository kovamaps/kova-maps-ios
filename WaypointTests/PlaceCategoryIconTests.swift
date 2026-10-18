import SwiftUI
import Testing
@testable import Waypoint

struct PlaceCategoryIconTests {
    @Test func homeAndWorkGetTheirOwnGlyphs() {
        #expect(PlaceCategoryIcon.icon(for: "Home").symbol == "house.fill")
        #expect(PlaceCategoryIcon.icon(for: "Work").symbol == "briefcase.fill")
    }

    @Test func aStoreNamedAfterHomeIsNotYourHouse() {
        // The whole reason the label rules match the full title.
        #expect(PlaceCategoryIcon.icon(for: "Home Depot").symbol != "house.fill")
        #expect(PlaceCategoryIcon.icon(for: "Workshop Coffee").symbol != "briefcase.fill")
    }

    @Test func schoolAcronymsResolve() {
        #expect(PlaceCategoryIcon.icon(for: "CCNY").symbol == "graduationcap.fill")
        #expect(PlaceCategoryIcon.icon(for: "NYU Bookstore").symbol == "graduationcap.fill")
        #expect(PlaceCategoryIcon.icon(for: "City College of New York").symbol == "graduationcap.fill")
    }

    @Test func anUnmatchedAddressGetsApplesPinNotAGreyDisc() {
        let icon = PlaceCategoryIcon.icon(for: "77 Varet St")
        #expect(icon.symbol == "mappin")
        #expect(icon.color != .gray)
    }

    @Test func existingCategoriesStillMatch() {
        #expect(PlaceCategoryIcon.icon(for: "Target").symbol == "cart.fill")
        #expect(PlaceCategoryIcon.icon(for: "Starbucks Reserve").symbol == "cup.and.saucer.fill")
    }
}
