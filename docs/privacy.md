---
title: Privacy Policy
permalink: /privacy
---

# Waypoint Privacy Policy

**Effective date:** November 28, 2026

Waypoint is a maps and navigation app for iPhone, made by Daniel Lantigua ("I", "me"). This policy explains what information Waypoint uses, where it goes, and the choices you have. The short version:

- **No ads, no tracking, no data sales.** Waypoint has no advertising or analytics SDKs, does not track you across other companies' apps or websites, and never sells or rents your information.
- **Your location is used to run the map and directions.** It's sent to the map, routing, and data services listed below only when a feature needs it.
- **An account is optional.** Without one, your Favorites and Recents stay on your devices and in your own iCloud. If you sign in, a backup copy is stored on Waypoint's server, and you can delete the account and that copy at any time from inside the app.

## 1. Information Waypoint uses

### Location
With your permission, Waypoint uses your device's precise location to center the map, find places near you, give directions, show speed limits, and guide you during navigation. If you allow "Always" access, location keeps updating while the app is in the background, **but only during active turn-by-turn navigation**. It stops when the trip ends. You can change location access at any time in **Settings > Privacy & Security > Location Services > Waypoint**.

Waypoint does not keep a history of where you've been, and it doesn't upload your location to its own server, except for a traffic report you choose to file (see below).

### Searches, Favorites, and Recents
Search text is sent to the search providers listed below to find results. Places you save as Favorites and your recent searches are stored on your device and synced between your own Apple devices through your iCloud account (Apple's iCloud key-value storage, which I can't read).

### Voice search
If you use voice search, Waypoint uses the microphone and Apple's Speech framework to turn your speech into a search query. Apple may process the audio on its servers to do this, under [Apple's privacy policy](https://www.apple.com/legal/privacy/). Waypoint doesn't record or store the audio.

### Optional account
You can sign in with **Sign in with Apple** or **Google Sign-In**. If you do, Waypoint receives an account identifier and the email address the provider shares. With Sign in with Apple, this can be a private relay address that hides your real email. Waypoint uses the account only to back up and sync your Favorites and Recents, and to attach your traffic reports to you.

### Traffic reports
If you're signed in and report an incident during navigation (for example, an accident or a road closure), Waypoint stores the report type, its location, the time, and your account identifier. Other Waypoint users can see the report type and location, but not who filed it. Reports are hidden after about two hours and deleted from the server after about a day.

### Speed camera reports
Speed traps you report in drive mode are stored **only on your device**. They aren't uploaded or shared.

### Crash and performance diagnostics
Waypoint uses Apple's MetricKit to record crash and hang reports **on your device**, where you can see them under Profile > Diagnostics. Waypoint doesn't send them anywhere. If you've opted in to share analytics with app developers in iOS settings, Apple may give me anonymous crash reports and usage statistics, under Apple's own terms.

## 2. Services that receive information

To work, Waypoint sends requests to the services below. Each request includes only what that feature needs. Each service handles that data under its own privacy policy.

| Service | What it receives | Why |
|---|---|---|
| Apple (MapKit, Apple Weather, Sign in with Apple, iCloud, Speech) | Map area, location, searches, voice audio, account sign-in | Maps, search, directions, weather, sign-in, sync, voice search |
| Google Maps Platform (Places, Routes) | Location, search text, route start/end and stops | Place search and details, photos, reviews, traffic-aware driving, transit and bike routes |
| Google Sign-In | Sign-in only, if you choose it | Account sign-in |
| Supabase (Waypoint's server) | Account ID and email, Favorites and Recents backup, traffic reports | Optional account sync and traffic reports |
| OpenStreetMap (Overpass API) | The map area around your location | Speed limits, lane guidance, and speed camera locations |
| NYC Open Data | Requests for NYC speed limit data | Speed limits in New York City |
| MTA | Requests for the stops and routes you're viewing | Subway and bus arrival times |
| Open-Meteo | Approximate coordinates | Backup weather and air quality |
| Uber, Lyft | Only when you tap Open for an installed app in the Ride tab: the destination's exact coordinates, and for Uber also its name and address. For a saved place, the name is the label you gave it. Your pickup isn't sent; the app may ask for location access or a pickup address. Get opens the App Store and sends nothing about the trip. For a destination Waypoint doesn't already know the country of (a dropped pin or a saved place, say), the Ride tab asks Apple's geocoder which country it is in. When the destination is in the US, Canada or Puerto Rico, it also asks which country your current location is in, only while the Ride tab is open (and again if you move a couple of hundred metres while it is), since Lyft only takes rides within one of those countries. Both answers only decide whether Lyft is offered | Booking a ride in the app you chose |

Privacy policies: [Apple](https://www.apple.com/legal/privacy/) · [Google](https://policies.google.com/privacy) · [Supabase](https://supabase.com/privacy) · [OpenStreetMap Foundation](https://osmfoundation.org/wiki/Privacy_Policy) · [Open-Meteo](https://open-meteo.com/en/terms#privacy) · [Uber](https://www.uber.com/legal/privacy/) · [Lyft](https://www.lyft.com/privacy)

## 3. How long information is kept

- **On your device:** until you delete it, sign out, or delete the app.
- **Account data on Waypoint's server:** until you delete your account. Deletion is immediate and permanent.
- **Feedback you send while signed in:** until you delete your account, when it's deleted with it. A screenshot attached to it is removed from storage right after the deletion, or by the next cleanup run if storage can't be reached then. Feedback sent while signed out isn't linked to any account, so it can't be found to delete it this way: email [SUPPORT EMAIL] and describe it.
- **Sign in with Apple:** when you delete an account that uses Sign in with Apple, the server asks Apple to revoke Kova's access. If Apple can't be reached, it keeps trying for up to 30 days, then deletes the stored Apple token anyway. You can always remove Kova yourself in Settings > [your name] > Sign-In & Security > Sign in with Apple.
- **Traffic reports:** deleted from the server after about a day, or straight away when you delete your account.

## 4. Your choices and rights

- **Delete your account:** Profile > Delete Account. This permanently deletes the account, its Favorites and Recents backup, your traffic reports, and the feedback you sent while signed in (with its screenshots). It also removes the account's Favorites and Recents, and its widget trip, from your device. If Sign in with Apple is linked to the account, Apple asks you to confirm first.
- **Sign out** at any time. The account's Favorites and Recents leave your device and come back from the server when you sign in again (places that never reached the server are kept on the device for that account, for up to 30 days). Named collections stay on this device only. Signing out or deleting the account permanently removes its collections, including edits made during sign-out. Guest collections and other accounts’ collections stay separate. Places you saved while signed out stay.
- **Turn off permissions** (location, microphone, speech recognition) in iOS Settings. The features that need them stop working, and the rest of the app keeps working.
- **Ask a question or make a request** about your data by emailing [SUPPORT EMAIL]. I'll respond within 30 days.

If you live in a US state with a consumer privacy law (such as California), you have the right to know about, correct, and delete your personal information, and not to be discriminated against for using those rights. Waypoint doesn't sell or "share" personal information for targeted advertising as those laws define it.

## 5. Children

Waypoint isn't directed to children under 13, and I don't knowingly collect personal information from them. If you think a child has created an account, email [SUPPORT EMAIL] and I'll delete it.

## 6. Security

Every connection Waypoint makes uses HTTPS. On the server, each account can only read and change its own data. This is enforced by the database, not just the app. No system is perfectly secure, but I work to protect what's stored.

## 7. Changes to this policy

If this policy changes, I'll update it here and change the effective date at the top. If the changes are significant, I'll also note them in the app's release notes.

## 8. Contact

Daniel Lantigua, [SUPPORT EMAIL]
