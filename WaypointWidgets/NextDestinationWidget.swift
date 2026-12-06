import SwiftUI
import WidgetKit

/// Honest scope: this shows the destination/ETA of a trip that's *currently active* in the app
/// (published via `NavigationWidgetDataStore` when navigation starts/updates/ends), not a
/// predicted "where you're probably headed next" — that kind of on-device prediction is a
/// private Apple/Siri capability, not something a third-party app can honestly replicate.
struct NextDestinationEntry: TimelineEntry {
    let date: Date
    let snapshot: NavigationWidgetDataStore.TripSnapshot?
}

struct NextDestinationProvider: TimelineProvider {
    func placeholder(in context: Context) -> NextDestinationEntry {
        NextDestinationEntry(
            date: .now,
            snapshot: .init(destinationName: "", arrivalDate: .now.addingTimeInterval(600), remainingMinutes: 10)
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (NextDestinationEntry) -> Void) {
        completion(NextDestinationEntry(date: .now, snapshot: NavigationWidgetDataStore.currentSnapshot()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NextDestinationEntry>) -> Void) {
        let entry = NextDestinationEntry(date: .now, snapshot: NavigationWidgetDataStore.currentSnapshot())
        // The app force-reloads this widget's timeline on every real change (trip start/update/
        // end), so this fallback refresh only matters if that ever gets missed — frequent during
        // an active trip so the ETA doesn't visibly go stale, rare otherwise.
        let nextRefresh: Date = entry.snapshot.map {
            // At the latest, the moment the trip goes stale, so an orphaned one drops off.
            min(.now.addingTimeInterval(300), $0.arrivalDate.addingTimeInterval(NavigationWidgetDataStore.staleAfterArrival + 1))
        } ?? .now.addingTimeInterval(3600)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct NextDestinationWidgetView: View {
    let entry: NextDestinationEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            // No destination name: WidgetKit keeps a rendered entry until the app's reload
            // lands, so after a sign-out or account switch it could still be on the home screen
            // for a moment. The arrival time says nothing about where.
            VStack(alignment: .leading, spacing: 4) {
                Label {
                    Text("Arriving").font(.headline).lineLimit(1)
                } icon: {
                    Image(systemName: "location.fill").foregroundStyle(.blue)
                }
                Spacer(minLength: 4)
                Text(snapshot.arrivalDate, style: .time)
                    .font(.title2.weight(.semibold))
                Text("\(snapshot.remainingMinutes) min")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(NavigationWidgetDataStore.openURL)
        } else if NavigationWidgetDataStore.isHomeSaved() {
            // No trip: one tap to the drive home, as Apple Maps' widget offers in the car. An
            // App Intent, not a link (see `DriveHomeIntent`).
            Button(intent: DriveHomeIntent()) {
                VStack(alignment: .leading, spacing: 4) {
                    Image(systemName: "house.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)
                    Spacer(minLength: 4)
                    Text("Drive Home")
                        .font(.headline)
                    Text("Kova Maps")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding()
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(NavigationWidgetDataStore.openURL)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "map.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                Text("Kova Maps")
                    .font(.headline)
                Text("No active trip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .containerBackground(.fill.tertiary, for: .widget)
            .widgetURL(NavigationWidgetDataStore.openURL)
        }
    }
}

struct NextDestinationWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: NavigationWidgetDataStore.widgetKind, provider: NextDestinationProvider()) { entry in
            NextDestinationWidgetView(entry: entry)
        }
        .configurationDisplayName("Next Destination")
        .description("Your trip's arrival time, or a drive home when there's no trip. On the phone and in CarPlay.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
