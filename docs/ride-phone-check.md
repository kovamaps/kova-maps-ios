# Ride tab: real-phone check

About 10 minutes on a real iPhone, located in the US, with a build of the branch. Run it for each edition (Mapbox `feat/ride-hailing`, MapKit `feat/ride-hailing-mapkit`).

The app is called Kova Maps in the Mapbox edition and Waypoint in the MapKit edition; below, "the app" means whichever you're testing.

Set up: sign in to Uber and Lyft beforehand, so their apps can show a destination. Location access for the app: While Using, Precise.

## A. Both apps installed

1. Search for a place a few miles away, such as "Empire State Building". Tap it, then **Directions**.
2. Tap **Ride**. Check:
   - [ ] Uber and Lyft rows both read **Open**. Lyft may show "Checking where you are…" for a second first.
   - [ ] There's no Go button, and the drive time and distance show.
3. Tap **Uber**. Check:
   - [ ] Uber opens (not Safari), with the drop-off already set to the place's name or address.
   - [ ] The pickup is your current location.
   - Back out of Uber without requesting a ride.
4. Standing still, return to the app and tap **Lyft**. Check:
   - [ ] Lyft is tappable straight away. If it shows "Checking where you are…", it lasts no more than a few seconds.
   - [ ] Lyft opens with the drop-off filled in and the pickup at your location.
5. Drop a pin by long-pressing the map, tap Directions, then **Ride**. Check:
   - [ ] Lyft appears once the pin's country is known (a second or so), and Lyft opens with that point as the drop-off.

## B. Neither app installed

1. Delete Uber and Lyft, open the app, go to directions for a place, and tap **Ride**. Check:
   - [ ] Both rows read **Get** ("Not installed").
2. Tap **Get** on Uber. Check:
   - [ ] The App Store opens on Uber's page.
3. Install Uber from there, then switch back to the app. Check:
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
   - [ ] Lyft appears within about two minutes, or within a few seconds of leaving the app and coming back.
4. Set the app's location access to **Never**, then open Ride for a US place. Check:
   - [ ] Both rows are tappable, and Lyft opens with the drop-off filled in (Lyft asks for your pickup itself).
5. Set location access back to While Using, with **Precise** off, then start a new trip and tap **Ride**. Check:
   - [ ] Any "Checking where you are…" on Lyft clears within about 10 seconds, and Lyft opens.
6. With Lyft tappable, leave the app for over a minute, then return while standing still. Check:
   - [ ] Lyft shows "Checking where you are…" for no more than about 5 seconds, then is tappable.
7. With Lyft tappable, turn on airplane mode and walk a few blocks, then tap **Lyft**. Check:
   - [ ] Lyft is tappable, or shows "Checking where you are…" for no more than about 20 seconds, and then opens.
8. Repeat step 7 on a very slow connection instead of airplane mode (a captive Wi-Fi network you haven't signed in to, or Network Link Conditioner at 100% loss). Check:
   - [ ] The same: Lyft never stays on "Checking where you are…" for more than about 20 seconds.

If any app opens without the destination filled in, write down the edition, which provider, and whether you came from Open or from Get → install → Open.
