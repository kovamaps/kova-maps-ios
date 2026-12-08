import SwiftUI

/// The "Google Maps" text attribution Google requires wherever Places content (ratings, photos,
/// reviews, hours) appears on a screen that isn't a Google map. Google's text-attribution rules
/// ask for this exact, untranslated wording in a neutral gray (#5E5E5E light, white dark) at
/// 12–16pt; the system font stands in for Roboto, which the app doesn't bundle.
struct GoogleMapsAttribution: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(verbatim: "Google Maps")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(colorScheme == .dark ? Color.white : Color(red: 0x5E / 255, green: 0x5E / 255, blue: 0x5E / 255))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Place information from Google Maps")
            .accessibilityIdentifier("googleMapsAttribution")
    }
}

/// Credits for every outside data source, shown in Profile → About. OpenStreetMap's ODbL and
/// the CC BY 4.0 of Open-Meteo and DC's DDOT camera feed require visible credit (CC BY also asks
/// for a link to the licence and a note of changes); Apple Weather requires its mark and a link
/// to its legal page.
struct DataSourcesSection: View {
    private struct Source: Identifiable {
        let name: String
        let detail: String
        let url: String?
        /// The licence's name and link, where the licence asks for one.
        var license: (name: String, url: String)? = nil
        var id: String { name }
    }

    private let sources = [
        Source(name: "Google Maps", detail: "Places, photos, reviews, transit and bike routes", url: "https://cloud.google.com/maps-platform/terms"),
        Source(name: "© Mapbox", detail: "Map rendering and traffic layer", url: "https://www.mapbox.com/about/maps/"),
        Source(name: "© OpenStreetMap contributors", detail: "Speed limits, lane guidance, speed and toll cameras, traffic signals, and the positions of cameras that Philadelphia, Tampa and Miami Beach list by intersection (ODbL)", url: "https://www.openstreetmap.org/copyright"),
        Source(name: "District of Columbia, DDOT", detail: "Washington DC speed, red-light and stop-sign cameras, from the Automated Safety Cameras feed. Filtered to cameras issuing tickets at fixed sites, and converted to the app's format", url: "https://maps2.dcgis.dc.gov/dcgis/rest/services/DCGIS_DATA/Public_Safety_WebMercator/MapServer/47", license: ("CC BY 4.0", "https://creativecommons.org/licenses/by/4.0/")),
        Source(name: "City and state camera lists", detail: "Speed and red-light camera locations published by Chicago, Seattle, Baltimore, Arlington VA, New Orleans, Boulder, Lakeland and Osceola County FL, Delaware DOT, the Philadelphia Parking Authority, Tampa and Miami Beach", url: nil),
        Source(name: "© ESA WorldCover project 2021", detail: "Where trees stand on the 3D map. Contains modified Copernicus Sentinel data (CC BY 4.0)", url: "https://esa-worldcover.org"),
        Source(name: "Meta and World Resources Institute", detail: "Single trees and their heights, from High Resolution Canopy Height Maps (CC BY 4.0)", url: "https://registry.opendata.aws/dataforgood-fb-forests/"),
        Source(name: "Overture Maps Foundation", detail: "Roads, buildings and water the trees keep clear of (ODbL, CDLA)", url: "https://overturemaps.org"),
        Source(name: "Overture Maps Places", detail: "Names of some shops and cafés inside airports and stations (CDLA-Permissive-2.0; Foursquare Open Source Places, Apache-2.0; AllThePlaces, CC0)", url: "https://docs.overturemaps.org/attribution/"),
        Source(name: "NYC Open Data", detail: "New York City speed limits", url: "https://opendata.cityofnewyork.us"),
        Source(name: "NYC DOT", detail: "New York City traffic cameras and their live pictures", url: "https://webcams.nyctmc.org"),
        Source(name: "State DOT work zone feeds", detail: "Roadworks and closures (WZDx)", url: "https://www.transportation.gov/av/data/wzdx"),
        Source(name: "MTA", detail: "New York City subway and bus data and live arrivals", url: "https://new.mta.info/developers"),
        Source(name: "Apple Weather", detail: "Weather conditions", url: "https://weatherkit.apple.com/legal-attribution.html"),
        Source(name: "Open-Meteo", detail: "Backup weather and air quality (CC BY 4.0)", url: "https://open-meteo.com"),
    ]

    var body: some View {
        Section {
            ForEach(sources) { source in
                row(source)
                if let license = source.license, let url = URL(string: license.url) {
                    Link(destination: url) {
                        HStack {
                            Text("\(source.name) data: \(license.name)").font(.caption)
                                .foregroundStyle(Color.secondary)
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("\(source.name) licence, \(license.name)")
                }
            }
        } header: {
            Text("Data Sources")
        }
    }

    /// A source's row: a link out when it has a page, plain text when it does not.
    @ViewBuilder
    private func row(_ source: Source) -> some View {
        let label = VStack(alignment: .leading, spacing: 2) {
            Text(source.name).font(.subheadline.weight(.medium))
                .foregroundStyle(Color.primary)
            // `Color.secondary`, not `.secondary`: inside a Link the latter
            // dims the link tint rather than the label colour.
            Text(source.detail).font(.caption).foregroundStyle(Color.secondary)
        }
        if let url = source.url.flatMap(URL.init(string:)) {
            Link(destination: url) {
                // Plain label colours, as Settings' own links to the web have: the tint
                // on a dark row read as faint teal. The arrow says it leaves the app.
                HStack(alignment: .firstTextBaseline) {
                    label
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                }
            }
        } else {
            label.accessibilityElement(children: .combine)
        }
    }
}
