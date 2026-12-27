import SwiftUI

struct NYCPlaceRows: View {
    let places: [NYCPlace]
    let select: (NYCPlace) -> Void

    var body: some View {
        if !places.isEmpty {
            Text("NYC Open Data · MTA · Wikidata").font(.caption)
            Link("Overture Maps · Foursquare OS Places",
                 destination: URL(string: "https://docs.overturemaps.org/attribution/")!)
                .font(.caption)
            Link("Offline NYC · © OpenStreetMap contributors (ODbL)",
                 destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                .font(.caption)
            ForEach(places) { place in
                Button { select(place) } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(place.name).font(.headline)
                        Text(place.subtitle).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}
