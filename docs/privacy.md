---
title: Privacy Policy
permalink: /privacy
---

# Kova Maps Privacy Policy

**Effective date:** December 15, 2026

Kova Maps is a maps and navigation app for iPhone, made by Daniel Lantigua ("I", "me"). This policy explains what information Kova Maps uses, where it goes, and the choices you have. The short version:

- **No ads, no tracking, no data sales.** Kova Maps has no advertising SDKs, does not track you across other companies' apps or websites, and never sells or rents your information. Mapbox, which draws the map, collects anonymous usage data unless you turn off Help Improve Mapbox Maps (see section 2).
- **Your location is used to run the map, directions and driver alerts.** It's sent to the services listed below, including Kova's own server, only when a feature needs it.
- **An account is optional.** Without one, your Favorites and Recents stay on your devices and in your own iCloud. If you sign in, a backup copy is stored on Kova's server, and you can delete the account and that copy at any time from inside the app.

## 1. Information Kova Maps uses

### Location
With your permission, Kova Maps uses your device's precise location to center the map, find places near you, give directions, show speed limits, warn you about cameras and tolls, and guide you during navigation. If you allow "Always" access, location keeps updating while the app is in the background, **but only during active turn-by-turn navigation**. It stops when the trip ends. You can change location access at any time in **Settings > Privacy & Security > Location Services > Kova Maps**.

Kova Maps does not keep a history of where you've been, unless you turn on Remember Completed Trips (see Recent trips below), which stays on your device. Some features do send location to Kova's server (a Supabase project I run):

- **Searches and directions** go to Google through Kova's server, which holds the Google key. Those requests include your location or route points, and, if you're signed in, your account token; with Share Install Count on, they also carry a random install ID (see below).
- **Camera and toll lookups** send a box about 6 km across around you, not your exact position, to Kova's server (cameras from city and state open data) and to OpenStreetMap's Overpass servers.
- **Other drivers' reports** are fetched with a box about 50 km across around you, with your account token if you're signed in.
- **Reports you file** (below) send their exact location with your account identifier.

Kova's server uses these requests to answer them and to apply usage limits, not to build a history of your trips.

### Searches, Favorites, and Recents
Search text is sent to the search providers listed below to find results. Places you save as Favorites and your recent searches are stored on your device and synced between your own Apple devices through your iCloud account (Apple's iCloud key-value storage, which I can't read).

### Recent trips (optional, off by default)
If you turn on **Remember Completed Trips** in Settings > Privacy & Data, Kova Maps keeps up to 10 trips you completed with turn-by-turn navigation, so you can start them again from Search. For each one it keeps the destination's name and position, the stops on the route and the travel mode. It doesn't keep where you started, the path you took or when you travelled. Trips you end before arriving aren't kept. This list stays **only on your device**: it isn't backed up, synced or sent anywhere, and iOS may remove it to free up storage. Each account on the device, and the signed-out guest, has its own list.

### Voice search
If you use voice search, Kova Maps uses the microphone and Apple's Speech framework to turn your speech into a search query. Apple may process the audio on its servers to do this, under [Apple's privacy policy](https://www.apple.com/legal/privacy/). Kova Maps doesn't record or store the audio.

### Optional account
You can sign in with **Sign in with Apple** or **Google Sign-In**. If you do, Kova Maps receives an account identifier and the email address the provider shares. With Sign in with Apple, this can be a private relay address that hides your real email. Kova Maps uses the account to back up and sync your Favorites and Recents, to attach your traffic and speed trap reports to you, and to apply your usage limits for searches and directions.

### Traffic reports
If you're signed in and report an incident during navigation (for example, an accident or a road closure), Kova's server stores the report type, its location, the time, and your account identifier. Other Kova Maps users can see the report type and location, but not who filed it. Reports are hidden after about two hours and deleted from the server after about a day.

### Speed camera reports
When you report a speed trap in drive mode, Kova Maps saves a marker on your device for about two hours. If you're signed in, it also sends the report to Kova's server as a traffic report, with the same details (report type, exact location, time and account identifier). It follows the traffic report rules above: other drivers see the type and location but not who filed it, it's hidden after about two hours and deleted from the server after about a day, or straight away when you delete your account.

### Driver alerts
Speed camera, red-light camera and toll warnings are worked out on your iPhone, by matching your location and direction against the cameras built into the app and the cameras and tolls fetched for the area around you. Speed camera pins appear on driving route previews and during active driving navigation. They stay hidden while you browse the map. Drawing the pins sends nothing. Warnings appear on the map and are spoken only when Voice Guidance is on. In countries where warning drivers about speed cameras is illegal (France and its overseas departments, Germany, Switzerland, Austria, Belgium, Luxembourg, Slovakia, Turkey, Cyprus, and Bosnia and Herzegovina), speed camera and speed trap warnings and reports are switched off and hidden. To tell which country you're in, Kova Maps checks your location against rough country outlines and, in and near those countries (including parts of neighbouring countries such as the Netherlands, Spain, Italy, Czechia and southern England), asks Apple's geocoder about every few hundred metres while you move, whether or not camera alerts are on. Toll warnings still work there.

### Install count
With **Share Install Count** on (Settings > Privacy & Data, on by default), Kova Maps sends a random install ID, the app and iOS versions and your phone's UTC offset to Kova's server at most once an hour while you use it, with your account identifier if you're signed in, and sends the install ID with searches and directions. Turn it off to stop both. The install ID isn't the advertising identifier and is reset when you reinstall.

### Crash and performance diagnostics
Kova Maps uses Apple's MetricKit to record crash and hang reports **on your device**, where you can see them under Profile > Diagnostics. Kova Maps doesn't send them anywhere. If you've opted in to share analytics with app developers in iOS settings, Apple may give me anonymous crash reports and usage statistics, under Apple's own terms.

## 2. Services that receive information

To work, Kova Maps sends requests to the services below. Each request includes only what that feature needs. Each service handles that data under its own privacy policy.

| Service | What it receives | Why |
|---|---|---|
| Apple (MapKit, Apple Weather, Sign in with Apple, iCloud, Speech) | Map area, location, searches, voice audio, account sign-in | Maps, search, directions, weather, sign-in, sync, voice search |
| Google Maps Platform (Places, Routes), through Kova's server | Location, search text, route start/end and stops | Place search and details, photos, reviews, traffic-aware driving, transit and bike routes |
| Google Gemini API, through Kova's server (Ask Kova in Search, only signed in) | Only the question you send, with Kova's fixed list of search categories; no location, history, saved places or earlier questions. Kova's server also receives your account token, and the install ID with Share Install Count on | Suggesting search categories |
| Google Sign-In | Sign-in only, if you choose it | Account sign-in |
| Supabase (Kova's server) | Account ID and email, Favorites and Recents backup; traffic and speed trap reports (exact location, account ID); the area around you for camera lookups and nearby reports; searches, route points and Ask Kova questions passed on to Google; the install check-in | Account sync, traffic reports, camera data from city and state open data, the Google relay, install counts |
| Mapbox | Map areas you view (tiles), and, unless you turn off Help Improve Mapbox Maps, anonymous usage and location telemetry. For speed limits, Map Matching receives a trace of up to 100 exact points along the road ahead | Drawing the map, speed limits |
| OpenStreetMap (Overpass API) | The map area around your location (about 6 km across for cameras and tolls) | Speed limits, lane guidance, speed camera and toll locations |
| Public traffic camera agencies: NYC DOT, Caltrans, City of Austin, Kentucky Transportation Cabinet, City of Toronto, York Region, City of Calgary, DriveBC, Land Transport Authority (Singapore), Fintraffic (Finland) | Only with Live Cameras on (it is off until you turn it on): requests for the pictures in the strip and the one you open, and New York's camera list, straight from your phone. Like any website, the agency sees your IP address and which pictures were asked for. Your location isn't sent, but the pictures are of the area on your map or the roads on your route | Live traffic camera pictures |
| State and city roadwork feeds | Requests for a state's or city's published feed; no location | Road closures and roadwork |
| NYC Open Data | Requests for NYC speed limit data | Speed limits in New York City |
| MTA | Requests for the stops and routes you're viewing | Subway and bus arrival times |
| Open-Meteo | Approximate coordinates | Backup weather and air quality |
| Uber, Lyft | Only when you tap Open for an installed app in the Ride tab: the destination's exact coordinates, and for Uber also its name and address. For a saved place, the name is the label you gave it. Your pickup isn't sent; the app may ask for location access or a pickup address. Get opens the App Store and sends nothing about the trip. For a destination Kova Maps doesn't already know the country of (a dropped pin or a saved place, say), the Ride tab asks Apple's geocoder which country it is in. When the destination is in the US, Canada or Puerto Rico, it also asks which country your current location is in, only while the Ride tab is open (and again if you move a couple of hundred metres while it is), since Lyft only takes rides within one of those countries. Both answers only decide whether Lyft is offered | Booking a ride in the app you chose |

Privacy policies: [Apple](https://www.apple.com/legal/privacy/) · [Google](https://policies.google.com/privacy) · [Supabase](https://supabase.com/privacy) · [Mapbox](https://www.mapbox.com/legal/privacy) · [OpenStreetMap Foundation](https://osmfoundation.org/wiki/Privacy_Policy) · [Open-Meteo](https://open-meteo.com/en/terms#privacy) · [Uber](https://www.uber.com/legal/privacy/) · [Lyft](https://www.lyft.com/privacy)

## 3. How long information is kept

- **On your device:** until you delete it, sign out, or delete the app. Recent trips also go when you turn Remember Completed Trips off.
- **Account data on Kova's server:** until you delete your account. Deletion is immediate and permanent.
- **Feedback you send while signed in:** until you delete your account, when it's deleted with it. A screenshot attached to it is removed from storage right after the deletion, or by the next cleanup run if storage can't be reached then. Feedback sent while signed out isn't linked to any account, so it can't be found to delete it this way: email [SUPPORT EMAIL] and describe it.
- **Sign in with Apple:** when you delete an account that uses Sign in with Apple, the server asks Apple to revoke Kova's access. If Apple can't be reached, it keeps trying for up to 30 days, then deletes the stored Apple token anyway. You can always remove Kova yourself in Settings > [your name] > Sign-In & Security > Sign in with Apple.
- **Traffic and speed trap reports:** deleted from the server after about a day, or straight away when you delete your account. A speed trap marker on your device expires after about two hours.

## 4. Your choices and rights

- **Delete your account:** Profile > Delete Account. This permanently deletes the account, its Favorites and Recents backup, your traffic and speed trap reports, and the feedback you sent while signed in (with its screenshots). It also removes the account's Favorites and Recents, its widget trip and its recent trips from your device. If Sign in with Apple is linked to the account, Apple asks you to confirm first.
- **Recent trips:** swipe a trip in Search to delete it, or use Clear Recent Trips or turn off Remember Completed Trips in Settings > Privacy & Data to delete them all.
- **Sign out** at any time. The account's recent trips are deleted from your device and Remember Completed Trips turns off for it. The account's Favorites and Recents leave your device and come back from the server when you sign in again (places that never reached the server are kept on the device for that account, for up to 30 days). Places you saved while signed out stay.
- **Turn off permissions** (location, microphone, speech recognition) in iOS Settings. The features that need them stop working, and the rest of the app keeps working.
- **Ask a question or make a request** about your data by emailing [SUPPORT EMAIL]. I'll respond within 30 days.

If you live in a US state with a consumer privacy law (such as California), you have the right to know about, correct, and delete your personal information, and not to be discriminated against for using those rights. Kova Maps doesn't sell or "share" personal information for targeted advertising as those laws define it.

## 5. Children

Kova Maps isn't directed to children under 13, and I don't knowingly collect personal information from them. If you think a child has created an account, email [SUPPORT EMAIL] and I'll delete it.

## 6. Security

Every connection Kova Maps makes uses HTTPS. On the server, each account can only read and change its own data. This is enforced by the database, not just the app. No system is perfectly secure, but I work to protect what's stored.

## 7. Changes to this policy

If this policy changes, I'll update it here and change the effective date at the top. If the changes are significant, I'll also note them in the app's release notes.

## 8. Contact

Daniel Lantigua, [SUPPORT EMAIL]
