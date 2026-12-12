import CoreLocation
import SwiftUI

/// A single, in-memory decision after ending a drive. Keep the fix from the car,
/// never a later phone location taken while walking through the terminal.
struct AirportArrival: Identifiable {
    let id = UUID()
    let airport: KnownVenue
    let destination: CLLocationCoordinate2D
    let fix: CLLocation?
    let session: Int
    private let capturedAt: Date

    init?(destination: CLLocationCoordinate2D, fix: CLLocation?, session: Int, venues: [KnownVenue],
          capturedAt: Date = Date()) {
        guard CLLocationCoordinate2DIsValid(destination),
              let airport = KnownVenue.at(destination, in: venues), airport.isAirport else { return nil }
        self.airport = airport
        self.destination = destination
        self.session = session
        self.capturedAt = capturedAt
        if let fix, CLLocationCoordinate2DIsValid(fix.coordinate),
           (0...100).contains(fix.horizontalAccuracy), (-5..<300).contains(capturedAt.timeIntervalSince(fix.timestamp)),
           KnownVenue.at(fix.coordinate, in: [airport]) != nil {
            self.fix = fix
        } else {
            self.fix = nil
        }
    }

    @MainActor
    func saveParking(in store: ParkedCarStore) -> Bool {
        // Evaluate GPS age at arrival. The account and parking preference are checked at the tap.
        store.tripEnded(mode: .automobile, at: fix, startedUnder: session, now: capturedAt)
    }

    func gates(in places: [IndoorPOI]) -> [IndoorPOI] {
        places.filter { $0.category == .gate && KnownVenue.at($0.coordinate, in: [airport]) != nil }
    }
}

struct AirportArrivalView: View {
    let arrival: AirportArrival
    let places: [IndoorPOI]
    let onBrowse: () -> Void
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var result: String?

    var body: some View {
        if let result {
            IndoorDirectoryView(venueName: "\(arrival.airport.shortName) gates",
                                pois: arrival.gates(in: places), arrivalNote: result, onSelect: onSelect)
        } else {
            NavigationStack {
                List {
                    Section {
                        Label(arrival.airport.name, systemImage: "airplane.departure")
                            .font(.headline)
                        Text("Find your gate on the terminal map. Check airport screens for your gate assignment.")
                    }
                    Section {
                        if ParkedCarStore.remembersParking() {
                            Button {
                                let saved = arrival.saveParking(in: .shared)
                                proceed(saved ? "Car saved. Find Parked Car in Search for your return."
                                        : "Couldn’t save the car at this location. Parking is unchanged.")
                            } label: {
                                Label("I parked here", systemImage: "parkingsign.circle")
                            }
                        }
                        Button {
                            proceed("Parking unchanged.")
                        } label: {
                            Label(ParkedCarStore.remembersParking() ? "Dropped off · Find a gate" : "Find a gate",
                                  systemImage: "person.walk")
                        }
                    } footer: {
                        Text(ParkedCarStore.remembersParking()
                             ? "Parking here replaces any previous car pin. Drop-off leaves it unchanged."
                             : "Remember Where I Park is off. You can still browse gates.")
                    }
                }
                .navigationTitle("At \(arrival.airport.shortName)")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            }
            .presentationDetents([.large])
        }
    }

    private func proceed(_ note: String) {
        result = note
        onBrowse()
    }
}
