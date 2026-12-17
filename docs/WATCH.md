# Kova Maps on Apple Watch

Use the normal Mapbox iPhone setup, then run `xcodegen generate --spec project-watch.yml` and build the Waypoint scheme. The overlay adds KovaWatch (watchOS 11+) and keeps the widget. Run `xcodegen generate` to return to phone-only packaging. Regenerate after switching configurations.

For paired devices, register `com.danielguzman.waypoint.mapbox.watchkitapp` on the iPhone team's account and provision the watch app, phone and widget. The Watch target uses automatic signing. For distribution, provide a matching distribution profile and configure signing on the archive machine before export. Unsigned SDK builds do not validate provisioning.

Start and end trips on iPhone. Open Kova Maps on the paired watch for read-only directions. The next-turn distance uses the phone's units and is omitted when the phone has no next-turn distance. During a ride the current line and exit replace the turn. There is no independent routing, GPS, background workout or alert on the watch.

WatchConnectivity sends a latest-value application context and a reachable foreground message. The system may retain the latest context. It can contain street or stop names, an ETA and distance. Ending replaces guidance with a status when delivery is available. The app stores no history and sends no coordinates, account identifiers or route geometry. The watch masks sensitive content and hides guidance on disconnect or after 45 seconds without fresh progress. During transit trips and reroutes the running phone app sends a heartbeat every 20 seconds, and it republishes when the timetable moves the rider onto the next ride underground. On a subway ride with an old GPS fix only the line and exit remain visible, and 45 seconds without contact expires them too. "Navigation ended" is sent once; after a minute the phone sends the idle state instead. Suspension can interrupt delivery. Delivery is best effort. Check iPhone when updates stop.

## Paired verification

- Launch without a trip, start a walk, advance a turn, trigger a reroute and end navigation. Confirm old turns disappear.
- Board and leave a transit leg. Verify the line and exit clear on transfer. Check phone Live Activities independently.
- Disconnect and reconnect, suspend updates for 45 seconds, then resume. Confirm only fresh directions return.
- Check VoiceOver, large text, Spanish, Always On privacy and a locked phone on real hardware.
