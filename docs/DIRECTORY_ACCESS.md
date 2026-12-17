# NYC directory access audit · 2026-12-13 ET

Zero POIs, gate numbers, store floors or geometries imported from these sites. Checked each host's /robots.txt before evaluating terms. Crawler access alone grants no reuse rights. Recheck both before any future import. Obtain a licensed operator feed instead.

| Operator / host | Robots check | Terms and decision |
|---|---|---|
| www.jfkairport.com, www.laguardiaairport.com, www.newarkairport.com | Public paths allowed. www.panynj.gov excludes staging. | [JFK](https://www.jfkairport.com/website-disclaimer), [LGA](https://www.laguardiaairport.com/website-disclaimer), [EWR](https://www.newarkairport.com/website-disclaimer) informational use, rights reserved, no clear open grant. Skip all three. |
| www.hudsonyardsnewyork.com, www.theshopsatcolumbuscircle.com | Admin paths restricted | [Hudson Yards](https://www.hudsonyardsnewyork.com/terms-of-use/), [Columbus Circle](https://www.theshopsatcolumbuscircle.com/terms-of-use/) personal noncommercial use. Skip. |
| www.bfplny.com | Admin paths restricted. www.brookfieldproperties.com excludes property map paths. | [Brookfield Place operator](https://www.brookfieldproperties.com/en/terms/) challenge prevented verifying terms. Skip without bypass. |
| www.westfield.com | API paths restricted | [Oculus / Westfield WTC](https://www.westfield.com/en/united-states/westfieldworldtradecenter/terms-and-conditions) prohibits automated extraction. Skip. |
| www.shopqueenscenter.com and www.kingsplazaonline.com | Root allowed. www.macerich.com excludes leasing ZIP. | [Macerich](https://www.macerich.com/terms) excludes commercial reuse and automated mining. Skip both. |

## Live search

[Mapbox Search Box](https://docs.mapbox.com/api/search/search-box/) forward requests are billed per request and results are temporary only. Verify plan and [product terms](https://www.mapbox.com/legal/product-terms/) before release. It reuses the app's existing public Mapbox token (`MBXAccessToken`, from `MAPBOX_ACCESS_TOKEN`), which must be authorized for Search Box; this change adds no new token. Live search is behind `FeatureFlags.liveSearch`: on in Debug builds, off in Release (TestFlight, App Store), so Release builds never call Search Box even though they carry the token. Turn the flag on only after the plan and terms are verified and `PRIVACY_LABEL.md` still matches. Explicit searches send only query text and fixed NYC-area bounds, no device coordinate. Results with server attribution stay in the active search view, with no conversion to saved records, SQLite, recents, telemetry or exports. Zero persistent rows. No live requests used in tests. Bounds include neighboring municipalities. Persistent use would need separate Mapbox permission.

## Venue submission · offline intake

Ask the operator for an original IMDF ZIP and a rights.json sidecar. Example (replace all values, especially the SHA-256 and evidence reference):

```json
{"venue":"Example Center","city":"New York","publisher":"Venue operator","license":"CC-BY-4.0","attribution":"© Example Center","evidence":"Operator release reference and date","sha256":"hex digest of the ZIP"}
```

Run `python3 Scripts/venue_submission.py venue.zip rights.json preview.json` in an isolated review directory. No files are extracted. The preview includes the submitted attribution and collection counts. Accepted identifiers are CC0-1.0, CC-BY-4.0 and ODbL-1.0. This check cannot establish ownership or license compatibility. Verify the signed rights evidence, third-party exclusions, sensitive spaces and the right to redistribute adapted data before publishing. Keep restricted plans out of the repo. Never infer floors from an address.

The supported subset uses integer level ordinals, units linked to levels, anchors linked to units and occupants linked to anchors. This is a staging check, not full IMDF certification. Compare preview names, unit outlines and counts to the authorized source. The converter can omit holes and unsupported features. Reject misleading conversions. After approval, use imdf_to_indoor.py --out in an empty staging directory. Reconcile existing cell IDs, retain the rights record, publish credit and applicable share-alike material, regenerate the index and run inventory tests before a separate distribution PR. Never replace an existing cell wholesale.

IndoorVenueControls already offers Wrong floor and Report a Missing Place. IndoorPlaceReport supplies structured text to FeedbackService's existing offline queue. Submissions may sync when online. Treat reports as leads requiring independent verification. No new backend or automatic map edits. Future self-service intake would need authenticated operator roles, quarantined storage, retention limits, moderation and a revision/withdrawal log.
