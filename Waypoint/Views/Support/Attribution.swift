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
/// Open-Meteo's CC BY 4.0 both require visible credit; Apple Weather requires its mark and a link
/// to its legal page.
struct DataSourcesSection: View {
    private struct Source: Identifiable {
        let name: String
        let detail: String
        let url: String
        var id: String { name }
    }

    private let sources = [
        Source(name: "Google Maps", detail: "Places, photos, reviews, transit and bike routes", url: "https://cloud.google.com/maps-platform/terms"),
        Source(name: "© Mapbox", detail: "Map rendering and traffic layer", url: "https://www.mapbox.com/about/maps/"),
        Source(name: "© OpenStreetMap contributors", detail: "Speed limits, lane guidance, speed and toll cameras, traffic signals, transit lines, bus routes, stations and entrances (ODbL)", url: "https://www.openstreetmap.org/copyright"),
        Source(name: "© ESA WorldCover project 2021", detail: "Where trees stand on the 3D map. Contains modified Copernicus Sentinel data (CC BY 4.0)", url: "https://esa-worldcover.org"),
        Source(name: "Meta and World Resources Institute", detail: "Single trees and their heights, from High Resolution Canopy Height Maps (CC BY 4.0)", url: "https://registry.opendata.aws/dataforgood-fb-forests/"),
        Source(name: "Overture Maps Foundation", detail: "Roads, buildings and water the trees keep clear of (ODbL, CDLA)", url: "https://overturemaps.org"),
        Source(name: "Overture Maps Places", detail: "Names of some shops and cafés inside airports and stations (CDLA-Permissive-2.0; Foursquare Open Source Places, Apache-2.0; AllThePlaces, CC0)", url: "https://docs.overturemaps.org/attribution/"),
        Source(name: "NYC Open Data", detail: "New York City speed limits, and speed and red-light camera sites worked out from the city's parking violations and street centerline", url: "https://opendata.cityofnewyork.us"),
        Source(name: "NYC DOT", detail: "New York City traffic cameras and their live pictures", url: "https://webcams.nyctmc.org"),
        Source(name: "Caltrans", detail: "California live traffic cameras", url: "https://cwwp2.dot.ca.gov/documentation/cctv/cctv.htm"),
        Source(name: "City of Austin", detail: "Austin live traffic cameras", url: "https://data.austintexas.gov/d/b4k4-adkb"),
        Source(name: "Kentucky Transportation Cabinet", detail: "Kentucky live traffic cameras (KYTC, TRIMARC)", url: "https://www.arcgis.com/home/item.html?id=54ca2c585b1b4b4dab1e5024f9b9e532"),
        Source(name: "DriveBC", detail: "British Columbia live highway cameras. Contains information licensed under the Open Government Licence – British Columbia", url: "https://www2.gov.bc.ca/gov/content/data/policy-standards/open-data/open-government-licence-bc"),
        Source(name: "Land Transport Authority, Singapore", detail: "Singapore live traffic cameras. Contains information from Traffic Images, read live from data.gov.sg, made available under the terms of the Singapore Open Data Licence version 1.0", url: "https://data.gov.sg/open-data-licence"),
        Source(name: "Fintraffic", detail: "Finland live road cameras. Source: Fintraffic / digitraffic.fi, license CC 4.0 BY. Kova modified the names", url: "https://www.digitraffic.fi/en/road-traffic/"),
        // Enforcement cameras (supabase/imports/cameras_import.py). DDOT's CC BY 4.0 and the
        // Canadian open government licences require this credit; Chicago's terms require the notice.
        Source(name: "District of Columbia, DDOT", detail: "Washington DC speed, red-light and stop-sign cameras, from Open Data DC (CC BY 4.0)", url: "https://creativecommons.org/licenses/by/4.0/"),
        Source(name: "City of Chicago", detail: "Chicago speed and red-light cameras. Data modified for use from its original source, www.cityofchicago.org; the City makes no claims as to its content, accuracy, timeliness or completeness", url: "https://www.chicago.gov/city/en/narr/foia/data_disclaimer.html"),
        Source(name: "City of Seattle, SDOT", detail: "Seattle red-light, school-zone, speed and transit-lane cameras", url: "https://data.seattle.gov"),
        Source(name: "City of Toronto", detail: "Toronto red-light cameras and live traffic cameras. Contains information licensed under the Open Government Licence – Toronto", url: "https://open.toronto.ca/open-data-licence/"),
        Source(name: "City of Ottawa", detail: "Ottawa red-light cameras. Contains information licensed under the Open Government Licence – City of Ottawa", url: "https://ottawa.ca/en/city-hall/get-know-your-city/open-data#open-data-licence-version-2-0"),
        Source(name: "York Region", detail: "York Region red-light cameras and live traffic cameras. Contains public sector information made available under The Regional Municipality of York's Open Data Licence", url: "https://insights-york.opendata.arcgis.com"),
        Source(name: "Region of Peel", detail: "Brampton and Mississauga red-light cameras. Contains information licensed under the Open Data Licence for The Regional Municipality of Peel", url: "https://data.peelregion.ca"),
        Source(name: "City of Edmonton", detail: "Edmonton intersection safety cameras. Contains information licensed under the Open Government Licence – Edmonton", url: "https://data.edmonton.ca/stories/s/City-of-Edmonton-Open-Data-Terms-of-Use/msh8-if28/"),
        Source(name: "City of Calgary", detail: "Calgary intersection safety cameras and live traffic cameras. Contains information licensed under the Open Government Licence – City of Calgary", url: "https://data.calgary.ca/stories/s/Open-Calgary-Terms-of-Use/u45n-7awa"),
        Source(name: "ACT Government", detail: "Canberra speed and red-light cameras, from dataACT (CC BY 4.0)", url: "https://www.data.act.gov.au"),
        Source(name: "Gouvernement du Québec", detail: "Québec's fixed speed and red-light cameras, from Données Québec (CC BY 4.0)", url: "https://www.donneesquebec.ca/licence/"),
        Source(name: "City of Baltimore", detail: "Baltimore speed and red-light cameras, from Open Baltimore", url: "https://data.baltimorecity.gov"),
        Source(name: "Arlington County, Virginia", detail: "Arlington speed and red-light cameras, from Arlington's open data", url: "https://data.arlingtonva.us"),
        Source(name: "City of Tacoma", detail: "Tacoma speed and red-light cameras, from Tacoma Open Data", url: "https://data.tacoma.gov"),
        Source(name: "Transport for NSW", detail: "New South Wales fixed speed cameras (CC BY 4.0)", url: "https://opendata.transport.nsw.gov.au"),
        Source(name: "Transport Department, Hong Kong", detail: "Hong Kong red-light cameras, from DATA.GOV.HK", url: "https://data.gov.hk/en/terms-and-conditions"),
        Source(name: "National Police Agency, Taiwan", detail: "Taiwan speed cameras, under the Open Government Data License, version 1.0", url: "https://data.gov.tw/license"),
        Source(name: "Korean National Police Agency", detail: "South Korea's speed and red-light cameras, from the Public Data Portal (data.go.kr)", url: "https://www.data.go.kr/data/15028200/standard.do"),
        Source(name: "State DOT work zone feeds", detail: "Roadworks and closures (WZDx)", url: "https://www.transportation.gov/av/data/wzdx"),
        Source(name: "MTA", detail: "New York subway, bus, LIRR and Metro-North lines, stations and entrances, and live arrivals", url: "https://new.mta.info/developers"),
        Source(name: "PATH and NYC Ferry", detail: "Their lines and stops, from their public timetables", url: "https://www.ferry.nyc/developer-tools/"),
        Source(name: "Apple Weather", detail: "Weather conditions", url: "https://weatherkit.apple.com/legal-attribution.html"),
        Source(name: "Open-Meteo", detail: "Backup weather and air quality (CC BY 4.0)", url: "https://open-meteo.com"),
    ]

    var body: some View {
        Section {
            ForEach(sources) { source in
                if let url = URL(string: source.url) {
                    Link(destination: url) {
                        // Plain label colours, as Settings' own links to the web have: the tint
                        // on a dark row read as faint teal. The arrow says it leaves the app.
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.name).font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                // `Color.secondary`, not `.secondary`: inside a Link the latter
                                // dims the link tint rather than the label colour.
                                Text(source.detail).font(.caption).foregroundStyle(Color.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .tint(.settingsAction)
                }
            }
        } header: {
            Text("Data Sources")
        }
    }
}
