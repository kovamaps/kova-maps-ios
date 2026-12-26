import CoreLocation
import SwiftUI

/// A parking decision after ending a drive. Keep the fix from the car,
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
              let airport = KnownVenue.airport(near: destination, reach: 0, in: venues) else { return nil }
        self.airport = airport
        self.destination = destination
        self.session = session
        self.capturedAt = capturedAt
        if let fix, CLLocationCoordinate2DIsValid(fix.coordinate),
           (0...100).contains(fix.horizontalAccuracy), (-5..<300).contains(capturedAt.timeIntervalSince(fix.timestamp)),
           KnownVenue.airport(near: fix.coordinate, reach: 2_000, in: [airport]) != nil {
            self.fix = fix
        } else {
            self.fix = nil
        }
    }

    /// The parking lot may be outside the terminal footprint. Only validated fixes
    /// become tentative pins, and the confirmed pin stays intact until the choice.
    var tentativePin: ParkedCar? {
        fix.map { ParkedCar(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude, parkedAt: capturedAt) }
    }

    /// AccountSession is process-local. Restore only from the current scope's key,
    /// checking the original fix against its capture time again.
    struct Pending: Codable {
        let destination: ActiveTripStore.SavedTrip.Point
        let capturedAt: Date
        let coordinate: ActiveTripStore.SavedTrip.Point?
        let accuracy: Double?
        let timestamp: Date?

        init(_ arrival: AirportArrival) {
            destination = .init(arrival.destination)
            capturedAt = arrival.capturedAt
            coordinate = arrival.fix.map { .init($0.coordinate) }
            accuracy = arrival.fix?.horizontalAccuracy
            timestamp = arrival.fix?.timestamp
        }

        @MainActor
        func restore() -> AirportArrival? {
            var fix: CLLocation?
            if let coordinate, let accuracy, let timestamp {
                fix = CLLocation(coordinate: coordinate.coordinate, altitude: 0, horizontalAccuracy: accuracy,
                                 verticalAccuracy: -1, timestamp: timestamp)
            }
            return AirportArrival(destination: destination.coordinate, fix: fix, session: AccountSession.generation,
                                  venues: VenueDirectory.shared.venues, capturedAt: capturedAt)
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
    let indoor: IndoorViewModel
    let parking: ParkedCarStore
    /// The plan the map draws there, whose floors the gates go by.
    var mapPlan: MapboxIndoorViewModel? = nil
    @AppStorage(ParkedCarStore.rememberParkingKey) private var remembersParking = true
    let onBrowse: () -> Void
    let onSelect: (IndoorPOI) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var result: String?

    var body: some View {
        if let result {
            let directory = indoor.directoryPOIs
            let countsFromZero = IndoorDirectoryView.countsFromZero(in: directory, settled: indoor.directoryCountsFromZero)
            IndoorDirectoryView(venueName: "\(arrival.airport.shortName) gates",
                                pois: arrival.gates(in: directory),
                                countsFromZeroSettled: countsFromZero,
                                arrivalNote: result, isLoading: indoor.isLoadingDirectory,
                                mapPlan: indoor.drawsOwnFloorPlan ? nil : mapPlan,
                                onSelect: onSelect)
        } else {
            NavigationStack {
                List {
                    Section {
                        Label(arrival.airport.name, systemImage: "airplane.departure")
                            .font(.headline)
                        Text("Find your gate on the terminal map. Check airport screens for your gate assignment.")
                    }
                    Section {
                        if remembersParking, arrival.fix != nil {
                            Button {
                                let saved = parking.resolve(arrival, parked: true)
                                proceed(saved ? "Car saved. Find Parked Car in Search for your return."
                                        : "Couldn’t save the car at this location. Parking is unchanged.")
                            } label: {
                                Label("I parked here", systemImage: "parkingsign.circle")
                            }
                        }
                        Button {
                            parking.resolve(arrival, parked: false)
                            proceed("Parking unchanged.")
                        } label: {
                            Label(remembersParking && arrival.fix != nil ? "Dropped off · Find a gate" : "Find a gate",
                                  systemImage: "person.walk")
                        }
                    } footer: {
                        if !remembersParking {
                            Text("Remember Where I Park is off. You can still browse gates.")
                        } else if arrival.fix == nil {
                            Text("No reliable parking location was available. Parking is unchanged.")
                        } else {
                            Text("Parking here replaces any previous car pin. Drop-off leaves it unchanged.")
                        }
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
