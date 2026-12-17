import SwiftUI

/// Version and build, the data the map is made from, the open-source code inside the app, the
/// legal pages, and ways to reach Kova or rate the app.
struct AboutSettingsView: View {
    var isSignedIn = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                LabeledContent("Version", value: AppVersion.current.version)
                    .accessibilityIdentifier("aboutVersion")
                LabeledContent("Build", value: AppVersion.current.build)
                    .accessibilityIdentifier("aboutBuild")
            }

            Section {
                // Only where the App Store has a page to rate: not in TestFlight or a dev build.
                if Self.canRate {
                    Button {
                        openURL(Self.writeReviewURL)
                    } label: {
                        Label("Rate Kova Maps", systemImage: "star")
                    }
                    .tint(.settingsAction)
                }
                NavigationLink {
                    FeedbackForm(isSignedIn: isSignedIn)
                } label: {
                    Label("Contact Support", systemImage: "envelope")
                }
                Link(destination: Self.websiteURL) {
                    Label("kovamaps.com", systemImage: "safari")
                }
                .tint(.settingsAction)
            } header: {
                Text("Support")
            } footer: {
                Text(isSignedIn
                     ? "Contact Support opens the feedback form. Replies go to your account's email."
                     : "Contact Support opens the feedback form; leave an email there if you'd like a reply.")
            }

            Section("Legal") {
                Link(destination: ProfileSheet.privacyPolicyURL) { Label("Privacy Policy", systemImage: "hand.raised") }
                    .tint(.settingsAction)
                Link(destination: ProfileSheet.termsURL) { Label("Terms of Use", systemImage: "doc.text") }
                    .tint(.settingsAction)
                NavigationLink { AcknowledgementsView() } label: {
                    Label("Acknowledgements", systemImage: "books.vertical")
                }
            }

            DataSourcesSection()
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Kova Maps' App Store id, from App Store Connect.
    static let appStoreID = "6827830148"
    static let writeReviewURL = URL(string: "https://apps.apple.com/app/id\(appStoreID)?action=write-review")!
    static let websiteURL = URL(string: "https://kovamaps.com")!
    static var canRate: Bool { ClientCheckIn.channel == "production" }
}

/// The open-source and SDK code the app is built with, and the licence each comes under.
struct AcknowledgementsView: View {
    struct Package: Identifiable {
        let name: String
        let license: String
        let url: String
        var id: String { name }
    }

    static let packages: [Package] = [
        Package(name: "Mapbox Maps SDK for iOS", license: "Mapbox Terms of Service", url: "https://github.com/mapbox/mapbox-maps-ios"),
        Package(name: "Mapbox Common and Core Maps", license: "Mapbox Terms of Service", url: "https://www.mapbox.com/legal/tos"),
        Package(name: "Turf for Swift", license: "ISC License", url: "https://github.com/mapbox/turf-swift"),
        Package(name: "Supabase Swift", license: "MIT License", url: "https://github.com/supabase/supabase-swift"),
        Package(name: "Google Sign-In for iOS", license: "Apache License 2.0", url: "https://github.com/google/GoogleSignIn-iOS"),
        Package(name: "AppAuth for iOS", license: "Apache License 2.0", url: "https://github.com/openid/AppAuth-iOS"),
        Package(name: "GTMAppAuth", license: "Apache License 2.0", url: "https://github.com/google/GTMAppAuth"),
        Package(name: "GTM Session Fetcher", license: "Apache License 2.0", url: "https://github.com/google/gtm-session-fetcher"),
        Package(name: "Swift Crypto", license: "Apache License 2.0", url: "https://github.com/apple/swift-crypto"),
        Package(name: "Swift ASN.1", license: "Apache License 2.0", url: "https://github.com/apple/swift-asn1"),
        Package(name: "Swift HTTP Types", license: "Apache License 2.0", url: "https://github.com/apple/swift-http-types"),
        Package(name: "Swift Clocks", license: "MIT License", url: "https://github.com/pointfreeco/swift-clocks"),
        Package(name: "Swift Concurrency Extras", license: "MIT License", url: "https://github.com/pointfreeco/swift-concurrency-extras"),
        Package(name: "Swift Issue Reporting", license: "MIT License", url: "https://github.com/pointfreeco/swift-issue-reporting"),
        Package(name: "XCTest Dynamic Overlay", license: "MIT License", url: "https://github.com/pointfreeco/xctest-dynamic-overlay"),
    ]

    var body: some View {
        List {
            Section {
                ForEach(Self.packages) { package in
                    if let url = URL(string: package.url) {
                        Link(destination: url) {
                            // Label colours, not the link tint; see `DataSourcesSection`.
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(package.name).font(.subheadline.weight(.medium)).foregroundStyle(Color.primary)
                                    Text(package.license).font(.caption).foregroundStyle(Color.secondary)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "arrow.up.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            } footer: {
                Text("Each link opens the project and its full license text.")
            }

            Section {
                ForEach(DataLicence.all) { licence in
                    NavigationLink {
                        DataLicenceView(licence: licence)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(licence.name).font(.subheadline.weight(.medium))
                            Text(licence.licence).font(.caption).foregroundStyle(Color.secondary)
                        }
                    }
                    .accessibilityIdentifier("dataLicence-\(licence.id)")
                }
            } header: {
                Text("Map Data Licences")
            } footer: {
                Text("Indoor maps of airports, malls and stations, and the offline NYC places in Search, are built from these sources. Each row holds the credit and the full licence text the data comes under.")
            }
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A data source bundled into the app, with the notice and licence text its terms ask to go with
/// it. Apache-2.0 (Foursquare Open Source Places, through Overture) and CDLA-Permissive-2.0
/// (Overture) both ask for a copy of the licence alongside the data, so the full text ships in
/// `Resources/Licences` rather than as a link only.
struct DataLicence: Identifiable, Equatable {
    let id: String
    let name: String
    let licence: String
    let notice: String
    /// A text file in `Resources/Licences`, or nil when a link is the licence's own requirement.
    let textFile: String?
    let url: String
    /// A bundled derivative database the licence asks to be offered, shared from the detail screen.
    var database: String? = nil

    static let all: [DataLicence] = [
        DataLicence(id: "osm", name: "OpenStreetMap", licence: "Open Database License (ODbL) 1.0",
                    // ODbL 4.3 asks for the notice; 4.6 asks that a derivative database used in public be offered
                    // too, so the places index can be shared straight from this screen.
                    notice: String(localized: "Floor plans, rooms, gates, stores and their floors, and the offline NYC places in Search: © OpenStreetMap contributors. The data is available under the Open Database License. The bundled indoor files and NYCPlaces.sqlite (the offline index of New York City places, with names, categories, opening hours, phone numbers, websites and wheelchair access) are derivative databases of OpenStreetMap, offered under the same licence. Use Share NYCPlaces.sqlite below to get a copy of the places database as a SQLite file."),
                    textFile: nil, url: "https://www.openstreetmap.org/copyright", database: "NYCPlaces.sqlite"),
        DataLicence(id: "foursquare", name: "Foursquare Open Source Places (via Overture Maps)", licence: "Apache License 2.0",
                    notice: "Some store and café names inside venues come from Foursquare Open Source Places, distributed by the Overture Maps Foundation. Copyright 2024 Foursquare Labs, Inc. All rights reserved. Overture transformed the data to its schema. Kova filtered NYC listings, normalized categories and contacts, and combined records with OpenStreetMap. Licensed under the Apache License, Version 2.0 (below). The names were matched to OpenStreetMap rooms, and a room with no kind was given a shop or food kind from the place's category; the names themselves are unchanged.",
                    textFile: "Apache-2.0", url: "https://docs.overturemaps.org/attribution/"),
        DataLicence(id: "foursquare-notice", name: "Foursquare OS Places", licence: "NOTICE",
                    notice: "Foursquare’s notice for the original dataset.",
                    textFile: "Foursquare-NOTICE", url: "https://opensource.foursquare.com/"),
        DataLicence(id: "overture", name: "Overture Maps Places", licence: "CDLA-Permissive-2.0",
                    notice: "Offline NYC listings, contact details and some store and café names inside venues come from Overture Maps Places (© Overture Maps Foundation, with data from Meta, Microsoft and others), under the Community Data License Agreement – Permissive, Version 2.0 (below).",
                    textFile: "CDLA-Permissive-2.0", url: "https://docs.overturemaps.org/attribution/"),
        DataLicence(id: "alltheplaces", name: "AllThePlaces (via Overture Maps)", licence: "CC0 1.0",
                    notice: "Some listings come from AllThePlaces, dedicated to the public domain under CC0 1.0. No credit is required; it is given anyway.",
                    textFile: nil, url: "https://www.alltheplaces.xyz"),
    ]

    /// The bundled derivative database's file, or nil when the source has none or it is missing.
    var databaseURL: URL? {
        guard let database else { return nil }
        let file = database as NSString
        return Bundle.main.url(forResource: file.deletingPathExtension, withExtension: file.pathExtension)
    }

    /// The bundled licence text, or nil when the file is missing or the source has none.
    var text: String? {
        guard let textFile, let url = Bundle.main.url(forResource: textFile, withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

/// One data source's notice and its full licence text.
struct DataLicenceView: View {
    let licence: DataLicence

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(licence.notice).font(.body)
                if let url = URL(string: licence.url) {
                    Link(licence.url, destination: url).font(.footnote)
                }
                if let database = licence.databaseURL {
                    ShareLink(item: database) {
                        Label(String(localized: "Share \(database.lastPathComponent)"), systemImage: "square.and.arrow.up")
                    }
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("dataLicenceDatabase")
                }
                if let text = licence.text {
                    Divider()
                    Text(text)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("dataLicenceText")
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(licence.licence)
        .navigationBarTitleDisplayMode(.inline)
    }
}
