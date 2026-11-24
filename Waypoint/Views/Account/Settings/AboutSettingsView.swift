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
                Text("Each link opens the project and its full licence text.")
            }
        }
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }
}
