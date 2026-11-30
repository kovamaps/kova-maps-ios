# Ride tab: real-phone check

About 10 minutes on a real iPhone, located in the US, with a build of the branch. Run it for each edition (Mapbox `feat/ride-hailing`, MapKit `feat/ride-hailing-mapkit`).

Set up: sign in to Uber and Lyft beforehand, so their apps can show a destination. Location access for Waypoint: While Using.

## A. Both apps installed

1. Search for a place a few miles away, such as "Empire State Building". Tap it, then **Directions**.
2. Tap **Ride**. Check:
   - [ ] Uber and Lyft rows both read **Open**. Lyft may show "Checking where you are…" for a second first.
   - [ ] There's no Go button, and the drive time and distance show.
3. Tap **Uber**. Check:
   - [ ] Uber opens (not Safari), with the drop-off already set to the place's name or address.
   - [ ] The pickup is your current location.
   - Back out of Uber without requesting a ride.
4. Return to Waypoint and tap **Lyft**. Check:
   - [ ] Lyft opens with the drop-off filled in and the pickup at your location.
5. Drop a pin by long-pressing the map, tap Directions, then **Ride**. Check:
   - [ ] Lyft appears once the pin's country is known (a second or so), and Lyft opens with that point as the drop-off.

## B. Neither app installed

1. Delete Uber and Lyft, open Waypoint, go to directions for a place, and tap **Ride**. Check:
   - [ ] Both rows read **Get** ("Not installed").
2. Tap **Get** on Uber. Check:
   - [ ] The App Store opens on Uber's page.
3. Install Uber from there, then switch back to Waypoint. Check:
   - [ ] Uber's row now reads **Open**.
   - [ ] Tapping it opens Uber with the drop-off filled in.
4. Repeat steps 2 and 3 for Lyft.

## C. One app installed

1. With only Uber installed, check:
   - [ ] Uber reads **Open** and Lyft reads **Get**.
2. With only Lyft installed, check:
   - [ ] Lyft reads **Open** and Uber reads **Get**.

## D. Edge checks (optional)

1. Choose a destination outside the US, Canada and Puerto Rico (for example London). Check:
   - [ ] Only Uber is offered.
2. Turn on airplane mode before tapping **Ride** on a dropped pin. Check:
   - [ ] Lyft doesn't appear, or stays disabled.
3. Turn airplane mode off. Check:
   - [ ] Lyft appears within about a minute, or straight away after leaving and returning to the app.

If any app opens without the destination filled in, write down the edition, which provider, and whether you came from Open or from Get → install → Open.
