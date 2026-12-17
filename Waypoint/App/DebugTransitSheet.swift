#if DEBUG
import Foundation

/// `-WaypointDebugTransitSheet subway|bus` opens the transit itinerary sheet on a recorded Google
/// Routes response, so the sheet can be screenshotted on a simulator without spending a Google
/// call. The responses go through `GoogleTransitService.routeOptions(fromResponse:)`, the same
/// decoding a live answer takes; the times are moved to "now" so the departure reads as upcoming.
/// The MTA's live feeds still load as they would on a real trip.
enum DebugTransitSheet {
    struct Fixture {
        let route: RouteOption
        let destinationName: String
    }

    static var launch: Fixture? {
        guard let name = UserDefaults.standard.string(forKey: "WaypointDebugTransitSheet") else { return nil }
        return fixture(named: name, now: Date())
    }

    static func fixture(named name: String, now: Date) -> Fixture? {
        let template: String
        let destination: String
        switch name {
        case "subway":
            template = subway
            destination = "Atlantic Av–Barclays Ctr"
        case "bus":
            template = bus
            destination = "Barclays Center"
        default:
            return nil
        }
        // Times are written as minutes after now: {T+6} is six minutes from launch.
        var json = template
        let formatter = ISO8601DateFormatter()
        while let open = json.range(of: "{T+"), let close = json.range(of: "}", range: open.upperBound..<json.endIndex) {
            let minutes = Double(json[open.upperBound..<close.lowerBound]) ?? 0
            json.replaceSubrange(open.lowerBound..<close.upperBound,
                                 with: formatter.string(from: now.addingTimeInterval(minutes * 60)))
        }
        guard let route = try? GoogleTransitService.routeOptions(fromResponse: Data(json.utf8)).first else {
            return nil
        }
        return Fixture(route: route, destinationName: destination)
    }

    /// Times Sq-42 St to Atlantic Av-Barclays Ctr on the 2. Walks come one step per instruction,
    /// as Google sends them.
    private static let subway = """
    {"routes":[{"duration":"1920s","distanceMeters":9650,
      "travelAdvisory":{"transitFare":{"currencyCode":"USD","units":"2","nanos":900000000}},
      "legs":[{"steps":[
        {"travelMode":"WALK","staticDuration":"95s"},
        {"travelMode":"WALK","staticDuration":"70s"},
        {"travelMode":"WALK","staticDuration":"20s"},
        {"travelMode":"TRANSIT","staticDuration":"1260s","transitDetails":{
          "headsign":"Flatbush Av-Brooklyn College","stopCount":11,
          "stopDetails":{
            "departureStop":{"name":"Times Sq-42 St","location":{"latLng":{"latitude":40.75529,"longitude":-73.987495}}},
            "departureTime":"{T+6}",
            "arrivalStop":{"name":"Atlantic Av-Barclays Ctr","location":{"latLng":{"latitude":40.684359,"longitude":-73.977666}}},
            "arrivalTime":"{T+27}"},
          "transitLine":{"name":"7 Avenue Express","nameShort":"2","color":"#ee352e",
            "agencies":[{"name":"MTA New York City Transit"}],
            "vehicle":{"type":"SUBWAY","name":{"text":"Subway"}}}}},
        {"travelMode":"WALK","staticDuration":"110s"},
        {"travelMode":"WALK","staticDuration":"200s"}
      ]}]}]}
    """

    /// The M42 crosstown to Lexington Av, a short walk to Grand Central, then the 4 to Brooklyn.
    private static let bus = """
    {"routes":[{"duration":"2700s","distanceMeters":10900,
      "travelAdvisory":{"transitFare":{"currencyCode":"USD","units":"2","nanos":900000000}},
      "legs":[{"steps":[
        {"travelMode":"WALK","staticDuration":"60s"},
        {"travelMode":"WALK","staticDuration":"45s"},
        {"travelMode":"TRANSIT","staticDuration":"840s","transitDetails":{
          "headsign":"East Side U N-1 Av","stopCount":6,
          "stopDetails":{
            "departureStop":{"name":"W 42 St/7 Av","location":{"latLng":{"latitude":40.75572,"longitude":-73.98661}}},
            "departureTime":"{T+4}",
            "arrivalStop":{"name":"E 42 St/Lexington Av","location":{"latLng":{"latitude":40.75144,"longitude":-73.97566}}},
            "arrivalTime":"{T+18}"},
          "transitLine":{"name":"42nd Street Crosstown","nameShort":"M42","color":"#1d59b3",
            "agencies":[{"name":"MTA New York City Transit"}],
            "vehicle":{"type":"BUS","name":{"text":"Bus"}}}}},
        {"travelMode":"WALK","staticDuration":"80s"},
        {"travelMode":"WALK","staticDuration":"95s"},
        {"travelMode":"TRANSIT","staticDuration":"1260s","transitDetails":{
          "headsign":"Crown Hts-Utica Av","stopCount":8,
          "stopDetails":{
            "departureStop":{"name":"Grand Central-42 St","location":{"latLng":{"latitude":40.751776,"longitude":-73.976848}}},
            "departureTime":"{T+23}",
            "arrivalStop":{"name":"Atlantic Av-Barclays Ctr","location":{"latLng":{"latitude":40.684359,"longitude":-73.977666}}},
            "arrivalTime":"{T+44}"},
          "transitLine":{"name":"Lexington Avenue Express","nameShort":"4","color":"#00933c",
            "agencies":[{"name":"MTA New York City Transit"}],
            "vehicle":{"type":"SUBWAY","name":{"text":"Subway"}}}}},
        {"travelMode":"WALK","staticDuration":"150s"},
        {"travelMode":"WALK","staticDuration":"90s"}
      ]}]}]}
    """
}
#endif
