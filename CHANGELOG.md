# Changelog

Keeping track of what I've added/changed/fixed as I go. Loosely follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

Versions follow [docs/VERSIONING.md](docs/VERSIONING.md): one version shared by every Kova app, plus a build number per upload. Each upload gets a heading here (`## [1.0.0] build 5 - date`) and a tag (`ios-v1.0.0-b5`).

## [Unreleased]
- Live Cameras: pictures from about 6,200 public traffic cameras in California, Austin, Kentucky, Toronto, York Region, Calgary, British Columbia, Finland and Singapore, and New York's as before. It is off until you turn it on in Map Modes (or Settings → Navigation & Voice), for everyone, including those who had New York's cameras on their drives. Zoomed out there are counts that open up when tapped; up close, small dots, with a pin only for the cameras whose pictures are in the strip at the foot of the map. The strip starts folded to a button, a picture opens in its place with the map free above it, and on a drive it has the cameras along your route in the order you meet them, and no others; the trip card turns them on or off for that trip. London, Hong Kong and Iowa wait until their terms are confirmed: [docs/traffic-cameras.md](docs/traffic-cameras.md) (#261).
- Floor signs such as 1F, L3 and Piso 1 are read as floor numbers, so Zara at Siam Paragon shows once, on 1F. How a country usually counts its floors no longer splits a store in two by itself, and a chain mapped on two floors no longer decides how a mall's floors are numbered (#253).
- A store Apple lists on the "Lower Level" goes on the floor below ground where a mall has one, and on the ground floor where it doesn't (#253).
- A department store keeps its outline when Apple pins it at a far door and a café or counter inside it: tapping the outline opens the store (#255).
- A floor plan on the phone is replaced by a newer copy from the backup server once it is two weeks old and the main server still can't find it (#255).
- In dark mode, the small labels on the turn banner and the trip card ("Then", "arrival", "min", "mi") are full white, with a soft dark halo of their own on a night map, so they stay easy to read when a bright street or a yellow highway passes under them. The glass is as clear as before, and light mode is unchanged (#256).
- Enclosed malls such as Redi, Yorktown Center and Woodland Hills have their floor and the dimmed surroundings again. Only open-air centers such as Easton stand on the streets between their stores (#248).
- Sister stores stay two stores: Ann Taylor and LOFT, Gap and GapKids, American Eagle and Aerie, a store and its outlet (#249).
- A store opens when you tap its outline, and its name stands in it, when Apple pins it just outside or on the store next door, like Journeys at Easton. A store that has moved leaves its old outline to the one there now (#250).
- A store Apple lists on one floor is no longer matched to one mapped on another, once the mall's floor numbering is known. A newer floor plan already on the phone isn't replaced by an older copy when the main server is missing it for a while (#251).
- The turn banner and the trip card are much clearer glass: the streets under them show through in light and dark instead of a milky or gray panel. Their small labels are a little stronger, so everything stays easy to read, also with a Day map on a dark phone (#244).
- The buttons on the right follow the iPhone Duo's status column as it grows and shrinks: music or a Live Activity in the Dynamic Island, a location arrow, a recording dot. They glide with it straight away instead of jumping up to a second later, step beside a column too tall to stand under, and an open floor list stops below the clock (#243).
- A shop shows once when Apple and OpenStreetMap name it a little differently: Paik's Noodle and Araz at Royal Plaza, Papa Johns and CAO Bakery at Pinecrest, Pam's Hallmark at Calvert. A center no longer has a pin for itself among its stores. Shops whose names differ by more than a word for what they sell stay apart (#235).
- Open-air malls such as Easton, Tanger Kansas City, Mizner Park and Whalers Village stand on the streets between their stores. A mall whose stores cover little of its property is no longer drawn as one solid floor with everything around it dimmed (#211).
- A floor plan published after you looked at a place shows up the next day instead of up to two weeks later, and a rough plan saved while Kova's was missing is replaced (#199).
- Bare named rooms in public buildings, like Printmaking and Scene Shop at the Warren M. Lee Center, are rooms and not shops (#233).
- Tapping the smallest directions, place or search card raises it when the phone is on its side, on iPhone Duo (closed or open) and other iPhones (#194).
- On a closed iPhone Duo on its side, a place card leaves room for the location and map modes buttons, which were cut off at the top of the screen (#194).
- Added OSM indoor maps for 12 US venues: Manhattan Area Technical College (Kansas), the J.E.R. Chilton YMCA at Rockwall (Texas), Brier Creek Medical Complex (Raleigh, NC), Pinecrest Village Plaza (Florida), San Gabriel Promenade, Calle Real Center (Goleta), Alhambra Courtyard, President Square (Arcadia), Westminster Colony Plaza and Creekside Village Calabasas (California), University Commerce Center (Ashburn, VA) and Calvert Village Marketplace (Prince Frederick, MD) (#182).
- In public buildings, an open area shows its number when it is one like the rooms' around it ("208", UT Dallas's "2.202"), and a short name such as "O2" shows as a name. Codes such as San Jose's "1.1.04" stay hidden (#182).
- A place mapped with two names shows both clearly: "Fab Lab / Industrial Design Fab Lab". A mall's unit "203;204" has no label, like its other unit numbers (#182).
- The release check reads a config file's first line even when the file starts with a byte order mark (#182).
- Added OSM indoor maps for 11 US venues: Santiago Canyon College's humanities and science buildings (Orange, CA), the University of Georgia's Driftmier Engineering Center (Athens), Durham Technical Community College's Orange Campus (Hillsborough, NC), Gateway Technical College's IMET Center (Sturtevant, WI), Good Shepherd's Hyland Center (Allentown, PA), Home2 Suites (Shepherdsville, KY), Hampton Inn Louisville I-65 (Brooks, KY), Comfort Inn Humboldt Bay (Eureka, CA), and the shops at Arrabelle at Vail and The Lodge at Vail (Colorado) (#182).
- Rooms known only by their number ("207", "2117A") have labels in public buildings: classrooms, hotel rooms, and the meeting rooms of convention centers already on the map. A mall's unit numbers stay hidden (#182).
- An open area known only by a code, like San Jose's convention center's "1.1.04", has no label (#182).
- The release check finds an approved key stored as UTF-16 even when a character such as a dash or an emoji follows it, and reads `# include "file"` and `#include"file"` lines (#182).
- The turn banner is the same clear glass as the trip card at the bottom, with the same corners and no dark tint. Its text, "Then" line and step list are dark in light mode and white in dark mode, which driving at night always uses, so they stay easy to read (#237).
- A campus building whose ground floor has no room mapped opens on the floor that does. The Tarrant County College Southeast building with the study rooms no longer opens on a floor with only a book box (#182).
- Labels from Apple's search are moved more carefully in shopping centers: two branches of a chain on different floors both show, a store is never moved to another floor, a café inside a big store like Target stays there, and a beauty counter is placed only when neither map has a second store that sells it (#182).
- In public and campus buildings, named open areas get labels as rooms do: the Shedd Aquarium's exhibits and gift stores, Brentwood Library's Teen Area. A mall's open areas stay unlabeled (#182).
- Indoor imports keep the size of very narrow rooms and walls, which rounding could halve (#182).
- The release check reads the files a config includes, finds an approved key stored as UTF-16 in an app that goes through Kova's server, and finds a key commented out more than once. A route set for some SDKs or configurations is fine when it repeats the main one. Direct builds are otherwise checked as before (#232).
- Added OSM indoor maps for 12 US venues: Shedd Aquarium (Chicago), Wyndham Grand Pittsburgh Downtown, Downtown Crown (Gaithersburg, MD), Cigar Factory (Charleston, SC), the Braille Institute (Anaheim, CA), Durham Technical Community College's Wynn Student Services Center (Durham, NC), Hamilton College's Kirner-Johnson Building (Clinton, NY), Lynchburg City Hall (Virginia), Anthem Community Church (Henderson, NV), Royal Plaza (Los Angeles), Pilgrim Shopping Plaza (Verona, NJ) and Granite Hill Shoppes (Hooksett, NH) (#182).
- Added OSM indoor maps for 8 US venues: Getty Villa (Pacific Palisades, CA), Henderson Multigenerational Center (Nevada), Brentwood Library (Tennessee), the University of South Dakota's Warren M. Lee Center for the Fine Arts, UT Dallas's Engineering and Computer Science West, Centre Church (Centreville, VA), Ruffin Village (San Diego) and Flagler Park Plaza (Miami-Dade County, FL) (#182).
- A beauty counter that Apple's search pins at a shopping center's street address shows in the one store there that sells the brand. Seabrook Commons' Lancôme is in its Ulta Beauty, not on the Walmart (#227).
- A store Apple's search lists twice a few steps apart shows once: Magnolia Shopping Center has one Starbucks. Real branches of a chain stay, and a store is moved to where it is mapped only when Apple's pin is an address's and not a spot of its own (#228).
- Campus and public buildings open on their ground floor even when a higher floor has more rooms mapped, like Bowling Green State University's Psychology Building (#229).
- In a campus or public building, galleries, meeting rooms and entrances show as rooms and not as shops, by what OpenStreetMap says each room is.
- Four walls in Lehigh's Health, Science, and Technology Building have the lines inside them again, and the indoor importer no longer flattens a room traced twice.
- When Kova's server says to wait before asking for live buses again, the trip card, its sheet and the Departures board all wait that long (up to an hour) instead of asking every 30 seconds. Scheduled times show meanwhile. Only for builds that go through the server (#222).
- A build set to go through Kova's server (`KOVA_SERVICE_ROUTE = proxy`) is refused if it still holds the Google or MTA key it no longer uses, before building and in the finished app. That includes a key set only for some SDKs or configurations, or left in a comment, and an approved key in any file of the app. The route itself has to be set without conditions. Direct builds are checked as before (#221).
- Added OSM indoor maps for 10 US venues: Boulevard Shops (Los Angeles), Shoppes at Questover (Creve Coeur, MO), Stratham Plaza (Stratham, NH), The Marketplace (San Jose), Magnolia Shopping Center and Turnpike Shopping Center (Santa Barbara), Prince Frederick Shopping Center (Maryland), Emory Walk Shopping Center (North Decatur, GA), and Bowling Green State University's Life Science and Psychology Buildings (#182).
- A shopping center's store shows once, where it is mapped, when Apple's search pins it at the center's street address. Seabrook Commons no longer has a second Yankee Candle on the Walmart (#218).
- Indoor imports repair rooms and walls whose outline touches or crosses itself, moving corners by centimeters. All of Lehigh's Health, Science, and Technology Building and Tarrant County College Southeast now draw as sound shapes, including a Lehigh wall that had been left out (#224).
- Bowling Green State University's three neighboring indoor cells agree on every place, and gain five desks, offices and wellness rooms (#225).
- Live buses also move on the map when the app goes through Kova's server instead of calling the MTA itself, once that server sends positions; until then the card shows times as before. While you ride, it asks about as many buses as the direct route does, and an answer another rider already asked for no longer ages a further 29 seconds in the app (#219).
- Added OSM indoor maps for 13 US venues: Tarrant County College Southeast (Arlington, TX), Lehigh University's Health, Science, and Technology Building, Southwest Justice Center (Murrieta, CA), Cedar Point Center and Foundation Hall (BGSU Firelands), Hayes Hall and Central Hall (Bowling Green), Vista Grande Dining Complex (Cal Poly), The Arbors, The Orchard and Lake Forest Marketplace (Lake Forest, CA), Seabrook Commons (NH) and City Square Center (Milpitas). Lehigh's floor button reads L, 1 and 2, as its room numbers do (#182).
- Indoor imports keep a campus's departments, financial aid and research labs mapped as room points, and named information desks, but not a mall's financial advisers. Bowling Green's Health and Human Services building gains its upstairs floor (#182).
- In campus and public buildings, labs, offices, classrooms, theaters and numbered rooms have their own gray icons instead of a shopping bag, and are listed under Services instead of Shops, also where Apple lists the same room under nothing more specific (#182).
- Neighboring venues whose areas overlap are told apart by their own ground or nearest center, not by which circle is smaller. The Orchard, The Arbors, Lake Forest Marketplace and Bell Tower Plaza each keep their own stores, and malls beside a station or another mall (Melbourne Central, Złote Tarasy, Euralille, Wroclavia) get theirs back. Warsaw's central station keeps the shops in its underground gallery. Panning along the line between two no longer flips the Browse button (#182).
- A public building with a busy basement opens on its ground floor (#182).
- Transit trips by New York City bus follow the real bus: it moves on the map from MTA Bus Time's live positions, facing the way it drives, and the card gives live departures and how many stops away it is. Select Bus lines get live times too. A bus that hasn't reported for two minutes is taken off, and bus stop names read "2 Av & E 87 St" (#215).
- The trip card follows your finger when you swipe it up or down, settles without a jump, and always shows End Route, including on a closed iPhone Duo (#214).
- Trip buttons stay clear of the iPhone Duo's status column as it grows. They no longer disappear in landscape, driving or in transit, and the map frames the trip again after a rotation or fold (#213).
- Added OSM indoor maps for 11 US shopping centers: Wolfchase Galleria (Memphis), The Village at Meridian (Idaho), The Palms at Town & Country (Miami), Meadows on the Parkway (Boulder), Brambleton Town Center (Virginia), Lake Washington Square (Melbourne, FL), The Crossroads Carmel, Camino Real Marketplace (Goleta), Milpitas Square, Villa Park Town Center and Danville Town & Country. The open-air centers stand on their own buildings, and Wolfchase's floor button reads LL and UL as its signs do (#182).
- Added OSM indoor maps for 8 US venues: Hinds University Center (Western Carolina University), UT Dallas Student Union, UW-Stout Memorial Student Center, O'Hare Multi-Modal Facility (rental cars, Chicago), Platform (Culver City), West Village (Dallas), Carlsbad Premium Outlets and The Outlets at Orange. Natick Mall gained its upstairs food court, a floor picker, its anchor stores and wings, and more than 30 places (#182).
- Indoor imports keep named gyms, arcades, clinics, repair shops and public offices that have a floor, with their own icons, and a mall drawn from its property line can stand on the separate buildings mapped inside it. First used at Carlsbad, Orange, Platform, West Village and Natick (#182, #211).
- Indoor maps do less work when they load, including at launch: a place is no longer measured against every wall of buildings it's nowhere near. Which places belong to which building is unchanged (#209).
- Made the app about 23 MB smaller: the offline NYC places database no longer carries the source records the app never reads. All 103,243 places are unchanged, and the full database stays in the repo (#205).
- Added OSM indoor maps for 19 US venues: The Outlet Collection Seattle, The Avenues (Jacksonville), Vancouver Mall (WA), Trolley Square (Salt Lake City), Pearl Highlands Center and McCully Shopping Center (Oahu), Pier 57 (Seattle), Carousel Mall (Seaside, OR), Jungle Jim's (Fairfield, OH), Main Street Promenade (Naperville), The Culver Steps, 934 3rd Avenue at Industry City (Brooklyn), 5728 Rosemead Boulevard (Temple City), 711 Fair Oaks Avenue (South Pasadena), Shoppes at Dockside (Naples, FL), two buildings at The Wharf (Orange Beach, AL), 450 SW Powerhouse Drive in the Old Mill District (Bend) and Utah State's Taggart Student Center (#182).
- Added OSM indoor maps for 20 US venues: 5th Street Public Market (Eugene), Lexington Market (Baltimore), The Boulevard, South Shore Commons and 900 Hylan Boulevard (Staten Island), Bell Tower Plaza (Lake Forest, CA), Powers Ferry Center (Marietta, GA), Murrayhill Marketplace and Cedar Hills Crossing (Beaverton, OR), The Bloc (Los Angeles), Fremont Town Center, 4820 University Drive (Huntsville), 5850 Eubank (Albuquerque), Broadway Alley Building and Meridian Pavilion (Seattle), Stow Country Plaza (MA), 660 9th Street North and Goodlette Medical Park (Naples, FL), Fifty West (Fairfax, VA) and Research One (Colorado Springs) (#182).
- Added OSM indoor maps for 18 US venues: Village Square at Cross Keys (Baltimore), Foothill Village (Salt Lake City), 301 and 227 West Valley Boulevard (San Gabriel), Lion Plaza (San Jose), Timonium Crossing (Maryland), Carmel Country Plaza, Mira Mesa Commercial Center and Mira Mesa Square (San Diego), Berkeley Square (Plano), Liberty Plaza (Naples, FL), Tottenville Square, Hylan Shopping Center and Corporate Commons Three (Staten Island), Liberty Square (Westminster, CA), Marina Center (Los Angeles), South Bay Place (Redondo Beach) and Wendover Medical Center (Greensboro) (#182).
- Added OSM indoor maps for 12 US venues: Kent State University Library and Bowman Hall, the Fine Arts Center and Health and Human Services building at Bowling Green, UCHealth Memorial Hospital North (Colorado Springs), King Plaza (Seattle), The Mercado and The Plaza in Rancho Bernardo, Franklin Galleria (Dover, NH), 50th and France (Edina), 908 Main (Louisville, CO) and Wintergreen Plaza (Rockville). Hilldale, La Encantada and La Cima Mall each gain a second building. Domino's Farms (Ann Arbor) was taken out in review because its rooms were traced from the building's evacuation maps; its two cells were already published and stay on the server for now, but no app lists it (#182).
- Added OSM indoor maps for 14 US venues: the student unions at Kent State, Bowling Green (Bowen-Thompson), South Carolina (Russell House), Stanford (Tresidder), Stetson (Carlton Union), UW-River Falls, UC Santa Barbara and Carnegie Mellon (Cohon), plus Ilani Casino Resort, Grand Sierra Resort, Hard Rock Hotel and Casino Atlantic City, UB Commons, George Town Plaza and Dairy Block. Fifth + Broadway gains its second building, with part of the food hall. The importer now also reads venue outlines that OpenStreetMap stores as relations (#182).
- Added OSM indoor maps for 14 US venues: Coors Field, Woodbridge Center, Cielo Vista Mall, Pier 39, The Shops at Charleston Place, Little Tokyo Galleria, ArtsQuest Center at SteelStacks, Mockingbird Commons, Far East Plaza, Milwaukee Public Market, Pioneer Place, Manono Street Marketplace, Atlantic Times Square and Shops at Canal Place. Newport Centre gains the cell for its north end, and its map point moves from the offices next door onto the mall. A concession stand mapped on floor 20 at Coors Field is corrected to the main concourse. Floor counts on three parking garages by Newport Centre are left out, as their mapper read them off Google imagery (#182).
- Fixed the app freezing when a closed iPhone Duo is turned to landscape with a card open. The layout is now chosen from the whole window width, which the status rail can't change (#187).
- Added OSM indoor maps for 13 US shopping centers and market halls: Cordova Mall, Northlake Mall (Charlotte), The Pavilion (Bainbridge Island), Madison Public Market, Santa Monica Plaza, The Greenery Mall, Throggs Neck Shopping Center, Port Angeles Wharf, Solaris (Vail), 9th & Front Shopping Platz (Leavenworth), Del Mar Highlands Town Center, Sunset Collection and Sunset Plaza (Silver Lake) (#182).
- Added OSM indoor maps for 20 US shopping centers and market halls: Whalers Village, La Encantada, Provo Towne Centre, Manoa Marketplace, Witch City, Glenbrook Square, Tyrone Square, Ocean County, Hilldale, North Market, Windward, NewPark, The Shops at Wailea, Parkway Place, Fifth + Broadway, Edgewater Public Market, Thornes Marketplace, Town Square Mall in Breckenridge, La Cima and Sundial St. Pete (#182).
- Added OSM indoor maps for 20 US shopping centers and the San Jose McEnery Convention Center. The centers are Outlets at Castle Rock, Tanger Kansas City at Legends, Design Center Santa Fe, Salem Center North and South, The Paseo, Deerbrook, Eagle Rock Plaza, Mercado Central, The Avenue (Milwaukee), Mizner Park, Reed Opera House, Gateway (Springfield, Oregon), Ballston Quarter, Tawa Gateway, Metreon, Town Center at Lake Forest Park, Weller Court, Sawtelle Place and The Outlet Collection at Riverwalk (#182).
- Added OSM indoor maps for 17 US malls and Kansas City Union Station. The malls are Asian Garden, Governor's Square, Promenade Temecula, Westfield Meriden, Belden Village, South Hill, Santa Rosa Plaza, Wilton, Kentucky Oaks, Northlake (Atlanta), Arbor Place, Rimrock, Valdosta, Arnot, Sugarloaf Mills, City Center Bishop Ranch and River Park Square (#182).
- Left out malls whose OpenStreetMap stores were created from the mall's own website, directory or map, and The Mall at Rockingham Park, which has one store with a floor. Nittany Mall, Galleria Mall (Henderson) and Stanley Marketplace were taken out for this in review; Stanley's stores were traced from photos of the mall's printed map. Their cells were already published and stay on the live map until a decision is made on removing them. Some edits for the malls that remain state no source (#182).
- Indoor plans by day use muted blue-gray store fills with white walkways and walls. Malls mapped with few or no store outlines stand on a filled floor plate drawn from their own building outline on every level, in both appearances. A mall outline that is only the property line is not filled as a floor when its buildings are mapped inside it or it holds only points (#184).
- Keep sparse mall floors available for multi-level stores and overlapping live and published cells. Strengthen indoor store, dining and service colors and outlines in both appearances (#184).
- Keep indoor cards tied to the selected store and Mall of America floors labeled 1–3 as directory results arrive. Draw unfloored mall outlines as noninteractive background shapes; named indoor shops among them stay in the venue's directory with no floor (#184).
- Took floors with no named place off ORD, SFO, MIA, TPA, MSP, LAS, PHX and TUS, so their floor buttons don't open empty plans (#182).
- Tacoma Mall, Glendale Galleria, Eastview Mall and Ridgedale Center are no longer listed as venues: OpenStreetMap doesn't have enough on their floors yet (#182).
- Live indoor plans ask OpenStreetMap for the same rooms, units and store outlines as the published cells (#182).
- Indoor imports keep a mall, station or terminal outline when its floor tag is unreadable, and drop only the tag (#182).
- The 29 store outlines kept without a floor are drawn only as background shapes, with no name, floor or tap (#182, #184).
- Added Hamilton Place, East Towne and West Town malls, filled Southdale’s missing level 2 and retained unassigned OSM polygons at Oakbrook, Glendale and Burlington (#182).
- Rebuilt the offline indoor cells bundled with the app: 8 New York area cells were missing and 3 were out of date (#182).
- Named the parking in three saved-plan test fixtures, since live plans now skip unnamed surface lots (#179, #182).
- Added OSM indoor coverage for 12 US shopping centers and Capital Region International Airport (LAN). Preserve unassigned cinema and restroom polygons inside mall boundaries (#182).
- Added partial OSM coverage for ten US malls and Quad Cities International Airport. Retain mall dining and unit polygons without assigning unknown floors, and use the Northridge retail building for its indoor plan (#182).
- Added partial OSM indoor coverage for North Point, Ridgedale and Barton Creek Square. Restored five unassigned store outlines at Lenox Square and Woodfield without assigning floors or closing corridor lines (#182).
- Added partial OSM coverage for Freehold Raceway Mall, Dulles Town Center and Park Meadows. Preserve store polygons inside malls even when their floor is unknown (#182).
- Audited 226 US indoor entries and staged 250 additional OSM features. Include indoor relations and explicit room polygons, preserve floor-tagged restroom points and normalize underscore-separated floor lists (#182).
- Added partial OSM indoor coverage for Destiny USA, Cherry Hill Mall, Eastview Mall, Mobile Regional Airport and Portland Union Station (#182).
- Give indoor stores, dining and services distinct fills and clearer walls, center badges inside mapped units, highlight the selected store, and refine the floor picker on iOS (#184).
- Added partial OSM indoor coverage for Southdale Center, Glendale Galleria and EUG, SBA, ITO, FAI, ABE, RAP and ROA (#182).
- Keep the basemap visible under point-only indoor plans and distinguish mall outline floors from nearby businesses in the inventory (#182).
- Sparse published malls can show a floor picker when separate named tenants establish multiple levels. Queens Place retains its three-anchor check (#182).
- Added partial indoor data for Kings Plaza, Natick Mall, Burlington Mall, Oakbrook Center and seven regional airports (MSN, MDT, CID, BTV, FAR, BIL, PVU) (#182).
- Added partial floor-tagged directories for Garden State Plaza, The Galleria in Houston, Lenox Square, Woodfield Mall, American Dream and Buffalo Niagara International Airport (#182).
- Refreshed CVG indoor data with floor assignments for 19 gates across nine existing cells (#182).
- Indoor imports recover numeric floors joined to another OSM tag and report skipped features with invalid floors (#182).
- Added indoor coverage for eight Southeast airports (#182). GSO includes rooms and corridors. CHS, RIC, GSP, ECP, LEX, CAE and JAN have partial gate or amenity coverage.
- Indoor floor lists open on the current floor and wait for a valid selection before appearing. Live plans skip unnamed surface lots and broken geometry without losing nearby rooms (#179).
- A live indoor plan that arrives mostly broken is asked for again instead of being kept for 14 days, and a damaged room or outline no longer replaces a good saved one (#179).
- Tapping a collapsed directions, place or search card restores its middle height. Drag up to expand it fully (#178).
- CarPlay regression coverage verifies one toll banner and no speed or red-light banners at presentation (#176).
- Added regression tests for the iPhone TOLL sign countdown and CarPlay toll banner (#176).
- Speed and red-light cameras appear as map emblems without countdown banners during iPhone and CarPlay navigation (#176). Lane guidance, speed limits and audio alerts are unchanged.
- Route swipe tests now wait for the Directions card to register its swipe area again after collapse (#173).
- On a closed iPhone Duo, swiping the route summary switches routes again after expanding Directions and bringing it back down (#173).
- Lane guidance checks nearby splits against the announced slight turn and avoids recommending an opposite arrow when Mapbox lane data conflicts (#172).
- Lane guidance on iPhone and CarPlay now recognizes verified highway splits when Apple and Mapbox place the exit up to 30 metres apart. Guidance rejects earlier forks and follows the announced turn through S-bends (#172).
- Pulls and taps on the Directions card (#166). Pulling the card or the list from Go, a mode or any other button no longer presses it, also when the finger rested on the button first, on iPhone Duo and on the regular iPhone sheet. A scrolled route list scrolls back to its top before a pull brings the card down. Pulling full-height Directions down with no route showing no longer freezes the app on the regular iPhone sheet. The privacy policy says where camera pins show: driving previews and active drives. Debug: `-WaypointDebugCameraRoutes` sets how many routes the camera preview offers. Tests: `DirectionsPullUITests`, `DirectionsPullTests`, `CameraPinsTests`.
- Pull down expanded Directions to restore the compact route card. Speed cameras appear only on driving previews and active drives (#166).
- Place cards fill the sheet after unfolding the Duo, keep their details when collapsed and reopened, and start fresh when you select another place. Add Stop retries failed details when reopened. Scrolling early or switching stops keeps reviews from replacing full details or interrupting the next card’s review load. The Debug phone preview stays centered across folds and stops polling when detached (#168).
- Navigation and mode changes (#170). Transit skips intermediate stops and keeps them for the return to Drive. Changing modes discards old route taps and stop orders. Closing Directions clears the scheduled time. Ending or replacing a trip clears stale speed and location data and cancels driving requests. Before the first GPS fix, the camera follows the route instead of staying on the preview. Debug replays give location updates back to the map.
- Transit trips and speed cameras in the manner of Apple Maps on iOS 27 (#164). **Transit map:** an itinerary lies on the muted Transit base: one flat line per ride in the operator's colour, short dashes for the walks, a ring where you board, a white bead and a name at every stop, a solid disc where you get off, the line's badge along the ride and "Q ▸ L" under the name of a transfer. What is behind you fades. An express no longer shows the local stops it runs through. **Transit guidance:** the trip card goes step by step in Apple's wording (walk to the station with the next live departures, board, exit with stops left and the next stop, transfer, walk to the door), and the map frames what is left of the leg you are on, north up, instead of following the dot. The card's live departures stop refreshing behind the lock screen and refresh on return. The step list uses the same wording, with service alerts in an amber box. **Speed cameras:** pins are amber discs with a white ring. The camera ahead gets a card under the turn banner that counts down to the camera itself, says "Now" there, turns red over the limit, goes when the camera is passed, and closes with its X or a flick up, for that place only. The card, the speed sign and the trip buttons keep clear of each other at every text size. CarPlay's banner counts down live with the phone's card and comes down with the warning. **Fix:** the map could come up without its dot, route line and Transit lines when Mapbox's "loaded" event and the first idle were both missed; it now sets itself up without them. **Boarding only at the station:** a walk is taken as a whole, however many instructions it comes in, so "Board" waits for the station rather than the first corner, the distance and time cover the whole walk, and stepping off a train starts the next walk at once. **No warning left behind:** a camera warning goes at once when its alerts, the country's rules or location access end, and by itself within seconds when fixes stop (two minutes for a car standing still in the camera's zone). **Phone-size preview:** the weather chip and the 3D button give way to a framed route, which keeps clear of the map buttons and the card. Debug launches `-WaypointDebugTransitTrip` and `-WaypointDebugCameraDrive` show both for screenshots.
- Controls line up on iPhone and on iPhone Duo closed and open, and less goes on behind the lock screen (#161). **Notices:** offline and "satellite can't load" are one notice, and Search Here, Layers and the weather step down for it instead of being covered; a transit trip says when the phone is offline. **Open Duo:** the transit and faster-route cards stop at the trip bar's width, with the map credits beside them. **Controls:** lane arrows shrink to their lanes on a wide junction; Map Modes scrolls and wraps at large text; category chips take a full 44 pt tap; Layers is centred over Directions; Browse stays between the buttons, and beside a docked card reads just "Browse"; the search-area switch moves into the page when it has no room beside the clock (large text, or opening the phone with Near you on); floor controls, guide cards and place-card buttons follow the text size; km/h limits are a red ring, as on the car's screen, not a sign in Spanish. **Background:** the transit itinerary, traffic camera and Bike share stop refreshing off screen and refresh on return, and a call cut short keeps the last departures; the compass is turned off when iOS ends location updates by itself; weather asks once at a time, not while offline, waits longer after each failure, and refreshes after 30 minutes or 10 km; a roadwork feed is parsed once per download (at most 4 feeds, 20,000 events) and an unchanged list no longer redraws the map; the widget redraws only when its minutes change. **Coming back:** the traffic camera and the itinerary's bus times are asked for again at once instead of waiting out their timers; a sheet put up while the app is in the background starts paused and loads no picture, and locking the phone pauses them with CarPlay connected too; the weather keeps its own timer, so it retries, refreshes and goes away once two hours old even when no new location arrives or a refresh is slow, and a request the phone is locked during is called off before it asks another source, then made again on return; Bike share locked while it looks up its feeds no longer goes on to download them; a slow air quality answer doesn't keep the temperature up longer; a subway board's cancelled load no longer cleans up after the one that replaced it. Tests: `WeatherScheduleTests`, `ForegroundRequestTests`, `TrafficCameraSheetTests`, `CitiBikeTests`, `LocationStreamLifecycleTests`, `RoadworkRetryTests`, `MapCreditsInsetTests`, `AccountIsolationTests`.
- More malls, airports and stations indoors, with Apple Maps' floors (#158). **Coverage:** 156 more venues mapped inside from OpenStreetMap: 53 airports (Toronto, Montréal, Mexico City, Cancún, Lima, Dubai, Kuala Lumpur, Shanghai, Nice, Manchester, Edinburgh and more), 87 malls (Dubai Mall, Yorkdale, Rideau Centre, Jewel Changi, Siam Paragon, Mall at Millenia, Kahala Mall, Mall of Berlin and more) and 16 stations (Düsseldorf, London Euston, Geneva, Nantes and more). They load from the CDN once `publish_indoor.py` has published the cells; until then the app asks OpenStreetMap. **Fixed:** the 135 venues of #148 and #150 had floor plans but were missing from the app's venue list, so they had no name on Browse, no Look Inside label and, at airports, no directory. JFK Terminal 4's Browse says Level 3, as the map and the cards do, and any airport on Mapbox's plan follows the map's floors, an open directory included when they load after its labels (#154). A mall opens on its street floor when upstairs has only somewhat more mapped, as Apple's do (Square One, Rideau Centre, VivoCity). Seven malls use the names on Apple's floor button (Yorkdale GL/UL/D3, Siam Paragon GF/MF/1F). Finland's and Estonia's ground floors are 1. A vacant unit is no longer a store named "Empty". Lima's closed terminal is left out, from a live OpenStreetMap answer too. **Data:** the Overture release the enrich script read is gone from their server; it reads 2026-12-16.0. Tests: `WorldVenuePlanTests` opens every world venue, `Scripts/test_venue_list.py`.
- Less work at launch, while browsing and in the background (#156). **Launch:** Mapbox's 66 airport badges are drawn when a map first asks for one, not before the first frame; Apple's search completer, speech recognition, the voice and the offline-map manager are made when first used; the transit files are opened when Transit is first shown. **Transit:** cities unpack one at a time, a city the map has left is dropped before its turn, bus cities ask for a 256 KB working buffer instead of 64 MB (`BusAtlas.bin` repacked, same streets), and leaving Transit or the app frees what isn't on the map. **Races:** a map whose "loaded" event got lost between two screen updates still gets its dot, route line and Transit lines, at its first rest; a floor picked by hand is no longer switched back by a directory row still waiting for its floor, a slow city's guides no longer replace the current city's, and a second "Look Inside" tap keeps its full ten seconds. Indoor reads and camera searches the map has moved past stop early. **Idle:** the Duo's reserved-area check sleeps in the background, and an airport's directory is worked out once instead of on every pass. The unused nearby search on every pan is gone. Debug builds can time all of this with `-WaypointBench`.
- Review fixes for airports, cameras and transit (#152). **Indoors:** the card of a place on Kova's own airport plan says the same floor as its row in Browse (a place on Mapbox's plan still goes by Mapbox's floor number). On a floor two terminals share, the card names the terminal the place stands in, and only the level when that can't be told. Choosing a floor in one terminal no longer blanks the next one when both open on the same floor, and the floor kept for that one is drawn, named and tapped only there. A store only Apple lists opens on the floor whose sign its address names ("Level 5" in Hong Kong is mapped floor 2) instead of being dropped as above the mall. "Level 0" and "Floor 0" in an address count where the ground floor is 0. **Cameras:** every New York site now warns only the traffic it watches: 60 had no direction and warned every approach; 55 of them have it now, 5 whose street doesn't run the way their ticket says are left out, and 2 that had been merged into their opposite number are back (3,123 → 3,120 sites). A camera for both the light and speed keeps both, and its limit, where a city lists it for only one, without passing them to another approach, also where the list's own camera gives way to a third or to one on the opposite approach. **Transit:** ways out only are no longer shown as entrances, and an exit OpenStreetMap lacks doesn't take a marked entrance beside it along (36,307 → 36,200 in 156 cities, New York 2,197 → 2,194). Tests: `MapboxIndoorTests`, `MapboxIndoorLayersTests`, `IndoorFloorNamesTests`, `OffsetFloorSignTests`, `StatedFloorTests`, `OfficialCameraMergeTests`, `RouteAwareCameraTests`, `test_speed_cameras.py`, `test_transit_atlas.py`.
- Transit, venues and cameras, refined again (#150). **Transit:** the bus routes of the same 156 cities take half the space (`BusAtlas.bin`, 14.3 MB → 7.3 MB) and unpack in about two thirds of the time; no street moved more than 1.6 m. Where two rail companies share a track both are drawn, side by side (116 km more, in cities such as London, Sapporo, Rome and Naples). The nearest bus stops are worked out only while VoiceOver is on. **Indoors:** 124 more places have their insides mapped, from OpenStreetMap: 35 airports (Narita, Kansai, Incheon, Istanbul, Doha, Delhi, Melbourne, São Paulo, Helsinki, Oslo, Dublin, Rome and more), 47 stations (Tokyo, Shinjuku, Shibuya, Osaka, Kyoto, Taipei, Birmingham New Street, Warsaw, Berlin's others and more) and 42 malls (SM Mall of Asia, Jockey Plaza, Westfield London, Yas Mall and more); they load from the CDN once its cells are published. Names in Japanese, Korean, Chinese and other scripts show in English on a phone set to a language in Latin letters. **Cameras:** South Korea's and Taiwan's national lists (32,431), and eight more cities, regions and states: Ottawa, York Region, Québec, Baltimore, Arlington, Tacoma, New South Wales and Hong Kong (1,360 → 2,160). Québec's "nord-est" and "sud-est" cameras warn only the traffic they watch. New York places 37 more sites (3,123; 21 still unplaced, from 57). Tests: `TransitAtlasTests`, `SpeedCameraBundleTests`, `IndoorFloorNamesTests`, `test_bus_atlas`, `test_transit_recolour`, `test_speed_cameras`, `test_level_fixes`.
- Transit, cameras and venues, refined (#148). **Transit:** bus routes are drawn on the Transit map in 156 cities, one dashed line per street with its route numbers, from the neighbourhood zoom in (`BusAtlas.bin`, 14 MB, offline). Coverage is only as good as OpenStreetMap's bus routes and varies widely: the middle city has about 3,300 stretches of street, but five have fewer than 100 (Hyderabad 1, Cairo 4, Santo Domingo 9, Monterrey 31, Riyadh 71). VoiceOver reads the nearest bus stops with their routes again. More lines wear their operator's colour: commuter rail 77% → 88% of track, ferries 16% → 27%; track only long-distance trains use is no longer drawn. **Cameras:** Chicago, Washington DC, Toronto, Edmonton, Calgary and Canberra come from the cities' own lists (1,360), and New York gains 54 sites (3,086). Where a list names the way it watches, only that traffic is warned: every Washington camera has its direction (283 of 283, from 138), Canberra's six that name one do (from none; its other 24 name none and warn all round), as do Calgary's last five, and Chicago's diagonal approaches are no longer rounded to north or south. Round a browsing map, a junction's lights are one pin. While a camera is being warned about, the traffic lights at its junction no longer cover the pin and its distance. **Indoors:** an airport terminal opens on its gates level, as in Apple Maps, instead of baggage claim. A mall whose car park is mapped space by space opens on its shops. Eleven more places have their insides mapped, from OpenStreetMap: Toronto Eaton Centre, Square One, Sherway Gardens, Westfield Stratford City, Meadowhall, Centro Colombo, NorteShopping, Part-Dieu, Galeria Krakowska, Złote Tarasy and Hannover's main station; they load from the CDN once its cells are published. Tests: `TransitAtlasTests`, `SpeedCameraBundleTests`, `TrafficSignalTests`, `MapboxIndoorTests`, `test_bus_atlas`, `test_transit_recolour`, `test_transit_atlas`, `test_speed_cameras`.
- Venues and floors everywhere (#144). **Coverage:** 55 more venues with their insides mapped: 20 airports (Heathrow, Gatwick, Charles de Gaulle, Orly, Schiphol, Frankfurt, Munich, Berlin, Düsseldorf, Hamburg, Zurich, Vienna, Copenhagen, Barcelona, Madrid, Changi, Haneda, Hong Kong, Sydney, Vancouver), 26 stations (Toronto Union, King's Cross St Pancras, Gare de Lyon, Berlin, Zürich and more), 6 malls and 3 halls (The O2, Little Caesars Arena, Washington's convention center), from OpenStreetMap. Moynihan Train Hall and Brookfield Place now draw their plans. Outside New York and Orlando the new plans load from the CDN once its cells are published. **Look:** stations, malls and arenas get the airports' Apple Maps look, by day and night. Food and lounge dots are a softer orange (`#E2874D`). **Floors:** a floor has one name in the floor button, its banner, the directory and the place card (the button said 0 where the directory said Level 1). Mapped signs come first (1,960 more, like Staten Island Mall's 1F and 2F), then the Oculus's C1 and C2, then the number as the country counts: the ground floor is 1 in the US and 0 in Europe. Grand Central's banner names its concourses. A numbered meeting room is no longer listed as a store. Tests: `IndoorAppleParityTests`, `VenueFloorSignsTests`, `WorldVenuePlanTests`, `test_indoor_signs.py`.
- Transit everywhere (#142). **Coverage:** 156 cities around the world ship in the app (`TransitAtlas.bin`, 2.3 MB, offline) with their subway, light rail, monorail, tram, commuter rail and ferry lines in the operators' colours (96% of metro track has one; a line without gets a plain colour by kind), 34,657 stations with their lines' badges, and 36,307 entrances, step-free ones marked. New York comes from the operators' own feeds: the subway, Staten Island Railway, LIRR, Metro-North, PATH and NYC Ferry, with NJ Transit, AirTrain and the other ferries from OpenStreetMap. The rest of Florida keeps our own tables, and everywhere else the map's rails, ferries and stations show by kind. **Map:** lines sharing a corridor lie side by side, stations have beads, then badges ("A C E"), then names, entrances and bus stops with their routes appear on the street, and neighbourhood names make way. All of it is map layers instead of a view per station, so it moves with the map. Tapping a station opens its card, and VoiceOver can reach the ones in view. `GeoGrid` is gone with the old overlay. [How it is built](docs/TRANSIT.md). Tests: `TransitAtlasTests`, `TransitBadgeTests`, `TransitMapModelTests`, `Scripts/test_transit_atlas.py`.
- Speed and red-light cameras everywhere (#139). **Coverage:** 69,839 cameras from OpenStreetMap worldwide and 3,032 New York City sites (OSM has 82) ship in the app, so they work offline and before the first lookup answers; the live OSM and Kova lookups still add to them. NYC sites are worked out from the city's own ticket counts and street centerline. Cameras in countries where warning drivers is illegal are not in the file. **Pins:** crisp round pins (camera, red light, both, average speed) with the limit on a plate, shown while browsing the driving, explore and satellite maps up close, along the previewed route and on the drive, above the route line. Browsing sends nothing. **Warnings:** follow the route, so a camera on a cross street, or a New York one watching the other direction, stays quiet, and a junction with several cameras warns once. Data notes: [OPEN_MAP_DATA](docs/OPEN_MAP_DATA.md). Tests: `SpeedCameraBundleTests`, `SpeedCameraFallbackTests`, `RouteAwareCameraTests`, `CameraPinsTests`, `test_speed_cameras.py`.
- JFK, LaGuardia and Newark indoors look and work like Apple Maps, by night and by day (#137). **Plan:** colours sampled from Apple's live maps: slate units in lighter concourses with a bright outline at night, pale grey units in white concourses by day, dusty rose checkpoints, purple restrooms, shaded back rooms, and thin pale lines between units (gaps by day). The shown floor has its own outline, with the parts of the building not on it in grey. The navy (or pale blue) ground covers only the airport's own grounds, so the city around keeps its colours, and jet bridges and service roads are off the stands; when the plan opens, roads turn flat grey with a soft edge and the buildings around it slate, where the map had them near black. Newark's checkpoints were hidden under the concourse they stand in; they now lie on top, and the way out past one is a walkway. Lounges are rooms, not corridor. **Labels:** flat mustard gate plates of Apple's size, shown from further out too, with "Look Inside"; shaded badges with dark glyphs at night (white on restrooms) and white by day, and a glyph for more kinds (men's, women's, bar, coffee, books, clothes, electronics); "Security Checkpoint" under a hand. **Controls:** the floor button is at the right edge under the compass, which stays up as a dial while floors are offered. **Places:** a tapped place gets Apple's large balloon, with the names around it making way, and a card with its name centred, "JFK Terminal 4, Level 3" under it, and a row of round buttons; a gate's says "Gate 42". **Floors:** a floor with `level:ref` goes by its sign in the floor button, banner and directory: "3A", not "3.5". Where the data has no sign, the gate floors of LaGuardia's Terminal B and Newark's Terminal C go by Apple's "AL" and "L2". Signs that count differently from OpenStreetMap are used only when every floor has one, and the directory never counts past a sign. Tests: `IndoorFloorNamesTests`, `MapboxIndoorLayersTests`, `IndoorPlanLayersTests`.
- Follow-ups from the airport and smoothness reviews (#131, #133, #135). **Indoors:** an ATM that Apple lists opens the same plain card as any other, with no Google lookup and nothing added to Recents, a bank's own ("Chase ATM") included. Floor plans no longer pile up in memory: past 64 cells off screen the longest unused are let go, and on a memory warning all of them are, never the ones on screen (at an airport, the whole airport); a plan let go comes back from the bundle or disk. **Map:** ending a trip comes back to you even with a flight to a directory place still in the air, which the map now stops rather than letting it land later; the location and whole-route buttons stop one too. Look Around tapped while the map still coasts opens the street under it, not the last one it rested on. A late Siri answer stays out of the way of a place opened and closed since it was asked. **Touch and motion:** guide pins and the guide strip's close button are 44 pt targets, and a photo pulled down goes back without animating under Reduce Motion. **Data:** the live speed-limit lookup skips a road with impossible coordinates, and `Scripts/nyc_airport_sync.py` skips an outline sent with a missing point, keeping the copy already in the cells.
- Smoother map, cards and drives, and fewer ways to crash (#132). **Camera:** 3D, compass and location buttons start from where the map is now, or where a flight is taking it, instead of pulling it back to where it last rested; button moves ease out and route framing eases both ways (they were linear); a flight's length is worked out once; a tap no longer counts as moving the map, which let go of the car for ten seconds on a drive. **Gestures:** the closed Duo's card leaves at the speed of the finger, gives at its limits and recovers from a cancelled pull; map buttons keep hold of the sheet's edge; swiping between routes no longer blocks scrolling, the sheet or the row of facts; the trip bar follows a pull and stays open while its list scrolls; zoomed photos can be dragged without turning the page. **Fixes:** a place opened from the You or Discover tab no longer comes up as an empty card; a stop still being looked up isn't added to another route; a repeated trip's route and an opened guide stay framed; ending a trip comes back to you, north up at street level, where a long route's framing could leave the map miles away over open water; "Resume Trip?" is offered again after a crash, not over directions just asked for, and takes the map straight back to the drive; a place flight no longer lands on top of a route that arrived first; Browse, Look Around and traffic cameras open with a card up or on a drive; a second tap on Go no longer restarts the trip without its stops; slow lookups (search, Add Stop, Siri, the car's Add Stop) no longer replace a newer choice; a place card doesn't wait for Look Around or show the last place's Apple card; one mall's shops don't stay in the next one's directory. **Crashes:** impossible floors and speed limits in OpenStreetMap ("1e20", a 20-digit limit) and roads with a point off the globe are ignored. **Less work:** new traffic recolours the route in place, the car's line changes with a reroute at once, speed-limit tables unpack off the main thread, indoor places are compared only with those of the same name, trees and houses load once at launch, and place searches stop while the car has the map. Bigger close buttons, press feedback on Go, End Route and photo cards, and Reduce Motion respected in more places.
- JFK, LaGuardia and Newark indoors (#129). **Data:** the offline cells match OpenStreetMap as of 2026-12-22 (`Scripts/nyc_airport_sync.py`): 356 more eateries, shops, restrooms and services, terminal bus stops with their routes, AirTrain and rail network names, and JFK's demolished Terminal 7 gone. A place OSM gives no floor is listed under its terminal with no level, and never drawn on a floor. **Directory:** covers every terminal from wherever you are in the airport, the one on screen first, with chips for kinds, a terminal menu, gates in counting order, and searches like "coffee t4" or "m60". Bus stops, AirTrain stops and curbs are listed under the terminal they're named for, and a second shop of the same name nearby keeps its own row: an Apple listing stands for the nearest mapped one (Terminal 4's two Eatalys stay two). **Map:** floors cross-fade, gates are yellow plates, places are badges that come in by importance as you zoom (checkpoints and check-in, then shops, restrooms, services, lifts), and the floor button shows only while the plan is visibly drawn. The floor button lists every floor: Newark's "M", where all of Terminal B's and most of C's gates are, and LaGuardia's "3A" were missing. Picking a gate or shop in the directory opens the floor Mapbox has it on, not OpenStreetMap's number for it. Security checkpoints and baggage claim halls are on the plan, and check-in desks, lounges, baggage offices, taxis, shuttles, hotels, ATMs and first aid have badges of their own instead of a train or a grey ring. "Look Inside" goes as the plan comes in. Tapping or picking a place on a plan stays in the terminal, at the zoom, turn and tilt you had, with the place clear of its card, instead of flying out to 1,200 m. Restrooms, gates, lifts and checkpoints get a plain card with no lookup, also when reopened from Favorites or a collection, and stay out of Recents (a Newark restroom showed NJ Transit's website). In 3D the terminal block clears as you step in, so the rooms show. [Sources, counts and gaps](docs/OPEN_MAP_DATA.md). Tests: `NYCAirportDirectoryTests`, `MapboxIndoorLayersTests`, `MapboxIndoorTests`, `MapboxIndoorSelectionTests`, `test_indoor_nyc_airport_sync.py`.
- Security and privacy hardening (#115). The `enabled` column on `incident_feeds` and `venues` is now a working remote kill switch: disabled rows are downloaded and switch a bundled feed or venue off, including in the disk copy. The three `lane-guidance-*` caches belong to the open account, are cleared at sign-out, and drop writes that started under another account. NYC DOT cameras with coordinates off the globe are dropped instead of crashing the area check. `NetworkMonitor.isOffline` sits behind a lock. Map-matching and road lookups use an ephemeral session with no URL cache or cookies. The six Supabase REST callers share `SupabaseBackend.configuredAnonKey`, which refuses `sb_secret_` and `service_role` keys at runtime, and they omit `Authorization: Bearer` for `sb_publishable_` keys. Three error and URL logs are now private. Sign in with Apple's re-confirmation sheet has a presentation anchor and retains its controller, the Google sign-in presenter and that anchor always come from the phone's window scene even with CarPlay connected, and CarPlay's observation loops stop after teardown. Tests: `RemoteKillSwitchTests`, `AuditPrivacyTests`.
- The phone keeps one location stream, owned by the map's view model: coming back to Explore no longer starts another one beside it, a driving trip no longer leaves an `.otherNavigation` stream running next to `.automotiveNavigation`, and tracking keeps going while another tab shows. The dot and follow camera glide again after a tab round trip instead of freezing until the app was backgrounded (#117). Tests: `LocationStreamLifecycleTests`.
- Driving guidance follows the snapped puck through GPS noise, shows the final instruction at arrival even when parking before a turn or losing GPS in a garage, and retains the street name while a new lookup is pending (#111).
- Driving (#111) shows maneuver distance from the start and after rerouting, tracks distance while off route, waits for turns before changing streets, and reuses camera markers. Debug builds warn about missing Mapbox credentials.
- Less work per GPS fix on a drive (#119): the speed-limit prefetch no longer asks again on every fix in the last 2 km (or on a whole drive shorter than that). It stops once the table reaches the destination, backs off after empty answers, starts over on a new route line (the car's own reroutes included), and builds the route slice only when due. The drive's once-a-fix route pieces, which the map never drew, aren't built any more. Traffic signals, the live route line and the car's Dashboard recognise an unchanged route by its geometry revision instead of comparing every point, and the puck's path ahead is sliced straight from the route. Tests: `RouteWorkPerFixTests`.
- Dynamic indoor zoom: the map goes inside a venue at 1,400 m camera distance and comes back out only past 1,750 m, judged the same way for live and settled camera updates. An entered venue is kept until the camera is 1.3× its radius away. A shown floor plan is kept until another building is more than 40 m nearer or the camera is 1.3× the selection radius away, so panning along the wall between terminals keeps the plan and a chosen floor. A directory pick the camera has reached takes priority over the plan already shown, even just inside the next terminal and even when the row's floor is missing or guessed. Those switch buildings but open on the terminal's default floor, never the guess. The floor picker follows the plan's actual fade, using the Mapbox zoom for the camera's latitude and the map's own height (reported by `MapboxMapSurface`, safe areas included): it shows 20% of the way into the fade and hides at 5%, while the plan and its floor stay loaded through the distance hysteresis. Tests: `IndoorZoomGateTests`.
- Offline NYC search and place cards now cover 103,243 listings, including Foursquare OS Places via Overture. The index retains existing OSM hours and records the source of each added contact.
- Traffic lights and stop signs are matched to the route off the main thread, looking only at the route segments near each one (`RouteSegmentIndex`, exactly the same 18 m answer as the whole-line match). A match that finishes after the route or the areas changed is dropped, and driving back into an area already held no longer matches again. The newest fetch's copy of a light wins wherever areas overlap. Overpass signal replies and the large speed-limit replies (Overpass road geometry, NYC DOT centrelines, Kova state rows) are decoded off the main thread too (#121). Tests: `TrafficSignalMatchingTests`.
- Added explicit temporary NYC Mapbox POI lookup, rights-checked IMDF staging and directory reuse notes (#79). Live search is Debug builds only for now: behind `FeatureFlags.liveSearch`, off in Release (TestFlight, App Store), so Release never makes billed Mapbox Search Box requests even with `MBXAccessToken` present. Malformed Search Box features are skipped instead of failing the response, and a feature without a name shows its address. `venue_submission.py` rejects a feature whose `properties` is missing or not an object with `ValueError`. English and Spanish strings for the live search rows; `PRIVACY_LABEL.md` discloses that live search sends query text directly to Mapbox.
- Live Share ETA during iOS navigation (#73), Debug builds only for now: behind `FeatureFlags.liveETA`, off in Release (TestFlight, App Store) until its backend is live. It needs the `create_eta`/`update_eta` RPCs and `eta_shares` table from kova-web PR #52 (a Supabase migration not yet applied) and the app.kovamaps.com/eta.html viewer; flip the flag on once both are deployed. With the flag off, Release shows only Share ETA and never creates, refreshes or revokes a link. For signed-in users, links show only the arrival estimate, refresh about once a minute and stop on arrival or route end. Offline stops retry independently while you share a new link. If the ETA reaches the original expiry, Kova prompts you to share again. A refresh asked for within ten seconds of the last write waits for the minute tick instead of hitting the server cooldown, and sign-out waits at most three seconds for the stop. Share ETA Once remains available. English and Spanish Live ETA messages use the shared localization path.
- The map and the glide never run faster than the rate they ask for: the ceiling is now the preferred rate (60 while following, in Low Power Mode or warm, 30 hot, 20 hot with a car connected), where before it reached 120 (30 with a car). In Satellite mode the rate follows heat and Low Power Mode straight away. The glide pauses only when nothing has moved, measured per second rather than per frame (the same on a 30, 60 or 120 Hz screen), and only after the camera reaches its target, rather than stopping short at 120 Hz (#123). Tests: `SmoothNavigationTests`, `MapboxRenderingPolicyTests`, `MapboxGlideIdleTests`.
- Search → Departures (#67): a Departures chip leads the chip row on the full-screen search page (`WaypointSearchScreen`) and opens a board of nearby MTA subway and bus predictions without planning a route; `SearchSheet` is unchanged. Choose a stop and line near your location or the map center. Stale feeds and unavailable Bus Time are labeled without substituting scheduled times. The subway board shows each train's next served stop and skips unassigned, cancelled and skipped trains the same way ride predictions do. The bus board reads both Bus Time's direct SIRI reply and the trimmed one from Kova's proxy (`KOVA_SERVICE_ROUTE = proxy`): it no longer needs a reply timestamp (the newest vehicle report or the fetch time stands in), a destination (a row without one shows only line and time) or a departure time (expected arrival is used); a bus whose last position report is over three minutes old is dropped on its own instead of marking the whole board out of date; visits that can't be read show as unavailable rather than "No upcoming departures"; a direct build without an MTA key says Bus Time isn't configured. SIRI v2's array-valued `DestinationName` (and any other shape of the board's new fields) can no longer fail the ride ETA's decode. Each board fetch uses Bus Time's no-cache session settings with a 12 s limit. English and Spanish departures strings, including the chip's VoiceOver hint, share one resource table with recent trips and live ETA. Tests: `NearbyTransitTests` (direct and proxy fixtures, per-bus staleness, unreadable visits, destination shapes), `MTABusRealtimeTests.testRideETADecodesTheDirectAndProxyShapes`, `DirectTransportTests.testEachBusFetchSessionKeepsNothingAndGivesUpAfter12Seconds`.
- Release builds can no longer ship on the proxy by accident or with an unapproved key: `Scripts/check-release-secrets.sh` refuses `KOVA_SERVICE_ROUTE` direct or blank (also never set, as on Xcode Cloud) without the allowlisted Google key, and any other route value; it reads only the committed `Scripts/allowed-client-keys.txt` (no `KOVA_ALLOWED_KEYS` override) and allows only `GOOGLE_PLACES_API_KEY` and `MTA_BUS_TIME_API_KEY` there. The app logs an unknown route, direct MTA calls use a session that caches nothing, and comments no longer say the app holds no key (#104).
- Backgrounding no longer rewrites caches that haven't changed: each cache writes only when its entries differ from its file, and keeps trying after a failed write. On a memory warning, caches already saved to disk and unused for a minute free their memory and reload on next use, without writing anything. The trip in progress is saved off the main thread, in strict order with clearing it. The CarPlay Dashboard map follows the car map's thermal frame rate (30 fps, 20 when hot) instead of a fixed 30 (#125). Tests: `DiskCacheDirtyTrackingTests`, `ActiveTripDiskOrderTests`, `CarPlayDashboardFrameRateTests`.
- Google Places, Google Routes (transit and bike) and MTA live buses work again: the app calls them directly with the restricted keys build 87 used, because the deployed Kova server doesn't have the proxy routes yet (build 88 got 404s). `KOVA_SERVICE_ROUTE = proxy` in `Secrets.xcconfig` switches back to Kova's proxy, whose code is unchanged. `Scripts/check-release-secrets.sh` now allows exactly the keys fingerprinted in `Scripts/allowed-client-keys.txt` and still refuses any other.
- Offline airport data now includes JFK Terminal 6, a JFK security checkpoint, Newark baggage claim, three indoor pet relief areas and 342 jet bridges across JFK, LaGuardia and Newark. At these three airports the directory selects only reported gate floors and leaves inferred ones unconfirmed; floor lists everywhere are unchanged. [Coverage and attribution](docs/OPEN_MAP_DATA.md).
- Less work on every location fix: the map screen no longer re-runs itself just to update the directions origin, check for venue arrival or show the driving puck, and roadwork announces only real changes. The puck's heading cone moves in 5° steps and swaps its image instead of rebuilding the puck's layers. The compass needle turns the short way through south. The map modes card gets its subway colors without loading the subway lines, and Discover shares one location manager (#127). Tests: `MapScreenPerFixTests`, `MapboxPuckStateTests`.
- Refresh the indoor empty-cell bundle date (`IndoorEmptyCells.json`, 2026-12-17) after merging `experiment/mapbox-2` into the airport coverage branch (#75). No cells changed.
- The Android app moved to its own repository, `kovamaps/kova-maps-android`, with its history, release tags and the `android/google-cost` branch (#83). `android/`, its release-secrets workflow and its `.gitignore` entries are removed here; AGENTS.md, `docs/google-cost.md`, the PR template and the issue forms point to the new repo.
- Hide the Uber/Lyft Ride tab from Release builds (TestFlight, App Store) behind `FeatureFlags.rideHailing`, which is on only in Debug. Release has no Ride tab, no ride country or installed-app lookups and no `uber`/`lyft` query schemes; anything asking for Ride opens Drive (#101).
- Discard unowned road caches, stop dismissed voice searches, expire stale detours and keep destinations out of fallback Live Activity instructions (#97).
- Declare boot time and reject missing Supabase configuration before release (#85).
- Driver Alerts (#61). In Navigation & Voice, the renamed **Driver Alerts** section explains which warnings appear on the map, when Voice Guidance speaks them and what location data leaves the phone. Camera and toll lookups send the surrounding area (about 6 km across) to OpenStreetMap’s Overpass servers and Kova’s server. Map and routing services may receive precise location.
  - Speed camera, red-light camera and speed trap warnings pause in France and its overseas departments, Germany, Switzerland, Austria, Belgium, Luxembourg, Slovakia, Turkey, Cyprus, and Bosnia and Herzegovina (`CameraWarningLaw`). The app hides enforcement markers and the Speed Trap reporting option, withdraws phone and CarPlay warnings and notifications, and drops queued enforcement speech. Tolls, traffic webcams and turn guidance are unaffected. Shared speed trap warnings follow the Speed Cameras switch. Reporting depends only on the country.
  - During a trip, Kova uses accepted location fixes to determine the country and place speed trap reports. Near a restricted country, Apple’s reverse geocoder checks the location. The footer explains the pause while the country is uncertain. A confirmed restriction hides the switch and preserves its setting for later. The device region is used only without a fix.
  - Kova trusts an answer permitting warnings for 1 km and one restricting them for 2 km. Kova requests a new answer after 300 m, at most every 10 s. It retries failures sooner near the edge of coverage, abandons an unanswered request after 15 s and skips vague fixes.
  - `docs/privacy.md` covers Kova’s Google relay, area lookups, reports and install check-ins, Mapbox tiles, telemetry and Map Matching traces, NYC DOT webcams, and the timing and retention of speed trap reports. `PRIVACY_LABEL.md` and `PrivacyInfo.xcprivacy` declare Precise Location and Device ID linked when signed in. The unpublished App Store draft in `docs/DRIVER_ALERTS_APP_STORE_DRAFT.md` stays off the policy site.
- Restore trip guidance on resume and CarPlay, cancel obsolete reroutes and require corroboration for remote detours (#87).
- Airport arrivals: a drive to an airport that ends too far from it for the parking prompt (an off-site lot, or an early end) saves the car where it is, as any drive does.
- The airport parking prompt now appears while CarPlay has the map and survives reopening the app. It holds a tentative pin for nearby lots until you choose parking or drop-off. Cancelling keeps the previous pin. Gate search shows when it’s loading and uses the same floor numbers as Browse. Walking back to the car no longer changes the next trip’s mode (#59).
- Guard voice input, CarPlay callbacks, map and photo data, tree tiles and stale bus arrivals (#88).
- Live transfer check matches subway legs labelled "Metro" as well as "Subway", like the rest of the transit code.
- Ignore superseded search and transit work, retry offline feeds and protect background cache writes and diagnostics (#90).
- Connection Lab follows the same assigned subway train through delays, early departures, brief outages and app interruptions. Only the selected route refreshes, once per MTA feed. Transfer estimates continue during the walk and label scheduled arrivals when the inbound train can’t be confirmed after boarding. Same-name stations with different IDs no longer imply a zero-minute walk.
- Elevator outages: a phone clock up to five minutes behind the MTA server no longer hides every report as unavailable (was 30 s).
- NYC subway elevator warnings now check the lines served at each station and skip elevators with a backup. While a subway route is shown, the app checks equipment outages every five minutes and keeps the last report for up to ten minutes if a refresh fails. Incomplete reports no longer suggest alternatives. The itinerary still shows line and station alerts independently (#56).
- PR #53 review fixes. On the closed Duo's inline card a pull again takes priority over every button in the card, so a pull that starts on a ride row, a mode, a route chip or an Add Stop suggestion no longer taps it; a mostly sideways pull that starts on the route hero still switches routes (`RouteSwipeRegion`). The stops editor's open state lives on `DirectionsViewModel` (`showsStopEditor`), so swapping the card for the Add Stop picker and back, or rebuilding it, keeps the editor as it was left; adding a stop opens it. A full swipe on a saved place in You removes it again. UI tests (`-WaypointDebugFreshState`) keep signed-out favorites and recents in a local suite emptied at each launch instead of iCloud, so a failed run can't leave a starred place on the owner's devices. The location prompt gets 8 s on a run's first launch and an interruption monitor after that. Tests: `test22_pullStartingOnADirectionsButtonDoesNotTapIt`, `DebugFreshStateTests`, `RideHailingTests.theStopsEditorKeepsItsStateAcrossCardRebuilds`.
- Swipe left on a saved place in You to edit its name, emoji, color or Home/Work shortcut. The row shows the saved icon and color. Directions keeps the stops editor open after adding a stop and announces the stop count to VoiceOver. On phones with an inline card, swiping sideways switches routes without moving the card vertically. The sheet handle no longer intercepts taps near Close, and the single-photo viewer exposes the correct Close target. Updated iOS UI coverage with local guide and photo data for tests that cannot call Google (#52).
- Transit detail sheet fills from data the app already has, and hides what it doesn't. Walks were paired with rides by position (`zip`), but Google sends a walk as one step per instruction, so the first walk showed one instruction's minute ("About 1 min" for a 4 min walk), a transfer walk was labelled "Walk to destination", and the walk from the last stop was dropped. That short walk also made "Leave now · catch the train in N min" pick a train the rider couldn't reach. Legs are now built in travel order from the steps (`TransitItinerary.legs`), each walk's instructions added up, the final walk kept. New: a trip header (duration, departure and arrival times, transfers, fare), "Toward" on the headsign, the operator line from Google's own vehicle name and agency (already in the response, now decoded), "Transfer to the 4" for later rides, walk titles that name the next stop, an arrival time on the Arrive row, and a chevron on the expandable stop list. The fare read only Google's `units`, so NYC's $2.90 showed as $2.00; it now adds `nanos` (`GoogleTransitService.fareText`) and appears once instead of on every ride. Each MTA ride loads its own line's alerts, where the first ride's alerts and live times used to repeat on every ride; live departures stay on the first ride only. Departure chips no longer say "On time", which no feed reports; they show the clock time, or "2 stops away" for a bus. Rows with no name or time are left out. VoiceOver: each row reads as one sentence, the line badge says "Subway line 2", the stop list button reads "Ride 11 stops, 21 minutes" with its state, and each stop and chip has its own label. Dynamic Type: the badge and the ride line scale, and the ride header wraps instead of truncating at accessibility sizes. Debug builds open the sheet on a recorded Routes response with `-WaypointDebugTransitSheet subway|bus`, for simulator screenshots without a Google call. Tests: `TransitItineraryTests`. Review follow-up: the live feeds restart when a reroute brings new rides into the open sheet; one refresh fetches the MTA alerts feed once and hands it to each later ride (two requests per refresh whatever the number of rides; later rides fetch no departures); "Service alerts unavailable" shows once; a trip that starts at the station still gets the catch-the-train cue ("2 min to enter"); fares use the currency's own symbol and decimals; VoiceOver says "1 minute".
- Smoother map (KIIE-10). `MapScreen.body` (about 4,950 lines) re-ran on every compass sample, map-rotation step, sheet-drag step and GPS fix, because it read the live heading, bearing, sheet height and drag offset itself. Those reads now live in small child views and `@Observable` holders (`ObservedChange`, `LiveMapBearing`, `LiveLength`, `LiveCompassRoseButton`, `SheetFollowingPadding`, `InlineCardFrame`); the screen reads only Bools that flip at thresholds (`mapIsRotated`, `sheetLeavesMapRoom`). The puck reaches the Mapbox surface as a closure watched by a child view. `LocationManager` writes heading, accuracy and authorization only when they change, and `IndoorViewModel` re-checks the nearby-report distance in an unobserved `latestCenter` and publishes only the yes/no. Behind the full-height search page (compact layout) and the large search sheet the map draws at 30 fps (`MapScreen.coveredMapFrameRateCap`, `MapboxFrameRate.map`/`.glide`); a full-height card docked beside the map on a wide window and navigation are never capped. Transit directory responses, tree-cover tiles and the MTA station/bus-stop indexes decode off the main thread; the NYC indexes are pre-built (at user-initiated priority, since the map may wait on them) when systemwide transit is shown near New York. Release simulator traces (20 s): rotating went from 186 to 3 MapScreen bodies and 44,000 to 1,600 view-body evaluations; dragging the place card from about 895 to 35 bodies and main-thread time from about 9.6 s to 4.6 s; a GPS walk from 82 to 30 bodies and 48 to 15 busy frames; the covered page plus GPS from about 4.1 s to 2.6–3.1 s main-thread time. Tests: `SmoothNavigationTests`, `AirportPlanOwnershipTests.testAFarMapboxReportCountsAsNone`.
- Offline NYC mall maps add City Point and Queens Place with 16 floor-tagged stores and food venues, three repair kiosks and adjoining cells at Staten Island Mall, plus an elevator at Atlantic Terminal. See [the OSM audit](docs/NYC_MALLS.md).
- Drag a stop’s grip onto another stop to reorder a trip at either sheet height. Drag the sheet handle to resize it. Releasing outside the stops keeps the original order.
- PR #54 review fixes. The grip is a plain drag handle: the Move Up/Move Down menu that shared its touch (and could steal it or move a stop by accident) is gone, and Move Up and Move Down are in each stop row's context menu (touch and hold) and its VoiceOver actions. The grip reads "Reorder Bakery" with no hint that promised a tap. On the closed iPhone Duo's inline card the card's pull takes every touch below full height, so it now asks `StopGripRegion` whether the pull began on a grip and, if so, drags the stop and leaves the card where it is; at full height the grip's own pan holds the card's scroll view. A stop dropped on My Location becomes the first stop, on the destination the last, and the target row is highlighted while the finger is over it; near the top or bottom of the scrolling card the list scrolls along. One drop calls `moveStops` once and recalculates once; `moveStops` ignores offsets outside the stops and moves that leave the order unchanged. Fixed, pre-existing: Optimize Stop Order applied an order worked out before its `await` to the stops as they were afterwards, so removing or moving a stop meanwhile scrambled the list or crashed on an index past its end; the result is now dropped when the stops changed. Debug builds add stops with `-WaypointDebugStops "Bakery,Pharmacy"` alongside `-WaypointDebugRideDestination`, for screenshots. Tests: `StopReorderTests`.
- Bound local caches, clear driving traces and reports on account changes, round weather requests and validate external links (#89).
- Share Install Count now also covers searches and directions: turned off, Google proxy calls (Places, Routes, Ask Kova) carry no `x-kova-install` header and no install ID is created for them (`InstallIdentity.proxyID`); the proxy then budgets them by network alone. The Privacy & Data footer now describes the hourly foreground check-in, the UTC offset (not the time zone or location), the account ID when signed in and the proxy ID; this wording supersedes PR #45's. The check-in's UTC offset is read from the system time zone as it is at that moment (`NSTimeZone.resetSystemTimeZone()`), so a zone change while the app was in the background is not missed. Using Kova from CarPlay alone now checks in too: the CarPlay scene refreshes Tower's config (and the hourly check-in) when it connects and when it comes to the foreground, as Android Auto does. A failed check-in is still tried again at every foreground. Tests: `GoogleProxyTests`, `HourlyCheckInTests`.
- iOS Mapbox — Organize places in multiple named collections from place cards, Search and You. Collections stay in this device's storage (never iCloud or the server), separate for guests and each account. Signing out hides an account's collections until it signs in again on this device; deleting the account from this device erases them. Favorites, Home and Work are unchanged.
- Collections review fixes (PR #66). A bike dock saved to a collection reopens as a dock (it lost `isBikeStation`, so it opened as a generic place with a Google lookup). A place card finds its collection entry by the star's rule (`PlaceIdentity.starMatch`), so a place saved from a map tap and opened again from Search shows as included rather than saving a second copy. The sheet reads the lists once, when it opens, not on every redraw of the card behind it. A place picked from a collection opens after the sheet has closed, so Search and You close cleanly. Deleting a collection returns to the list instead of closing the sheet. Parked-car cards have no Save to collections button. Names are trimmed to 60 characters. VoiceOver no longer reads the empty state's folder as "Move". Tests: `AccountIsolationTests.testCollectionSnapshotsKeepBikeDocksAndMatchLikeTheStar`, `testCollectionNamesAreTrimmedAndCapped`.
- Limit standalone feedback, screenshot names, sync payloads and speed queries. Require MFA for admin access (#86).
- Tower usage heatmap, phase 2: the app checks in at launch and every time it comes back to the foreground, at most once per UTC clock hour per install (`HourlyCheckIn`), so an app used through the day counts in each hour it is opened, not only its launch hour. The check-in goes to `report_client_hour` with the same body as before plus the phone's UTC offset in minutes east (`utc_offset_minutes`); a database without that function (PostgREST `PGRST202`) gets `report_client` instead for the rest of the run. The hour is marked only after Tower takes the check-in, so a failed one retries at the next foreground, and a launch and foreground arriving together send one request. Settings → Privacy & Data → Share Install Count still turns every check-in off; config and messages load either way. Tests: `HourlyCheckInTests`, `HourlyCheckInWireTests`.
- Offline NYC search adds 43,119 OpenStreetMap places across all five boroughs (#108). Place cards show mapped hours, phone (as +1 718-513-2547), website and wheelchair access when available; the Wheelchair access row is left out when OpenStreetMap has no tag. The card's attribution date comes from the data (`PRAGMA user_version`, the snapshot's YYYYMMDD). Settings → About → Acknowledgements → OpenStreetMap names `NYCPlaces.sqlite` as an ODbL derivative database next to the indoor files and offers it through the share sheet, in English and Spanish; the notice leaves out the place count so it cannot go stale when the data is rebuilt. Tests: `NYCPlacesTests` (including the Call button's `tel:` link), `DataLicenceTests.testOfflinePlacesDatabaseIsNamedAndOffered` (including the Spanish notice).
- NYC subway directions flag current MTA elevator outages at boarding, transfers and exits before Start journey. Riders can switch to another returned route that avoids flagged stops. Missing or stale data is marked unavailable, and step-free access is unverified (#55). Station names must match uniquely on the line. Equipment mappings refresh every six hours while outages refresh independently.
- `supabase/schema.sql` applies on hosted Supabase (#43). `kova_private.forget_account_feedback` and `public.authorize_account_deletion` were declared with `set request.jwt.claims/claim/claim.sub = ''`, which only a superuser may put on a function; hosted Supabase's `postgres` is not one, so the SQL editor stopped with 42501 "permission denied to set parameter". Both now clear the claims with `set_config` in the body and put the caller's back on return (a failure rolls them back), so behaviour is unchanged. `forget_account_feedback` stays byte for byte the same as Tower's 0027 (kova-admin#3). New `supabase/tests/hosted_role.sql` re-declares every function `SET` clause as a non-superuser (with a canary of the old clause), run by `schema_compatibility.sh` on iOS alone and over Tower 0027; `schema_compatibility.sql` checks `authorize_account_deletion` restores the caller's claims.
- Transit Live Activities show the current line and exit on the Lock Screen and Dynamic Island. A complete station match adds stops left and a one-time “Get off next” alert per ride. Transfer counts exclude later legs. With GPS lost underground, scheduled exit reminders are labeled as estimates. Review follow-up (PR #57): without a usable fix for 45 s (vague cell or Wi-Fi fixes don't count; `NavigationViewModel.lastUsableFix`), the trip is placed by the timetable: walking into a station moves on to the ride once its scheduled departure has passed, and an underground transfer moves on to the next ride (`currentTransitSegment`, re-checked every 5 s by `MapScreen`). A stop count or next stop is shown only from a fresh fix. Each ride gets one estimated and one observed alert, kept apart, so a timetable warning no longer silences a later “Get off next”; rides are keyed by line, exit and scheduled arrival (`RideKey`), so a reroute that renumbers the legs doesn't alert twice. The exit reminder no longer needs the Live Activity, follows Turn Notifications (as the Live Activity alerts now do), looks up permission only when setting a reminder, and not again for a ride it was refused for (a lookup that times out still sets it), is Time Sensitive, shows as a banner with the app open (`ForegroundNotificationPresenter`, which passes every other notification to any earlier delegate), and is cleared at launch with any turn notification a killed run left (`NavigationNotificationService.clearLeftovers`). Ride times are parsed once per route. Express rides, whose stops differ from the line's stop list, get no stop count and no “Get off next”, only the underground estimate. Tests: `TransitProgressTests`.
- Android edition joins the Mapbox mainline in `android/` (PR #32, with its security hardening that passed Opus 9.2). `supabase/schema.sql` stays the canonical iOS schema, which already holds the Android standalone file's sync contract and reporter-id masking; `.gitignore` keeps both editions' entries.
- Connection Lab checks upcoming NYC subway transfers against fresh MTA train predictions. It shows time left after the itinerary walk and a two-minute platform allowance. The separate delay simulation still works offline. Fresh arrival estimates can follow the same train after boarding. The shared trip decoder distinguishes the next served station from the requested exit.
- Removed dead code: 12 functions, 4 views and a private shape nothing called (old Google photo stub, unused NavigationPuck/UserLocationDot/CurrentSpeedReadout, a never-wired map-feature tap path, and others). `NavigationPuck.swift` is renamed `SpeedLimitSign.swift` for the one view still in it. No behavior change.
- After ending a drive at a listed airport on iPhone or CarPlay, choose parking or drop-off on the phone and select a mapped gate to see its terminal location. Search shows the return pin without sending it to CarPlay. Drop-off and cancellation keep the previous pin (#59). A delayed parking choice saves the fix and time captured at arrival, provided the account and parking preference still allow it.
- GitHub checks run with read-only permissions, time limits and one run per branch; the Deno job also type-checks every deployed edge function and fails if its tests go missing. SECURITY.md says how to report a problem while the repo is private; CONTRIBUTING.md points to AGENTS.md for the workflow and gives runnable test commands.
- GitHub setup: issue templates (bug, feature), a pull request template, a Checks workflow that runs the Python data-script and Deno edge-function tests on every PR, CONTRIBUTING.md, SECURITY.md, and AGENTS.md/CLAUDE.md with the issue → PR → merge workflow every agent follows.
- README: merged the new product homepage from `experiment/mapbox-2` with build 85's notes (no Google or MTA key in the app, the Ride tab hand-off, and the database rollout order, now under "Server setup and rollout").
- Expand Bike share in iOS Discover or map search around New York to see nearby stations, classic bikes, e-bikes and available docks. The list skips removed stations and hides outdated counts. Saved stations reopen at the dock for directions. Distances are calculated on device using the open Lyft GBFS feed. Status refreshes every three minutes while open, and the station directory is cached for a day.
- Security review of build 85, round 17 follow-up (Opus 9.1/10, L-1): the guest import's same-spot skip fills a full address only when the account copy has the same underlying title as well as the same shown name, so two streets sharing one custom name ("Mom's") no longer pass a neighbour's full address without a choice. Test: `UserDataScopeTests.testASharedCustomNameGivesNoNeighbourItsFullAddress`.
- Security review of build 85, round 17 (Opus 8.8/10: a neighbour's full address).
  - A plain guest import no longer gives an account favorite a neighbour's full address. The account's "100 Main St" with no full address and a guest "102 Main St, Springfield, IL 62701" seven metres away were one candidate at one spot, so the import skipped the guest copy and wrote "102 Main St, Springfield…" into "100 Main St" before any prompt. "Keep Account Version" and "Not Now" kept that change, it synced to the server, the card showed the wrong street line, and the strict identity changed. The import now fills a full address only into an account copy shown under the same name (`FavoritesStore.merging`). Under another name it waits for the person's choice: "Use This Phone's Version" fills it with the name (`FavoritePlace.takingDetailsAtSameSpot`), and the other two leave the account's copy as it was.
  - The account address a guest copy was skipped for is recorded at the import (`FavoritesStore.mergingRecordingSpots`, `FavoritePlace.SpotMatches`). `kept`, `conflicting`, the prompt's names and "Use This Phone's Version" resolve to that favorite (`FavoritePlace.sameSpotMatch(in:recorded:)`), not one picked again from a list the import added to. A guest "100 Main Street" and a guest Home ("Mom's door") three metres away used to make each other ambiguous after the import: the street was neither held nor offered, and the next import added it as a third favorite at the building. If the recorded favorite is gone or has moved, it matches nothing. The strict rule doesn't change.
  - The conflict prompt names at most three favorites, then "and N more" (`ProfileSheet.conflictNamesShown`).
  - `SyncCoordinator.GuestConflict` no longer carries the unused `renamed` flag. It carries the recorded matches (`spots`) for the choice. `FavoritePlace.fillingAddress` fills only an unknown (nil) full address: an empty one already disagrees at one spot, so it never reached the fill.
  - Tests: `UserDataScopeTests` adds the neighbour's address (not filled by the import, "Keep Account Version" or "Not Now"; filled by "Use This Phone's Version"), the recorded match against a guest Home added beside it (offered, renames the street not the Home, a match that is gone is none), and the three-name cap. `AccountIsolationTests` adds the neighbour's address through a real import and server sync for both choices. The existing conflict tests check the recorded matches.
- Security review of build 85, round 16 (Opus 8.7/10: the renamed-address choice).
  - "Use This Phone's Version" can no longer rename a neighbouring favorite. A guest address with no full address agreed with every account address within 10 m, and the choice renamed the first one, so "102 Main St" seven metres from "100 Main St" could become "100 Main Street". One resolver now picks the account address for the import's skip, `kept`, `conflicting` and the choice (`FavoritePlace.sameSpotMatch`): the one with the guest copy's full address, then the one shown under its name, then the only one at the spot. Anything else is ambiguous, and the guest copy is added as its own favorite, as the strict rule does. Nothing is renamed, nothing is offered, and the guest copy comes off the guest list.
  - The prompt names the favorites it concerns: "“100 Main Street” is already in your account as “100 Main St”." With several favorites it lists them.
  - A colour taken at one spot now counts as held even when it is the account copy's own default tint ("10 Parkway Dr" green, "10 Pkwy Dr" pink). The prompt used to come back and the choice changed nothing. Only this path compares the stored colour (`FavoritePlace.holdsAtSameSpot`); `customColorHex` and the strict paths don't change.
  - A guest address skipped at one spot gives the account's copy the full address it lacks (`FavoritePlace.fillingAddress`). The choice fills it too, and the copy only counts as held once its full address is there. A second guest copy whose full address disagrees with the filled one is added as its own favorite.
  - Two guest copies at one spot under two names no longer take turns: the first renames the account's address and the second is added as its own favorite, so both come off the guest list.
  - `PlaceCategoryIcon.defaultColorHexes` is cached per title, behind a lock. The guest import's `kept` and `conflicting` call it for every pair.
  - Tests: `UserDataScopeTests` adds the two neighbouring addresses (an ambiguous copy renames neither and comes off; a full address or shown name picks one; the prompt wording), the colour held against the other title's default, the filled full address, and two guest names at one spot. `AccountIsolationTests` adds the ambiguous address through a real import and server sync with nothing offered at the next sign-in, and the existing conflict tests now check which favorite the prompt names.
- Security review of build 85, round 15 (Opus 9.0/10 outstanding items).
  - A colour the person picks in the edit sheet is saved exactly, and an untouched picker leaves the stored colour as it was. Round 14 dropped a saved colour that was the title's default tint, but Home and Work favorites are drawn blue and the Saved list tints by the shown name, so a colour really picked could be lost and an untouched Work favorite drawn brown turned blue (`EditFavoriteSheet.savedColorHex`). Treating a title's default as no colour now happens only inside the sync merge's `holdsDetails` and `fillingDetails` (`FavoritePlace.customColorHex`). The home row, the Saved list and the edit sheet now share one look (`FavoritePlace.defaultSymbol`, `defaultTint`, `tint`): blue for Home and Work, otherwise the default for the name the favorite is shown under. The sheet opens on the colour you see. The home row used to take a renamed favorite's glyph and tint from its original title, and the Saved list didn't draw Home and Work blue.
  - "Use This Phone's Version" tapped while a sync was already out with the server no longer brings the prompt back. That pass read the lists before the choice, used up the pending guest removal and offered the conflict again. A pending removal now records how many times a sync pass has read the lists (`SyncCoordinator.listReads`), and only a pass that read them after the import or choice can finish it.
  - A guest address skipped as renamed at one spot (the geocoder's other name for the account's address) is no longer offered again at every sign-in. It is now part of the conflict choice (`SyncCoordinator.conflicting`, worded "under another name"). "Keep Account Version" takes it off the guest list. "Use This Phone's Version" shows the account's copy under the guest copy's name with its emoji and colour (`FavoritePlace.takingDetailsAtSameSpot`), after which `kept` takes it off (`FavoritePlace.holdsAtSameSpot`). The place-identity rules don't change.
  - A favorite saved with Increase Contrast on no longer counts its default tint as a custom colour. `PlaceCategoryIcon.defaultColorHexes` now resolves each default in light and dark mode at normal and high contrast.
  - The "Already Saved" animation is limited to its capsule. It used to animate the place card and list changing in the same update.
  - Tests: `UserDataScopeTests` adds the four brown defaults (normal and high contrast), the edit sheet saving a picked default exactly and keeping an untouched Work favorite's colour, the shared tint (Home and Work blue, the shown name's default), and the renamed-address choice at the store level. `AccountIsolationTests` adds "Use This Phone's Version" tapped during a held sync push (that pass doesn't bring the prompt back; the next one clears the guest copy), and both choices for a renamed address through a server sync.
- Security review of build 85, round 14 (Opus 9.0/10).
  - The guest import offer no longer comes back because of a colour nobody picked. The edit sheet saved the picker's colour on every save, and a favorite's default tint is a system colour (`.brown` for a coffee shop) whose hex is different in light and dark mode, so the guest and account copies of one untouched favorite looked like two custom colours. The sheet now saves nil when the colour is untouched or is the default (`EditFavoriteSheet.savedColorHex`), and keeps the colour a favorite already had instead of round-tripping it. A stored colour that is only the title's default in either appearance counts as no colour (`FavoritePlace.customColorHex`, `PlaceCategoryIcon.defaultColorHexes`), so existing data stops conflicting in `holdsDetails` and is never copied by `fillingDetails`.
  - A guest favorite the account holds under another name ("Mom's coffee" vs "Work coffee") no longer loops. After the import, Profile asks: "1 favorite is already in your account under another name." "Keep Account Version" takes the guest copy off the guest list. "Use This Phone's Version" gives the account's copy the guest copy's name, emoji and colour (`FavoritesStore.takeDetails`), then the guest copy comes off once the server holds it. "Not Now" leaves both as they are. (`SyncCoordinator.conflicting`, `pendingGuestConflict`.)
  - "Search to Add Favorite" on a place that is already saved now says so: a light haptic, a brief "Already Saved" capsule over the card, and a VoiceOver announcement.
  - Tests: `UserDataScopeTests` adds the light and dark default tints (no conflict, the guest copy comes off, not filled), the edit sheet's saved colour, and both conflict choices at the store level. `AccountIsolationTests` adds both choices through a server sync and checks the conflict prompt after the existing skipped-copy import.
- Security review of build 85, round 13 (Opus 9.2/10, web parity pass).
  - A guest favorite's own name, emoji or colour is no longer lost to the guest import. A guest copy the import skipped by the strict rule came off the guest list even when its own custom name, emoji or colour differed from the account's copy (the account's value wins the merge), so a guest "Mom's coffee" saved where the account says "Work coffee" was gone. `SyncCoordinator.kept` now takes such a copy off only when each detail it has is empty or equal to the account copy's (`FavoritePlace.holdsDetails`); otherwise it stays on the guest list.
  - A guest recent comes off the guest list only when the account's recents really hold its place. `kept` compared recents pair by pair, while the recents merge groups the whole list, so a guest visit at one end of a chain (R10, R20, R30, each 90 m apart) that the merge pushed past the newest ten was cleared because the account held R20 90 m away. `kept` now groups the account's recents with the guest's by the merge's own rule (`PlaceIdentity.places`) and clears a guest recent only when the account holds it exactly or holds a recent in its group.
  - "Search to Add Favorite" no longer asks "Remove…?" when the place you pick is already saved: it stays saved and nothing changes.
  - Tests: `UserDataScopeTests` adds the conflicting name, emoji and colour (each stays), the details the import gave or the account already had (comes off), and the R10/R20/R30 chain through the real recents merge. `AccountIsolationTests.testASkippedGuestCopyIsNotOfferedAgain` now expects the gym whose own emoji conflicts with the account's to stay on the guest list and be offered again, while the cafe comes off.
- Security review of build 85, round 12 (Opus 9.2/10): the remaining Lows.
  - "Import 1 favorite" no longer comes back at every sign-in for a guest copy the import skipped. A guest favorite that is the same place as one the account holds by the strict rule (40 m away, renamed "Gate 40", or with an extra emoji) was skipped but stayed on the guest list, since only an exact copy with the same details came off. The guest import now gives the account's copy any custom name, emoji or colour it lacks from the skipped copy (`FavoritePlace.fillingDetails`; the account's own values win), and `SyncCoordinator.kept` takes a guest copy off once the account holds the same place by the strict rule. A guest recent of a place the account visited more recently comes off the same way. An address skipped as renamed at one spot (another name) still stays on the guest list, as its details are never given to another name.
  - Tapping a lit star no longer unsaves a Home, a Work or a favorite with a custom name without asking. The place card's star buttons and the search sheet's add-favorite flow now show a confirmation first (`FavoritesStore.toggleUnlessConfirming`, `unsavingNeedsConfirmation`), and confirming removes exactly that favorite. A plain favorite still unsaves at once.
  - A sync can no longer leave two Homes (or two Works). When two devices each made a different place Home, the merge kept both edits. After the merge, the earliest favorite in list order keeps each role and the others lose it; every favorite stays (`SyncSnapshot.oneFavoritePerRole`). This was pre-existing.
  - `FavoritesStore.favorite(matching:)`'s doc comment now describes the current star rule (10 m across differently written subtitles, addresses by full address, ranking).
  - Tests: `AccountIsolationTests` adds a guest import against a server where the skipped favorite copies and an older recent fill the account's copy and come off the guest list, so the offer doesn't return. `FavoritesStoreTests` adds the unsave decision (plain favorite at once; Home and a custom name wait on a confirmation). `SyncMergeTests` adds two Homes from two devices leaving one. `SecurityHardeningTests` tests that expected a strict-rule guest copy to stay on the guest list, or a guest import not to fill details, now expect the new behaviour.
- Security review of build 85, round 11 (Opus 8.9/10).
  - A sync, an import or a recents merge no longer depends on the order of the entries. The strict rule's 100 m bound isn't transitive: three "Starbucks, 1 Airport Blvd" saved 90 m apart at gates 10, 20 and 30 match in pairs (10 and 20, 20 and 30) but 10 and 30 don't, so the old first-match collapse kept a different survivor in each order and in two of the six lost one gate's favorite and custom name on every device. Every collapse now groups the whole list at once (`PlaceIdentity.places`, union-find), and copies are one place only when every one of them matches every other. A chain reaching past 100 m is never collapsed: each copy stays its own entry, so no custom name is lost. Of copies that do all match, the earliest is kept and takes any role, name, emoji or colour it lacks from the rest, as before. This covers the sync collapse (`SyncSnapshot.collapsingFavorites`), the recents merge for sync and both imports (`RecentSearchesStore.newestPerPlace`), and the favorites import (`FavoritesStore.merging`).
  - The guest import no longer skips a different business within 10 m. Before, a guest "First Bank" under the account's "Smile Dental" was skipped, so it stayed on the guest list and "Import 1 favorite" came back at every sign-in, doing nothing. Now only an address renamed at one spot is skipped (`PlaceIdentity.isSameAddressSpot`), and only when its full address doesn't disagree with the account's. Recents skip nothing beyond the strict rule. The bank is imported, comes off the guest list, and the offer isn't repeated. That skip compares only with the account's own entries, so the order of the guest list doesn't matter either.
  - A place saved on the web lights the star on iOS. The web writes a subtitle from Mapbox's `place_formatted`, while iOS uses a placemark's street line, so the subtitles never matched. The star (`PlaceIdentity.starMatch`) now also matches the same title within 10 m whatever the subtitles say. The title must still be equal, so a dentist and a bank at one spot stay two. The strict merge rule doesn't change.
  - An address's star no longer lights for another door. Under another name, two addresses match only within 10 m when their full addresses don't disagree. Before, any two addresses within 1 m matched even when they did disagree ("102 Main St" at the point of a saved "100 Main St"). The guest import's address skip uses the same rule, so a renamed copy whose full address disagrees is now added rather than skipped.
  - Accepted, no change: at a big venue, a copy saved from a map tap (no subtitle) and one saved from search can be more than 30 m apart, outside the star's reach for an empty subtitle, and become two favorites. Nothing is lost, and the strict rule keeps them apart on purpose.
  - Tests: `UserDataScopeTests` adds the airport chain in all six orders through the collapse, a sync with each split between this device and the server, the legacy and guest imports and both recents merges (all three gates survive with their custom names). It also adds copies that all match collapsing to the earliest in every order with their emoji and role, the grouping itself, a bank under a saved dentist imported and not offered again, the star across the web's and iOS's subtitles (lit within 10 m, unlit at 22 m or under another title), and an address star at 0 m with a disagreeing full address. Tests that expected the guest import to skip another business at one spot now expect it to be added.
- Security review of build 85, round 10 (Opus 8.7/10). Place identity is now two rules: a strict one for everything that drops or merges data, and a loose one for the star only.
  - Sync no longer folds two branches into a copy with no subtitle. Round 9 let an empty subtitle agree with any other, which made the rule non-transitive: with a tap copy "Starbucks" (no subtitle) between "Starbucks, 123 Main St" and "Starbucks, 456 Broadway" 67 m apart, the collapse could fold both branches into the tap copy and lose the second branch's custom name on every device. The sync collapse, the recents merge (sync and import) and the legacy and guest imports now use the strict rule (`PlaceIdentity.isSameNamedPlace`): the same id, or the same kind, title, subtitle and full address within 100 m (or with no position on either). An empty subtitle never equals a filled one, so a copy with no subtitle can no longer join two branches. (The 100 m bound still wasn't transitive, so the collapse could still depend on order for a chain of copies; round 11 fixes that.) A tap copy an older build saved beside a favorite with a street line now stays its own entry; the star (below) stops new duplicates from appearing.
  - A map tap on another branch no longer lights the star of a saved one. The star (`PlaceIdentity.starMatch`) still matches the same title with equal subtitles within 100 m, or with either subtitle empty (a map tap's) within 30 m, and the nearest candidate wins. Before, a tap 67 m away could light the star and unsave the other branch.
  - Importing the list quarantined from an earlier version no longer skips a "Starbucks" with no subtitle as a branch 33 m away, which lost its custom name for good. It now skips only by the strict rule, and a copy it does skip gives the account's copy any custom name, emoji or colour it lacks (`FavoritePlace.fillingDetails`, shared with the sync collapse). A guest import still keeps the account's version, since its skipped copy stays on the guest list; it also skips a renamed copy at one spot (10 m), as before.
  - Tests: `UserDataScopeTests` adds the two branches and the tap copy in all six orders through the collapse, a sync merge, the legacy and guest imports and the recents merge (both branches always survive with their custom names), a tap on the other branch (unlit, and saving it keeps the first), a tap within 30 m (lit), the nearest of two candidates, and the legacy import keeping a copy with no subtitle and filling a skipped copy's details. The round-9 map-tap test now expects the tap copy to stay its own entry to a sync and recents merge, the star tests use a tap within 30 m, and a copy without a position no longer matches one with a position.
- Security review of build 85, round 9 (Opus 8.3/10).
  - A saved business reopened from Favorites or Recents shows its star lit again, and the star unsaves it. Before, the reopened place had an empty subtitle, so it didn't match the favorite saved with a street line, and the star saved a duplicate that sync never merged. Mapbox map taps had the same problem, since they carry no subtitle either. Two fixes:
    - For two businesses with positions, the subtitles now agree when they're equal or either one is empty, the same way two addresses' full addresses do (`PlaceIdentity.isSameNamedPlace`, used by the star, the sync merge and the import). The title must still match and the 100 m bound still applies, so a dentist and a bank at one spot stay two places. Without a position on either side, the subtitles must still be equal.
    - A favorite or recent reopened from its list carries the subtitle it was saved with, and a favorite also carries its full address when it has one (`SearchViewModel.reopened`, `SearchResult.savedSubtitle`).
  - The guest import no longer gives a skipped copy's Home or Work to a different business. The 10 m any-name skip could move a bank's Home onto the dentist next door. Now a role moves only to the same id or the same name (`isSameNamedPlace`). A nearby copy under another name that holds a role is added instead.
  - An import that matches a favorite by id no longer drops the incoming role when the account's copy holds a different one. If the account doesn't already hold that role, the copy is added under a new id with the role, so no role is lost and no id names two entries.
  - Tests: `UserDataScopeTests` adds a favorite reopened from Favorites and from Recents (the star is lit, and unsaving removes it), a map tap with an empty subtitle (it matches the saved place, and sync and recents collapse the duplicate), a dentist and a bank at 0 m with empty subtitles (still two places for the star, sync and import), the guest import never handing a role to another business, and an id match with another role keeping both roles.
- Security review of build 85, round 8 (Opus 8.6/10).
  - A search result's star no longer takes a business under another name for a saved one, even at the very same spot. Before, a saved "Smile Dental" made "Chase Bank" at the same coordinate show as saved, and tapping its star deleted the dentist and its Home or Work. A business now matches only under the same title and subtitle. A different name still counts for two addresses (the geocoder writing one building's street line another way), since no provider place ID is stored.
  - A same-named favorite without a position no longer outranks a nearer one with a position. Its distance used to count as 0; such candidates now rank after every positioned one.
  - Importing the quarantined list from an earlier version (and the guest import) no longer loses a Home or Work held by a copy it skips. The role moves to the account's copy when that copy has none and the account lacks the role. A copy holding a different role than the account's copy is added, not skipped, as a sync merge already does.
  - A sync merge that collapses two copies of one place no longer loses the dropped copy's custom name, emoji or colour. Favorites have no edit time, so the kept copy's values win, and any it lacks are filled from the dropped copy.
  - Re-applying the schema strips nested `/* /* */ */` comments from Tower's `delete_my_account` before checking that its lock comes first. It now strips the innermost comments repeatedly. Before, a nested comment naming the lock could pass for the lock.
  - Tests: `UserDataScopeTests` adds a dentist and a bank at 0 m (the bank shows unsaved, saving it keeps the dentist and its Work, unsaving the dentist leaves the bank), the ranking of a favorite without a position, and the import carrying a skipped copy's role. The best-candidate test now expects another business name at 0 m not to match. `SyncMergeTests` covers a collapsed copy's details. `schema_compatibility.sh` adds a nested-comment case, which fails against the previous schema.
  - **Owner:** reapply `supabase/schema.sql`.
- Security review of build 85, round 7 (Opus 7.9/10). Rule for this round: a sync merge and a search result's star never treat two places with different names as one place.
  - Sync no longer drops a second favorite in the same building. Round 6's merge deduped by the 10 m any-name rule, so the first sync after the upgrade could silently drop a dentist next to a bank at one coordinate, and that loss reached every device, sometimes with its Home or Work. The merge now collapses two favorites (or recents) only when they have the same id, or the same title and subtitle within 100 m, of the same kind (`PlaceIdentity.isSameNamedPlace`). It never collapses two names. When it does collapse two copies, a Home or Work on the dropped copy moves to the kept one, unless a kept favorite already holds that role; two dropped copies that each held Work (two devices disagreeing) no longer block each other, so one keeps it. Two copies holding different roles both stay.
  - The 10 m any-name rule (`isSameSavedPlace`) now applies only to the guest import's skip, because the skipped guest copy stays on the guest list. Importing the list quarantined from an earlier version skips only the same name, since that list is deleted afterwards. A guest import never drops the account's own recents for another name.
  - A search result's star picks the best saved candidate, not the first (`PlaceIdentity.starMatch`). The same title and subtitle within 100 m comes first, nearest wins. A different name counts only at essentially one spot (1 m or less), or for two addresses within 10 m whose full addresses don't disagree. "Chase" 6 m from a saved "Starbucks" now shows unsaved, and saving it keeps Starbucks. Unsaving removes only the matched favorite's id.
  - Re-applying the schema reads Tower's `delete_my_account` with `--` and `/* */` comments stripped before checking that its account lock comes first. A comment naming the lock ahead of a late real lock no longer counts as the lock.
  - Documented, no behaviour change: the stand-alone screenshot upload cap has no ceiling across accounts (each account gets its own 10 an hour), and it counts from `storage.objects`, so a screenshot removed within the hour stops counting. Tower caps uploads differently (per-caller and pooled hourly and daily ceilings).
  - `delete-account`: the screenshot drain also stops after 5 single removals fail in a row even when earlier names in the batch went. The names that went are still forgotten.
  - Tests: `SyncMergeTests` uses one shared coordinate for every fixture again and adds several names at one spot (first sync after the upgrade, deleted elsewhere on a second device, roles kept including a disputed Work, recents). `UserDataScopeTests` covers two names at one spot surviving the coordinator's merge and push, the legacy import, Starbucks and Chase, the best candidate (the same name 40 m off beats another name 5 m off), and renamed addresses. `queue.test.ts` covers an outage partway through a batch. `schema_compatibility.sh` checks a `--` or `/* */` comment naming the lock ahead of a late lock.
  - **Owner:** reapply `supabase/schema.sql` and redeploy `delete-account` together.
- Security review of build 85, round 6 (Opus 8.6/10).
  - One rule decides when two saved places are the same place, everywhere: search results' stars, guest import, sync and recents (`PlaceIdentity.isSameSavedPlace`). An address (a tapped building) and a business are never the same place, even at one spot. With positions on both: 10 m or closer is one place under any name; from 10 m to 100 m it takes the same title and subtitle (two addresses have empty subtitles, so the title decides); farther apart, never. Without a position, the title and subtitle (or an address's full address) decide. This writes down what the code already did.
  - Sync keeps two places apart that the guest import kept apart. Merging this phone's places with the server's dedupes by the rule above, keeping the first, instead of by title and subtitle: two "Walmart, Orlando" 5 km apart both survive a sync. Recents keep the newest visit of each place.
  - A search result's star is that result's own favorite, measured from where the result is. A branch with the same name in another town no longer shows as saved, and unsaving removes only the favorite the star matched (by its id), not the first one with that name. A name the geocoder wrote another way within 10 m is still the saved favorite.
  - A guest place leaves the phone after an import only when the account holds that exact place with the same name, emoji and colour. A matching id alone no longer clears it, so one renamed, recoloured or moved on either side stays. Home and Work aren't compared, because the import drops a role the account already has.
  - Without Tower, a feedback report with no account (signed out, or a signed-in sender leaving `user_id` empty) can name only its own `<id>.jpg`, uploaded signed out, with the digest of the one-use proof the insert carries in `x-kova-screenshot-proof` (`kova_policy.feedback_screenshot_proven_anonymous`). This is what Tower 0027's bind trigger allows. Under Tower, Tower's policy and trigger apply as before. If the iOS schema was applied before Tower, Tower's grant review lists the unused helper; it is harmless and stays ungranted.
  - Without Tower, feedback screenshot uploads are capped: 10 an hour per account, and 30 an hour shared by all signed-out uploads (`kova_private.limit_feedback_screenshot_uploads`, a trigger on `storage.objects`). The app then sends the report without its screenshot. Under Tower, Tower's upload guard applies; the trigger isn't installed, and one left from before Tower stands aside.
  - `delete-account`: a batch Storage refuses is retried one name at a time, so one bad name doesn't stall the queue. A name refused on its own gets `last_error` recorded and its `queued_at` moved to now, behind the other names, and isn't tried again in that run. After 5 single failures in a row with nothing removed, the run treats it as a Storage outage and stops.
  - `delete-account` compares the service-role key in constant time (SHA-256 digests compared without stopping early).
  - Without Tower, deleting an account outside the RPCs (the dashboard's Delete user, Auth's admin API) also deletes its feedback and queues its screenshots. A `before delete` trigger on `auth.users` runs `forget_account_feedback`, with the same names and body as Tower 0027's (`kova_forget_feedback`). Under Tower, Tower's trigger is kept.
  - Re-applying the schema keeps Tower's `delete_my_account` only when its account lock comes before its Apple identity check and its feedback sweep. Before, the lock only had to appear somewhere in the function.
  - Left as it is (L6): a photo bought from Google and then dropped for an account change is still refunded to the local budget, though the call was paid for.
  - Tests: Swift (`UserDataScopeTests`: sync keeps same-named branches apart, first match wins, the star matches its own branch and a name variant within 10 m, the identity contract, `kept` needs the same content), `queue.test.ts` (a refused name doesn't stall the queue, push-back, outage stop, key comparison), and `schema_compatibility.sql`/`.sh` (anonymous screenshot ownership, the upload quota, dashboard deletion on both paths, Tower's late-lock RPC replaced). The merge and favorites test fixtures now put each place at its own spot, since two names at one spot are one place.
  - **Owner:** reapply `supabase/schema.sql` and redeploy `delete-account` together.
- Security review of build 85, round 5 (Sol 7.4/10).
  - Deleting an account removes only screenshots the account uploaded. A report pointing at another person's screenshot can't get that screenshot deleted along with the account. Without Tower, the feedback insert policy refuses a report from an account that names a screenshot the account didn't upload (`kova_policy.feedback_screenshot_uploaded_by_caller`, a definer helper Storage's row-level security needs). `forget_account_feedback` queues and tombstones only the account's own uploads. Under Tower it also queues a report's own `<id>.jpg`, unless Storage holds that file under a different uploader.
  - Both deletion RPCs lock the account row before checking for an Apple identity, so an Apple sign-in linked during the deletion can't skip the check. Tower's own `delete_my_account` still checks Apple first. That fix belongs in Tower.
  - Guest import decides by position when both places have one. The same spot (10 m or closer) is one place under any name, such as a result the geocoder renamed. Up to 100 m apart, only the same name counts as one place. Farther apart, two places are always distinct, so two same-named branches are both kept. Name and subtitle decide only when a place has no position. A guest copy leaves the phone only when the account holds that exact place (same name, subtitle, kind, address and spot within 1 m). A nearby or renamed copy isn't enough.
  - `delete-account` works through the screenshot queue in batches of 100 until the queue is empty or the run's time is up. Before, it removed at most 100 per run. It now reports `screenshotsRemaining` and answers 503 while screenshots are still queued.
  - Schema tests: `supabase/tests/sync_contract.sql` checks the shared sync contract by behaviour: newest wins, 40001, a time up to 5 minutes ahead is stored as sent, 23514 with `server_time=`, and the version comes from the database. `schema_compatibility.sh` runs it on iOS alone, on iOS over Tower, after repairing a reinstated touch clamp, and on Tower alone once Tower adopts the contract. It no longer skips Tower's clamp assertion. Until Tower's contract lands, it replaces that assertion with the contract's, and it fails if the assertion's shape changes. A pending Tower contract is reported as PENDING.
  - **Owner:** reapply `supabase/schema.sql` and redeploy `delete-account` together.
- Security review of build 85, round 4 (Sol 8.2/10).
  - Bringing guest places into an account matches places the way the app matches favorites, by full address or coordinates, not by name and subtitle. Two "100 Main St" addresses in different towns are both kept. A guest place is cleared from the phone only when the account holds the same place after the import, so one the import skipped stays. Recents dedupe the same way.
  - Deleting an account also queues every feedback screenshot the account uploaded, found by Storage's uploader. This catches a screenshot whose feedback row was never written. Without Tower 0027, `delete-account`'s retry run also sweeps screenshots more than a day old with no feedback row (`queue_orphan_screenshots`, service role only), matching Tower's digest sweep. Under Tower the function leaves that sweep to Tower.
  - **Owner:** reapply `supabase/schema.sql` and redeploy `delete-account` together. The function calls the schema's new `queue_orphan_screenshots`.
- Security review of build 85, round 3. Account deletion locks the user row before sweeping feedback and preserves Tower's locked deletion RPC. A failed in-flight feedback report and its screenshot are discarded if the account changed. Gallery photos skip anonymous retries after an account change, and discarded gallery and cover photos refund their local budget reservations, including the cover fallback slot. Sync merge bases now persist the server revision and can still read older copies.
- Security review of build 85, round 2 (Sol 7.6/10).
  - Queued feedback belongs to the account that wrote it. It goes only as that account, while it is open: never as another account, and never anonymously. Signing out or deleting the account deletes its queued reports and their screenshots from the phone, even when unsynced places are kept. Reports queued by earlier builds have no recorded writer and are deleted unsent. A purge during a send isn't undone by the send failing.
  - A sync write the server committed with an earlier time is recognised as this phone's own write. This happens when Tower 0027's `sync_snapshots_touch` clamp moves a slightly fast clock back. The write must be one version on from the row pulled and hold exactly the places sent, read back if the reply didn't carry them. Before, such a write was taken for a conflict and pushed again. The merge base now records the server's time and revision.
  - Resume Trip belongs to whoever saved the trip, the guest or one account; anyone else is offered nothing, and the copy is deleted. Signing in, out or switching accounts closes a Resume Trip prompt still on screen and deletes the saved trip. The Resume button answers only in the account session the prompt was made in.
  - List photos: no signed-out retry is made for a job whose account changed while its first try was out. Every spend whose answer is dropped for an account change is handed back.
- Security review of build 85 (Sol 7.8/10). List and card photos now belong to the account session that asked for them. A load, a purchase or a Google id lookup is shared only between screens in the same session. Each step checks the session again after every wait, so a job that crosses a sign-out or account switch stops there: it sends, spends, stores and shows nothing more. A Google id or "no photo" answer is kept under the session the lookup started in, never the one open when it lands. The parked-car pin now belongs to an account. Each account and the signed-out guest has its own pin on the phone. Signing out or deleting the account removes that account's pin with its other data, even when unsynced places are held over. A drive ended by signing out or switching accounts leaves no pin, from the phone or the car. The single pin older builds kept for whoever was signed in is dropped at the update, because its owner isn't known. Re-running `supabase/imports/enforcement_cameras.sql` on a project with Tower 0027 keeps Tower's `cameras_in_box`, with its box-size check and empty search path. If an earlier run had replaced it, Tower's definition comes back. New SQL test: `test_rerunning_the_file_keeps_towers_box_check`.
- **Release blocker (owner), rollout order:** before build 85 ships, apply the full iOS schema (`supabase/schema.sql`) to production, or kova-web's `20261205140000` together with its after-mobile `20261205150000`, which drops Tower's `sync_snapshots_touch` clamp. The version-only migration is not enough. Then check that the `version` column exists and that `sync_snapshots_touch` is gone, and only then upload. Without the column, build 85 stops syncing places. Steps: [TESTFLIGHT.md](TESTFLIGHT.md) step 3b.
- Build 85 integration: build 84, the wider camera imports (data/cameras-more) and the security hardening (sec/hardening) together. List and card photos found for Apple's results now go through Kova's server like every other Google call, so the photo shortcuts from build 84 work without a Google key in the app; the Google place ids and "no match" answers they keep belong to the signed-in account and are cleared with its place data. Place cards still ask Google in the phone's language.
- Speed cameras: where two looked-at areas overlap, a camera listed by both the city and OpenStreetMap is one marker; an Overpass answer that says the query failed no longer blanks an area for a week; an older load finishing late can't overwrite a newer one.
- CarPlay: each turn card carries its lane guidance for cars that show lanes on the instrument cluster or head-up display.
- Ask Kova follows Departures in Search on proxy builds. Signed-in users can ask a question in English or Spanish and tap a suggested category to search nearby (#68).
- Speed cameras: official city and state camera lists join OpenStreetMap's, so far 1,795 fixed cameras from Washington DC, Arlington VA, Baltimore, Delaware, Philadelphia, Tampa, Miami Beach, Lakeland and Osceola County FL, Chicago, New Orleans (red-light only: its speed cameras are switched off), Boulder and Seattle, and red-light cameras from Toronto, Ottawa, York Region, Peel Region and Edmonton (exact spot, and direction where the agency gives one). Their credits are in Profile → About → Data Sources. Stop-sign cameras are stored but not shown yet. Only fixed cameras whose publisher allows reuse are loaded: portable units (Baltimore, Providence), Montgomery County's speed corridors and unlicensed red-light snapshot, Richmond's school-zone blocks, Hamden, Bellevue (no commercial reuse), Fairfax and CTDOT work zones are left out. Two identical alerts at one spot are now one; a camera with a coordinate outside its city is held back; Seattle cameras in a deactivation window and Boulder cameras not yet issuing tickets are left out; names keep "45th" and "NE". Cameras placed from a text list use committed OpenStreetMap placements (© OpenStreetMap contributors, ODbL), and an import fails when an unexpected one is missing, when Overpass answers only in part, or when a source would lose more than 10% of its rows. Imports go through a short-lived login role; nothing is callable from the app's keys. Held back until their publishers confirm them: DC's portable, warning-only and unmarked speed cameras, Seattle's seven unnamed new speed cameras, and two Ottawa cameras the city says are switched off. One camera listed twice on the same streets within 30 m (50 m without a direction) is one alert; different house numbers or street sides (E/W) never merge. All 52 Tampa approaches are placed (51 alerts). An upload lists the cameras it removes; removing more than 10% of a source needs approval of that exact set (the digest `--plan` prints), which the database checks again as it publishes, and an older download can no longer replace a newer one. Imports connect only with the server's certificate verified.
- Added offline level and geometry checks for all three Manhattan subway stations; the crossing Lexington Avenue platforms come whole with the station's own cell.
- Indoor inventory check passes again for the Manhattan subway stations (#70): dropped the hand-made partial west cell `6793_-12329` at Lexington Avenue–59th Street (no venue owned it, and as a built cell it would have hidden 5th Avenue–59th Street and the shops in that cell), and listed Canal Street and Lexington Avenue–59th Street as known gaps because OpenStreetMap has no station building outline for either.
- Merged `experiment/mapbox-2` into the Manhattan subway indoor branch (#70); the indoor empty-cell index keeps the later bundle date (`IndoorEmptyCells.json`, 2026-12-17). No cells changed.
- Added offline indoor areas for Canal Street, Delancey Street–Essex Street and Lexington Avenue–59th Street in Manhattan. [Coverage and OpenStreetMap sources](docs/INDOOR.md#manhattan-subway-stations).
- Security review round 11. Deleting an account asks Apple to confirm whenever Sign in with Apple is linked to it, not only when it signed in with Apple on this phone, and a server request for an Apple confirmation reads as instructions instead of an error code. Deleting an account deletes the feedback it sent; the screenshots are queued and removed through the Storage API by `delete-account` (tombstoned first under Tower 0027). A queued Apple revocation is given up after 40 attempts or 30 days, deleting its refresh token and logging the event. Re-applying `supabase/schema.sql` no longer overwrites venues or incident feeds an admin changed in Tower (a disabled feed stays disabled). The README and privacy notice now describe the web's trigger migration and on-device clearing correctly.
- **Owner:** apply `supabase/schema.sql` and deploy `delete-account` back to back again: the function now reads `created_at` on revocation jobs and drains `public.pending_screenshot_deletions`, which this schema adds.
- Security review round 10. Account deletion checks live sessions and Tower's approved MFA factors before Apple authorization is exchanged and again before deletion. Applying the iOS schema preserves Tower's screenshot and speed-limit protections. Snapshot writes retain their validated timestamp, and iOS retries a check violation only when the database supplies its clock. Keychain cleanup distinguishes missing items from access failures. The Apple retry worker checks for due jobs again before responding.
- Security review round 9. Place and photo caches use a persisted account epoch and retry incomplete purges across launches. Photo views restart when the account changes, and Keychain reconciliation remembers unlock and foreground events during its first read. Standalone traffic reports enforce Tower’s per-user hourly limits. The Apple revocation retry endpoint reports when due work remains, and the setup instructions call for a five-minute schedule.
- Security review round 8. Apple revocation retries lease each job before contacting Apple, stop claiming work after 35 seconds, and use a 50-second I/O deadline. The scheduler receives a failure status when the queue cannot record a result. Google place and photo results stay within the account generation that requested them. The admin SQL applies after the traffic table becomes a masked view and uses the private table for authorized reporting totals. An unreadable Keychain defers session reconciliation until foregrounding or protected-data availability, and removal checks that the stored session is unchanged.
- Security review round 7 (Sol 8.4/10): the launch check removes a leftover sign-in key by key, so the open account's session under one key stays when the other holds someone else's (and account deletion removes only that account's). Place cards and nearby lists asked for at the same moment share one request only within one account: a lookup started before an account change is never shared with a screen after it, and its own caller gets nothing back. `delete-account`'s revocation retries wait their turn (5 minutes, doubling, up to a day) and every request to Apple times out after 10 seconds.
- Security review round 6 (Sol 7.5/10): deleting a Sign in with Apple account now records the job that revokes Kova's Apple grant in the same database transaction that deletes the account (`delete_account_queuing_revocation`, service role only), so an account is never deleted without a stored record of the token still to revoke; the function then revokes and clears the job, or leaves it for the retry call, and says which. The SDK never sees a sign-in left in the keychain by someone other than the account the app has open (an earlier install, a sign-out that never finished): it's hidden from the SDK from the moment the client is made, so it can't be refreshed at launch before it's removed. Place cards, nearby lists, transit and bike routes, menu-photo verdicts and street places are cached only if the account that looked them up is still open at the moment of the write.
- Security review round 5 (Opus 8.5/10, Sol 7/10): every server request is now bound, when it's authorized, to the account checked and its token (or to no one, signed out), so a sign-in finishing mid-request can't put its token on it; multi-step requests (Tower reports, feedback with a screenshot, deletion's fallback) check the account again before each step. A sign-in left over from before is removed from the phone's keychain without a server call, so its token never goes out, not even to sign out. Offline with an expired token, sync and reports show the network error instead of "Sign in", and the Google proxy isn't dropped to signed out; before the first unlock after a restart an unreadable keychain isn't taken for a sign-out, and an ended session is confirmed twice, half a second apart, and noticed even with sync switched off in Tower. Feedback is sent as the account that wrote it, only while that account is open; feedback queued signed out or by another account goes anonymously. Confirming "discard unsynced places" at sign-out covers the places as they were when you confirmed: one saved while signing out is kept. Places kept at a sign-out wait 30 days for their account, then are deleted (checked at launch and on returning to the app); the list from an earlier version is deleted after 30 days the same way, and with the account it was offered to. Replies from the Google proxy that arrive after an account change are dropped, and place caches are cleared before an account change finishes. Cancelling Apple's confirmation when deleting an account no longer shows an error. Synced places now use the `version` column the web and Android use (kova-web migration 20261205140000, copied verbatim into `supabase/schema.sql`): a write is conditional on the version pulled, and a clock more than 5 minutes fast retries once at the database's own time from the refusal. `delete-account` verifies Apple's id_token (signature, issuer, bundle id, and that it's the caller's own Apple ID) before doing anything, refuses unlisted bundle ids, deletes the account before revoking, and queues revocations Apple couldn't take for a retry job; `delete_my_account` refuses Sign in with Apple accounts so they always go through it. `supabase/schema.sql` runs as one transaction, can be rerun, and ends with checks that the browser roles can't reach the private traffic table and that the view masks reporters. `check-release-secrets.sh` also refuses private keys (PEM, `.p8`, `.p12`, `.key`).
- **Release blocker (owner):** apply `supabase/schema.sql` (or kova-web's 20261205140000 migration, the same `version` block) **before** shipping this build: without the `version` column sync stops and says it's waiting for a server update (places stay on the phone). Apply the schema and deploy `delete-account` back to back (the function needs the schema's `delete_account_queuing_revocation`), and schedule its revocation retry job ([docs/account-deletion.md](docs/account-deletion.md)).
- Security review round 4 (Opus 7.5/10): a sign-in the iPhone kept from before (a reinstall, a sign-out that never finished) is removed at launch, and until then nothing goes out with it: traffic reports, feedback, Tower messages and the Google proxy refuse, or go signed out, unless the session is the account the app has open. Signing out removes the session before anything else hears about the change. If the session ends somewhere else (signed out or deleted on another device), the phone signs out too, with a note, instead of failing every sync; places that hadn't synced yet are kept on the phone (in that account's own copy) and sync at its next sign-in. A place saved while sign-out is removing the session is kept the same way instead of deleted. A synced-places write is conditional on the row's revision counter (a new `revision` column the database moves on with every write; older databases fall back to the time) and counts only when the server returns exactly the time it wrote; the server's newest-wins check is handled: an older write is a conflict (pull, merge, write again), and a clock more than 5 minutes fast retries once and then asks you to fix the phone's clock. Traffic reports read the same whether the server masks who filed them, doesn't, or hides that column; `supabase/schema.sql` now records the masking view (Tower 0027) and the newest-wins trigger. The list from older versions is offered only signed out or to the account signed in at the update, and is deleted after 30 days. The widget's trip no longer stores the destination's name, and signing out also clears cached place cards, nearby lists, routes and photos. Deleting a Sign in with Apple account asks Apple to confirm, so the server can revoke Kova's Apple tokens (`supabase/functions/delete-account`, not deployed: [docs/account-deletion.md](docs/account-deletion.md)). File protection is "until first unlock": it covers the phone after a restart until it's unlocked, not a locked phone in use (CarPlay and the widget need the files then). `check-release-secrets.sh` reads `$()`-escaped values instead of skipping them (`Scripts/test-check-release-secrets.sh`).
- **Release blocker (owner):** rotate the Google Places key and the MTA Bus Time key that builds up to 1.0.0 build 83 carried in their Info.plist; taking them out of the app doesn't revoke them. Steps: [docs/key-rotation.md](docs/key-rotation.md). Also deploy `delete-account` with a Sign in with Apple key before a build offers deletion with Apple ([docs/account-deletion.md](docs/account-deletion.md)).
- Security review round 3 (Sol 6.5/10 and 5/10): the list older versions kept for whoever used the app is no longer given to anyone, signed in or out: it waits on this phone (Profile → From an Earlier Version) until someone adds it to their places or deletes it. Signing in or out drops anything still under way for the previous account: Tower messages addressed to it, a Dashboard tap or a phone place the car hadn't shown yet, a Dashboard Home button, and Spotlight updates (now run one at a time, newest last). Deleting an account deletes only the account it started on, and no sign-in or sign-out can start until it's done. The widget hides a trip or Home from an earlier sign-in even for the same account, no longer shows the destination's name (only the arrival time), and Drive Home is a widget button (App Intent) instead of a link; every `kovamaps://home` link now asks first, and the car ignores them. Live bus times go through Kova's server, so the app holds no MTA key, and `Scripts/check-release-secrets.sh` (run by `archive.sh` and Xcode Cloud) refuses a build that carries a Google, MTA, Supabase secret or service-role key. Signed-out places added to an account leave the signed-out list only once the server holds them. A sync applies the merged list only after the server accepted it (a place deleted on another device meanwhile no longer comes back), and every write moves the server's revision on. A Google budget pause is keyed to the session's user id. File protection covers all of Library, tmp and the widget's App Group, reads each class back, reports folders it couldn't read and tries again (after the first unlock, and on later launches). The photo proxy only gets credentials for its exact https origin and photo path, a redirect to another port loses them, and a refusal from Google's image host pauses nothing. CarPlay closes an open Favorites or Recents list on an account change even during a drive, and a row from a list built in an earlier sign-in (even the same account's) no longer answers.
- Feedback keeps the text when Storage or its gateway refuses an optional screenshot. Signed-out uploads now include a one-use proof so only the sender can attach the screenshot to their feedback after Tower migration 0027.
- Security review round 2 (Sol 5/10): the old shared Favorites and Recents list is never handed to whoever happens to be signed in when the app updates; it becomes the signed-out list and a signed-in person is asked once whether to add it. A place saved while sign-out's last sync is with the server is synced too (or you're asked) before anything is removed. Two devices syncing at the same moment no longer overwrite each other's additions: the server copy is only replaced if it hasn't changed since it was read, otherwise the app merges again. CarPlay closes an open Favorites or Recents list (and its preview) when the account changes. The widget shows a trip or Drive Home only for whoever the app has open. Spotlight can no longer re-add the previous account's favorites after sign-out. Importing signed-out places leaves the ones the account didn't keep, and ones changed since you were asked. A Google budget pause for one account no longer holds back another, and an expired session isn't retried signed out while the signed-out allowance is paused. Rewriting a file keeps a stronger protection class, and the protection upgrade retries anything it couldn't change.
- Security review round 1 (Sol 6/10): a sync still in flight at sign-out can no longer write the old account's sync base back (which would have read its server places as deleted at the next sign-in); signing out while places haven't reached the server asks before removing them; signing out (or into another account) ends the trip in progress so its destination can't return to the widget; the signed-out list moved to its own iCloud keys and the old shared keys are left for devices that haven't updated; importing signed-out places removes only the ones imported; CarPlay's Favorites follow a sync applied on the phone; a 429 for the proxy's signed-out budgets pauses only signed-out calls (and lifts on sign-in), with a "sign in for more" note on the place card; bike routes with more than ten stops say so instead of dropping stops; file protection reaches files in nested folders once per install and never weakens a stronger class.
- Security: Sign in with Apple and Google send a one-time nonce (SHA-256 to the provider, the raw value to Kova's server), so a borrowed or replayed sign-in token is refused. If the server refuses a sign-in, nobody is signed in (no more "signed in on this device only" fallback when a server is set up). GoogleSignIn 9.0.0.
- Accounts: each account keeps its own Favorites and Recents on the phone, separate from the signed-out list. Signing in asks whether to add the places saved while signed out instead of merging them silently. Signing out (now confirmed) or deleting the account removes that account's places, the widget's trip and its Drive Home from the phone; they come back from the server when you sign in again. Anyone already signed in keeps their places.
- Security: the Drive Home link (`kovamaps://home`) asks before starting directions unless it comes from Kova's own widget; the car only follows the widget's link.
- Security: Tower announcement, message and update links open only over https on kovamaps.com (and its subdomains), apps.apple.com and testflight.apple.com.
- Traffic reports: your own reports are recognised again (the check compared upper- and lower-case ids), and other people's reports are no longer matched by who filed them; the server now masks that.
- Files that hold where you've been or are going (the trip in progress, cached place cards and routes, photos, crash reports) are stored with iOS data protection until the phone's first unlock.
- Security: the app no longer contains a Google API key. Place cards, photos, discovery shelves, and transit and bike routes go through Kova's server, which holds the key and keeps per-user, per-install and per-network budgets. If the server says no (over budget, signed out of an expired session, paused), the app quietly uses Apple's data and routing as it already did when Google was off.
- iOS • Opt in under Privacy & Data to repeat up to ten completed trips from Search with fresh directions from your current location. Touch and hold a trip to delete it (swipe in the search sheet's list), or clear them all in Settings. Trip history stays on this device and is separate from recent searches. Signing out or switching accounts clears the departing account’s trips and turns off recording. A trip in progress cannot be saved under the next account.
  - Review fixes (#64): Recent Trips now shows on Kova's full-screen Search page, which is where Search opens; it was only on the search sheet's list. A trip rerouted after passing a stop keeps every stop, not only the ones still ahead. Arrival recorded with the phone locked (CarPlay, a walk) now saves, and a list that can't be read yet is never replaced by the newest trip alone. Deleting an account, or its held copy expiring, removes its trips even when another account is open. Repeated stops are numbered (Stop 1, Stop 2), VoiceOver reads a trip as “Museum, Walk, 2 stops”, and repeating no longer empties the route cache. `docs/privacy.md` now describes the opt-in history and how to delete it.

## [1.0.0] build 84 - 2026-11-30
- Directions: a new Ride tab opens Uber or Lyft with your destination filled in (Lyft within the US, Canada and Puerto Rico).
- Indoor maps: floor plans for venues across the country now download when you first look and are saved on the phone, and a venue opens whole with the areas around it. Denver gate C31 and O'Hare gate L28 are now on the right floor.
- iPhone Duo, open: place and directions cards, map buttons and the Mapbox credits stay clear of each other, the clock and the keyboard; routes stay framed beside the docked card through folds and rotation; You, Discover and Settings keep a readable column in landscape.
- iPhone Duo: map buttons and Mapbox credits sit neatly in the right-hand column and corner on the open display.
- Directions: pulling the card down shows the whole route again, and lifting it back keeps the route clear of the card.
- Photos appear on search, Discover and guide results without a tap. Place card photos still load as you swipe to them, to keep costs down.
- Explore map: store names fill in as soon as they arrive.
- Map: tap a landmark icon, a building, or a mall or station's outline to open its card, as in Apple Maps; inside a floor plan a tap opens the store under it.
- Speed cameras and tolls show as signs on the map instead of a banner; the speed-limit sign turns red if you're over a camera's limit.
- Speed cameras: about 1,200 official cameras from Washington DC, Arlington VA, Baltimore, Lakeland, Osceola County FL and Chicago join OpenStreetMap's.
- GPS: steadier position and speed through tunnels, traffic jams and patchy signal, and fewer false reroutes near forks.
- Lanes: lane guidance is found more often and sooner, also shows on CarPlay cars' instrument cluster and head-up display, and is cleared on arrival.
- Settings: camera and toll alerts get their own Lock Screen notification instead of replacing the next turn; turning on background alerts asks for permission; Traffic off also removes traffic colors from the route; one voice mute per trip, shared by the phone and CarPlay.
- Trip time shows hours and minutes ("1:20") once a trip is over an hour, everywhere it appears.
- Speed sign, cameras and lanes follow the trip's own travel mode, so a drive started on CarPlay is always treated as a drive.
- Transit: the Mapbox credits no longer overlap the transit card in landscape.

## [1.0.0] build 83 - 2026-11-25
- CarPlay: fixed a crash when typing an address on the car keyboard; search waits for a pause in typing and the Search key previews the top result.
- CarPlay: places you pick or route to on your phone show up on the car screen with a Go button, and phone searches appear in CarPlay Recents.
- Widgets and Live Activities: old trips no longer linger after you arrive.

## [1.0.0] build 82 - 2026-11-25
- Lower Google costs: photos load as you view them, cheaper nearby search, Apple-first category lists, a per-device daily limit and a remote off switch.
- Indoor maps closer to Apple Maps: "Look Inside" labels, a floor list with a close button, zoom fade-in, 3D walls and dots for unlabelled places.
- Indoor: about 100 more gates placed on the right floor (Houston, Philadelphia, JFK and more), plus Capital One Arena, Boston Logan, SFO, Mall of America and King of Prussia.
- Lane guidance now covers Rhode Island and Massachusetts.

## [1.0.0] build 81 - 2026-11-24
- Indoor maps look like you've stepped inside: rooms coloured by kind (food, shops, restrooms and more) with outlines, the outside dimmed, the venue floor raised.
- Many more store names as you zoom in; Apple place searches paced so big malls no longer come up nameless.
- 83 more venues: 24 airports (PHL, CLT, MDW, STL, PIT and more), 54 malls and 5 stations.
- Floor buttons only for floors with something named on them.
- More mall store names from open data, placed on their stated floor; Hudson Yards stores on their real floors.
- Apple place results are kept in memory only, never saved on the phone.

## Earlier unreleased
- Indoor maps: Denver, Seattle, Minneapolis-Saint Paul and Houston Intercontinental airports, with their real floors; 45 more gates on their floor (from the gates around them); 13 unnamed shop units named from Overture Maps Places.

## [1.0.0] build 80 - 2026-11-24
- Lane guidance now shows at highway exits and forks, including New Jersey, and CarPlay shows up to 12 lanes.
- Indoor maps: 34 more airports, malls and stations; many more gates placed on the right floor; clearer room colors, labels and gate plates; instant floor changes.
- Settings: Map Data Licences under Acknowledgements.

## [1.0.0] build 79 - 2026-11-23

- Place card: the close, favorite and share buttons over the photo work again, and the photo viewer's close button closes it.
- Closing a place card leaves the map where it was instead of jumping away.
- Indoor maps: rebuilt airport, mall and station floor plans for 43 venues, with only real floors, fuller store directories, search by kind ("coffee", "gate b22"), and a Report a Problem option.

## [1.0.0] build 78 - 2026-11-23

- Updated Settings, including navigation, notifications, offline maps and cache controls.
- Expanded airport and indoor maps and filled in storefront labels in Explore.
- Improved GPS replay, lane guidance, rerouting and camera alerts on iPhone and CarPlay.
- Refined the Duo driving layout and restored its search-area switch.

## [1.0.0] build 77 - 2026-11-22

### Added
- Toll gantries and plazas, NYC DOT traffic cameras with a live picture, camera alerts on CarPlay, sign-style camera markers.
- Stop signs drawn as a STOP octagon, with an ALL WAY plate at all-way stops.

### Fixed
- During a trip the Mapbox wordmark and (i) sit in the screen's bottom-right corner on the Duo, not ~110pt in from it.
- The road-name pill sits just above the trip bar instead of 50pt up, clear of the wordmark.

## [1.0.0] build 76 - 2026-11-22

### Fixed
- CarPlay speed sign: the car screen kept the trip's first limit up for the whole drive (15 mph on SR-528 and I-4 in build 74, 43 in a later test) although every new limit was handed to it. Its hosting controller ignored later updates; the badge is now rebuilt whenever what it shows changes, and checked on every fix. Confirmed on an iPhone 17 Pro Max's CarPlay: 35, 45, 55 mph along the Orlando drive.
- Indoor maps: the Overpass query asks for `out body geom` so multipolygon terminals and stations (JFK T5/T7/T8, Penn Station, Grand Central and others) come back with their outlines, and a relation member with a blank role counts as outline (Penn Station). Bundled and CDN cells still need rebuilding with the fixed script. Found by the Android thread.
- Speed limit: optional field diagnostics (`KovaSpeedDiag` launch default or `KOVA_SPEED_DIAG=1`) write Documents/speed-diag.log on test phones.

## [1.0.0] build 75 - 2026-11-22

Found on build 74's Florida CarPlay drive.

### Fixed
- Speed limit: the sign no longer freezes when location fixes are rejected. Build 74 kept the airport's 15 mph up on SR-528 and I-4 for the whole drive. An unconfirmed limit now comes down after 45 s even while fixes are unfit to judge by, and fixes matched to the route are taken up to 100 m accuracy.
- iPhone Duo: the "Search area" chip on the search page is a working switch between around this map and near you (it was a label that looked like a button).

## [1.0.0] build 74 - 2026-11-22

/collab round 9 on build 73 (Sol 8/8/9, Astra 8/8/9).

### Fixed
- Lanes: no lane arrows borrowed from a separate junction just before the turn; the OpenStreetMap fallback only takes a road that actually reaches the junction, never a parallel frontage road.
- Speed limit: the sign takes the road under the car. A neighbouring road with a better data source no longer wins, the live OpenStreetMap lookup picks the nearest road (the bigger one only at a junction), and the NYC lookup searches 20 m instead of 60 m.
- Tests: five regressions for these cases.

## [1.0.0] build 73 - 2026-11-19

/collab round 8 on build 72 (Opus 9/9/8.5, Fable 8.5/9/8.5; Sol and Astra stopped at their usage limit, partial notes taken).

### Fixed
- Lanes: OSM is not asked for a turn worked out from the geometry, so one Mapbox failure there is retried instead of storing an empty answer that hid the junction for 30 days; the geometry identity covers 400 m back and 500 m on by distance, with the pivot's place in that window, and is safe on an empty route; a load takes its identity first, and clearing voids a disk read still out.
- Tests: OSM not asked for derived turns, fingerprint ignores changes far from the junction, the sparse S-curve test now fails on the old next-vertex pick.

## [1.0.0] build 72 - 2026-11-19

/collab round 7 on build 71 (Sol 8/8/8.5, Astra 8/8/8.5, Opus 8.5/8.5/8, Fable 8.5/8/8).

### Fixed
- Lanes: a load holds an identity checked after the disk read (hit or miss), voided by geometry changes, resets and clears; obsolete answers are never stored; a stored answer is used only if today's route leaves the junction the same way to within 6 m (150 m on), so a shallow fork's other arm never reuses it; OSM with a geometry-derived turn shows no strip (Mapbox only for those steps); the geometry identity covers just the stretch the trace reads, so a match swapped in far ahead does not blank the strip; request gaps use uptime, so a clock set back cannot block lookups.
- Speed limit: a lookup from the car's position pays a jump's owed re-ask, so a valid one is not cancelled at the end of the cooldown.
- Tests: future-stamped fix, second jump inside the cooldown, clock-fault recovery expiring on time, reset clearing jump state, a real sparse S-curve, OSM derived turns lighting nothing, shallow fork arms getting different keys.

## [1.0.0] build 71 - 2026-11-19

/collab round 6 on build 70 (Sol 7.5/7.5/8, Astra 7/7/8, Opus 8/7.5/8, Fable 8/7.5/8).

### Fixed
- Lanes: a request still out when the route's line changes is cancelled, and only the request that owns the slot, for the line still on show, can publish; the geometry identity covers every point; the cache key holds the way out near and far and the turn as worked out (v3), so fork arms that run side by side stay apart; the side and approach points are interpolated at exact distances; OSM with a geometry-derived turn lights only unmistakable paint ("keep on" lights nothing, a slight bend only slight or merge lanes on that side).
- Speed limit: a jump owes a fresh lookup that is paid when the 10 s cooldown ends; recovery from a clock fault reopens lookups and clamps dates set under the bad clock; reset clears jump state.

## [1.0.0] build 70 - 2026-11-19

/collab round 5 on build 69 (Sol 7/7/8, Astra 7/7/8, Opus 7.5/7.5/8, Fable 8/8/8).

### Fixed
- Lanes: the pass cut-off no longer lets a dense return pass back into the window (regression in 69); no trace means no lanes from any source (no OSM guess from the car's course); the side of an unlabelled exit comes from the road 60 m on, not the 200 m chord, with a 4 degree band, and "keep on" lights only lanes that carry on; OSM understands the derived names; new geometry for a step clears what was worked out for the old line; the in-flight slot is held by a token; a stale marker is cleared only by its own request.
- Speed limit: fixes over 10 s old or 5 s in the future by the clock are not used; recovery from a future-stamped fix invalidates earlier answers; a jump needs more than 30 m (and both fixes' uncertainty), and re-asks at once at most every 10 s.
- Car: your speed is converted for the unit on show, so a unit change never shows 60 mph as 60 km/h.

## [1.0.0] build 69 - 2026-11-19

/collab round 4 on build 68 (Sol 7.5/7.5/8, Astra 7.5/7/7.5, Opus 7/8/7.5, Fable 7.5/8/7.5).

### Fixed
- Lanes: Apple names no maneuver for gentle exits and forks, so the side comes from the route's own bend there (exit lanes were being dropped in build 68); each lit lane is checked against the turn on its own; navigation's index disagreeing with the geometry gives no lanes rather than a guess; the window stops at another pass judged on segments; a stale strip is marked for refresh when shown, a refresh is never cancelled and restarted mid-flight, and stale state clears on a step change; the car reads the route and its index together; the memo follows new geometry.
- Speed limit: only a taken fix may confirm a limit or start a lookup; every impossible jump invalidates earlier answers and asks again at once; a future-stamped fix cannot freeze expiry; the car publishes the number and its unit together; unchanged values are not reassigned.

## [1.0.0] build 68 - 2026-11-19

/collab round 3 on build 67 (Sol 7/6.5/7, Astra 7/6.5/7, Opus 7.5/7/7, Fable 7.5/8/7).

### Fixed
- Lanes: the junction comes from navigation's own route index for the maneuver, and the trace stops where the route returns to the junction, so another pass is never used; lit lanes must point the maneuver's way (straight lanes borrowed from a node before a left turn are dropped; ramps and forks accept same-side and straight; roundabouts and U-turns exempt); a stale strip whose refresh failed retries after its wait; the trace and key are worked out once per maneuver with flat-earth distances, no route walk per fix; the phone only shows lanes loaded for the current step.
- Speed limit: a late answer keeps the time it was asked and is judged by the same rule as the sign; fixes not newer than 0.2 s are ignored; a GPS jump no longer clears the sign but invalidates answers asked before it; standing still uses the fix's speed; the 60 s rule needs 200 m; the car confirms from the prefetched table every fix while a live lookup hangs.
- Car badge: right-aligned so muting does not shift the sign; the mute icon stays white.
- Tests: speed-limit expiry with a stepped clock (stopped, highway, out of order, jump), lanes for the right pass, fork arms, straight-for-left dropped.

## [1.0.0] build 67 - 2026-11-19

/collab round 2 on build 66 (Sol 7/6/7, Astra 6.5/6/7, Opus 7/7/7, Fable 7/7/6).

### Fixed
- Lanes: the junction is found by distance along the route, so a route that passes straight through first or loops back picks the right pass; the way out is measured 200 m on, and the maneuver is in the cache key, so the two arms of a highway fork never share lit lanes; a lit strip that only turns the other way from the maneuver is dropped; a divided junction can take lanes from its entry node, never one after it; a Mapbox failure plus OSM "nothing" is not stored; lanes with none lit are inconclusive; cancelled lookups do not back off; stored arrows show even while a refresh is backing off; the old junction's arrows clear on a step change before any wait.
- Speed limit: the fix's accuracy, speed and time are kept; steps are judged by plausible speed, not a 150 m cap; standing still does not count as driving; cleared after 400 m and 25 s unconfirmed (or 60 s moving), so braking does not clear it; a new request supersedes the old at dispatch, and clearing no longer throws away a fresh answer on its way.
- Car: the muted icon sits beside your speed, so the badge does not grow, and VoiceOver says "Voice muted".

## [1.0.0] build 66 - 2026-11-19

/collab round 1 on build 65 (GPT 6.1 Sol, GPT 6 Astra, Opus 5.5, Fable 5.2).

### Fixed
- Lanes: the cache key holds the way in and out of the junction, so another turn there never reuses these lit lanes; only the junction's own intersection counts (no borrowing a neighbour's lanes); the first visit on a route that loops back; one fallback, failures back off 30 s then 2 min; Mapbox "no match" counts as a failure, not "no lanes"; endpoint-only waypoints; Mapbox's preferred lanes used when given; 300 m after the junction so exit ramps match as ramps.
- Speed limit: cleared after 400 m or 25 s of driving with no confirmation, counted by driven distance, checked on every fix even while a lookup hangs; a late answer cannot overwrite a newer one.
- Car: mute sits with Add Stop, away from End, and a muted voice shows a small speaker icon over the speed sign.

## [1.0.0] build 65 - 2026-11-19

### Changed
- Lane arrows come from Mapbox (matched on the route around each junction), with OpenStreetMap only as a fallback. The free Overpass server was not answering, so no lanes showed on build 64.
- Car: speed sign back in its stacked spot; the mute button moved to the top bar beside End, leaving three map buttons so the sign has room.

### Fixed
- A speed limit not confirmed for 400 m is taken down instead of staying up (the airport road's 15 stayed on for miles of the 528 on build 64).

## [1.0.0] build 64 - 2026-11-19

### Fixed
- Car: your speed sits beside the speed limit sign instead of under it, so it no longer touches the map buttons.

## [1.0.0] build 63 - 2026-11-19

### Changed
- Lane arrows go up half a mile before a junction at highway speed (45 mph and up), a quarter mile in town; once up they stay until the turn even if you slow for the exit.
- Car lane row: bigger arrows filling Apple's 120x18 lane-row size, with the lanes to use on a light pill.
- Phone lane bar: much larger arrows, Google-style blue highlight on the lanes to use.

## [1.0.0] build 62 - 2026-11-18

Lane review rounds 2 and 3 (GPT 6.1 Sol, GPT 6 Astra, Opus 5.5, Fable 5.2).

### Fixed

- **The lane row fits Apple's 120 x 18 point space** with each lane's arrows scaled to its own cell; junctions over eight lanes show the turn card alone.
- **The lane row holds steady:** on within 400 m, off past 450 m; kept when "Then" changes; kept when a refresh is refused; the turn card's distance never jumps back.
- An Overpass answer that reports a timeout is not saved as "no lanes".

## [1.0.0] build 61 - 2026-11-18

Lane review round 1 (GPT 6.1 Sol, GPT 6 Astra, Opus 5.5, Fable 5.2).

### Fixed

- **Lanes show as Apple's lane row** (a second card under the turn, arrows only, sized to fit), not as a small picture on the turn card; the turn card's distance keeps counting down.
- **Lanes belong to their own turn:** a lookup for the junction just passed never labels the next one; lane state resets with each trip; a refused lookup is tried again.
- The lane row never covers the "Arrived" card. The Dashboard card's route line uses the new colours.

## [1.0.0] build 60 - 2026-11-18

Compared with Google Maps and Apple Maps on the CarPlay Simulator down the Turnpike (2026-11-18).

### Changed

- **The route line looks like Google's:** a brighter blue with a dark outline nearly twice as wide, so it reads as sitting on your side of a divided road.

### Added

- **Lane arrows on the car's turn card.** Within 400 m of a junction OpenStreetMap has lane markings for, the car shows the lanes under the turn, the ones to be in bright and the rest dimmed, as Google's and Apple's car maps do.

## [1.0.0] build 59 - 2026-11-18

Builds 57 and 58 on the CarPlay Simulator: the Dashboard card's Home and Favorites buttons still do nothing, and the phone's logs show no Kova activity at the tap. This build logs each step of that path (tap received, link opened and its result, the car's screen receiving the link, the car controller taking the shortcut) to find where it stops.

## [1.0.0] build 58 - 2026-11-18

CarPlay review round 4 (Opus 5.5, Fable 5.2).

### Fixed

- **"Drive Home" on the phone's widget opens directions home**, as the Siri shortcut does (it opened Kova to the plain map).
- **The car's map waits for Kova's screen to come forward** before drawing, even when the Dashboard's link arrives first, so two Kova maps never draw at once.
- A Dashboard button that fails to bring Kova forward is logged; the widget stops offering Drive Home when no favorites load.

## [1.0.0] build 57 - 2026-11-18

Build 56 on the CarPlay Simulator: **Kova's Dashboard card works** (Kova's map in the Dashboard's map slot, Home and Favorites beside it; tapping the map opens Kova). Its Home button did nothing visible.

### Fixed

- **The Dashboard card's Home and Favorites buttons open Kova on the car** and show the trip home or the saved places. They now open Kova's own link (`kovamaps://`), the way Apple's CarPlay navigation sample brings its main screen up.

### Added

- **The Kova widget offers "Drive Home"** when there's no trip (with a Home saved), on the phone and on CarPlay's widget screen; a tap in the car opens Kova with the trip home ready.

## [1.0.0] build 56 - 2026-11-18

CarPlay review rounds 2 and 3 (GPT 6.1 Sol, GPT 6 Astra, Opus 5.5 at 8.5 to 9; Fable 5.2's round 2 must-haves in).

### Fixed

- **Kova's car map starts off the window when it connects behind the Dashboard**, so two Kova maps never draw on the car at once; both maps are re-sized when they come back on show.
- **A delayed Home tap on the Dashboard card is given up** when the driver picks anything else first.
- **The close view holds through the last turn of a trip** too, and a new trip doesn't inherit the last one's turn hold.

## [1.0.0] build 55 - 2026-11-18

CarPlay review round 1 (GPT 6.1 Sol, GPT 6 Astra, Opus 5.5).

### Fixed

- **Only one Kova map draws on the car.** The car's main map comes out of the window and its glide pauses while the Dashboard (or another app) is in front, and a trip started from the phone in that state waits paused.
- **The Dashboard card shows the trip's route line**, and stays on show under Siri, calls and notifications.
- **Home and Favorites on the Dashboard card** wait for the car's map (and, for Home, a location fix) instead of being lost; a tap more than 30 seconds old is dropped.
- **Zoom:** a new trip starts from the automatic zoom; the zoom-in for a turn never comes closer than 15 seconds of road, so highway step changes don't pull the map in.
- **The close view holds through a turn** (6 s or so after the step moves on) instead of pulling out mid-corner.
- The Dashboard card's map waits off the window if the card connects while Kova's full map is in front, and the phone's map keeps to the car's frame rate while the card draws.

## [1.0.0] build 54 - 2026-11-18

### Fixed

- **Kova's CarPlay Dashboard card.** Build 53 on the CarPlay Simulator never showed Kova's map on the Dashboard: the setting that turns it on sat outside the scene section of Info.plist, where CarPlay looks for it, and the card's connect and disconnect methods now carry the exact Objective-C names CarPlay calls (they are optional, so a mismatch fails silently). The card logs when it connects.

## [1.0.0] build 53 - 2026-11-18

On a drive down Florida's Turnpike (build 51) the route and the dot were drawn on the carriageway coming the other way: a picture that tells a driver to cross into oncoming traffic. Routes come from Apple and are drawn on Mapbox's map, which is built from different road data; on a 2.4 km stretch near US-27 Apple's line runs 20 m to the left, on Mapbox's other carriageway. Reviewed over six rounds by GPT 6.1 Sol, GPT 6 Astra, Opus 5.5 and Fable 5.2 (final: 8.5 to 9 on correctness, smoothness and polish).

### Fixed

- **Driving routes are drawn on the map's own roads.** Each route is walked over Mapbox's road graph (Map Matching), which knows which way each carriageway runs, so the line and the dot are on the side the car is on. Every stretch is checked against Apple's (distance, order, turns, length, detours, joins) and kept as Apple's where it doesn't pass; stretches that got no answer are tried again quietly during the trip. On the Turnpike stretch: 18.5 m off before, 0.0 m after. Orlando to Miami (378 km) is fully matched in under 3 s. Can be switched off from Kova Tower (`route_road_matching`).
- **The route line is as wide as the road it is on** at every zoom, as Google's and Apple's are, instead of a fixed thread.
- **The Mapbox logo and info button sit bottom right during a trip**, clear of the road ahead and the recenter button.

## [1.0.0] build 52 - 2026-11-18

### Added

- **Kova on the CarPlay Dashboard.** The CarPlay home screen can show Kova's map card, as it does Apple Maps', with Home and Favorites shortcuts. The car sets the card's size. The card's map is kept light (flat, 30 frames a second, off the screen when the dashboard isn't showing).
- **Zoom on the car during a trip.** + and - are back beside the overview and voice buttons; the zoom you pick holds for the trip.

### Changed

- **The car's map comes in close for a turn**, as Apple's does: down to about 250 m of road ahead at the turn, back out once it's behind. The browse map zooms one step closer than before.

## [1.0.0] build 51 - 2026-11-17

Round 15 review fixes (GPT 6.1 Sol, Opus 5.5, GPT 6 Astra).

### Fixed

- **A parked car's map rests.** A fix with no speed (indoors, not from GPS) kept the car's browse glide chasing GPS wander, redrawing the map every frame while parked. No speed now counts as stopped.
- **The car's map keeps its framing when its safe area changes.** A route preview or overview refits with room for the card; the browse map takes the new insets without a jump.
- **A guide opened on the phone while a car is connected has its map.** The phone's map comes back for a guide, and a guide or a picked place opens on itself, not on your location.
- The speed under the car's limit sign has a near-solid backing, so map labels no longer show through it.

## [1.0.0] build 50 - 2026-11-17

### Fixed

- **The blue dot glides on the car's browse map.** With no trip, the dot was placed at each GPS fix and the map eased after it for 0.4 s, so the dot jumped ahead once a second and then sat still. It now moves every frame, as it does during a trip.
- **Zoom on the car's browse map stays where you put it.** Each fix reset the zoom to 15, undoing + and - within a second.

## [1.0.0] build 49 - 2026-11-16

Build 48 froze on a real car screen a few seconds after Kova opened (iPhone on iOS 27.3 beta 1), and CarPlay dropped. No Kova crash was recorded; Apple's CarPlay daemon (carkitd) was overloaded at the time. On the desk CarPlay Simulator over a cable, build 48 did not freeze in about 10 minutes of browsing and simulated driving.

### Fixed

- **Only one map draws while a car is connected.** The phone took its map away only during a car trip; browsing or previewing on the car, both maps drew at once, which is what froze the car before. The phone now says "Kova is on your car's screen", as Apple Maps does, with search still there and a Show Map on iPhone button.
- **The car's map is back to build 47's load.** Build 48's building shapes on the car pulled in a second full set of Mapbox street tiles and always ran; they now sit behind the car screen detail setting (off by default), as the trees do.
- A failed-stop notice from one car trip no longer shows on the next. A building tile that fails to read is tried again.


### Added

- **The routes not chosen are drawn grey in the car's trip preview,** under the chosen one, and the button reads "More Routes", as Apple's does.

### Data

- **Posted speed limits for seven more Florida places,** about 87,000 streets: Pasco County, Clay County, Clearwater, Palm Bay, Gainesville, Fort Lauderdale and Martin County's maintained roads.
- **New York's trees** finished loading and are on the file host (78,716 tiles).

### Held back

- **The added Florida houses are switched off** (`BuildingFootprintService.isEnabled`). 3.2 million buildings from Overture's open set were put on our file host as "the houses Mapbox lacks", chosen as those whose source is not OpenStreetMap. Checked against Mapbox's own street tiles, Mapbox already draws most of them: 95% of ours in Mascotte, 90% in North Port, 79% in Haines City, 66% in Lehigh Acres. Drawn as well, a house was two boxes flickering through one another. The code and the files stay; the files need cutting down to what Mapbox really lacks before this is turned on.

### Fixed

Found by Claude Opus 5.5 reviewing everything since build 47 (7.5, 7.5, 7 before these).

- **The car's buildings kept their day colour at night.** Day to night is a setting of the same Mapbox style, not a new one, so nothing told our layers to recolour: pale glowing shapes on the night map until the next tile.
- **In town the car showed Mapbox's buildings in 3D and ours flat beside them.** Ours now hand over from flat to standing over the same stretch of zoom.
- **Every retry re-sent every house to the map.** With a neighbouring tile failing (offline), 12,000 buildings were handed over again each minute, unchanged. Nothing is sent unless the set of tiles changed.
- **The phone and the car each downloaded and held the same tiles.** One shared store, and a 50 MB cache on disk of its own.
- **A refused request emptied a town for the session.** Only "no such file" means there is nothing to add; anything else is tried again.
- **Pinching across one zoom level tore the houses down and rebuilt them each way.** Fetched from close in, dropped only from well out.
- **Houses given a height of a metre or two were slabs on the ground;** none is drawn under 3 m.
- **The car's flat shapes started at zoom 13,** where a house is a pixel: now 14. They also stay above the green ground, and sit behind the same remote switch as the trees.
- **Offline with a stop dropped, the phone no longer said it was offline** or tried the route again when the network came back.
- **A preview that arrived after a trip had started on the phone replaced the trip on the car;** the list of previewed routes was never emptied.
- **"Turn left onto Exit 7 Rd" was read as exit 7.**
- **A place picked from the car while the arrival card was up did nothing.** The card is closed and the preview shown.
- **There was no way off the car's trip preview but to start the trip.** A Cancel button takes the card and the lines away.
- **A stop added while off the route with no signal** was said as a failed stop only; the phone also says it is offline and tries again.
- **Each day-to-night change on the car handed every house to the map again;** only the colour changes now.
- **A stop that could not be added was only spoken on the phone;** with the voice muted there was nothing. A short notice shows as well, and says so when the reason is being offline.
- **A slow answer to an earlier tap put its preview up after a newer one, or after Cancel.** Only the newest ask is answered.
- **The car's preview framed the chosen route only,** so a bypass could run off the screen and the map moved when it was picked. It frames every route on offer.
- **The short form of an exit card dropped the number** ("I-4 E"); it is "Exit 259".
- **Directions asked for from the arrival card came up after the trip was ended by hand.** Ending a trip, from the car or the phone, drops them.
- **The failed-stop notice lay over the lanes, a camera alert or the offline line,** and one left up at the end of a trip opened the next. It is a row under them, and ends with its trip.
- Import scripts: a building on the seam between two fetch boxes was dropped from both, and a tile on the seam kept only the last run's half.

## [1.0.0] build 48 - 2026-11-15

Build 47 was scored 8.5, 8.5 and 8.5 (correctness, smoothness design, polish) by all three reviewers, GPT 6.1, Claude Opus 5.5 and GPT 6 Astra, with no must-haves left, and was made the public build (Kova Beta).

### Added

- **Building shapes on the car's map.** Apple's and Google's car maps show them while driving; Mapbox's own appear only from about zoom 15 and the car's driving view sits below that, so ours showed roads over bare ground. The same buildings are drawn flat under the roads from zoom 13 and fade out where Mapbox's 3D ones take over (`MapboxBuildingShapes`).
- **Up to three routes in the car's trip preview,** with a Routes button, as Apple's and Google's offer. The one picked is the one drawn and driven.
- **Exit numbers on the car's turn card:** "Exit 259 · I-4 E", "Exit 12 · Tampa".

### Fixed

- **On the phone, a stop that could not be added was dropped without a word** when it happened at arrival, or said as "Couldn't find a new route". It is said as what it is.


## [1.0.0] build 47 - 2026-11-15

Build 46 was run on Apple's CarPlay Simulator from the iPhone Duo (every frame changed, 19% of a core, a stop added from the car rerouted the trip) and scored the same by all three reviewers: correctness 8, smoothness 8.5, polish 8.5. They named the same two correctness faults.

### Fixed

- **A route worked out before a stop was passed could be put in place after it** (a faster-route offer accepted late, or a reroute that came back late). It still went through the passed stop, and when the car reached that stop's place on it the next stop was counted as done and dropped from the trip. Passing a stop now counts as a change to the trip (`itineraryRevision`), which withdraws such an offer; and a reroute whose stops changed while it was out is not adopted but asked again.
- **A stop still waiting for a route when the car arrived disappeared without a word.** The driver is told it was not added.
- On the phone, a reroute failure after arriving no longer says "Continuing on the current one", and a new trip no longer inherits the old trip's "already said so" flag.


## [1.0.0] build 46 - 2026-11-15

Build 45 was scored by three reviewers: GPT 6.1 (8, 8.5, 8.5), Claude Opus 5.5 (8, 8.5, 8.5), GPT 6 Astra (7.5, 8.5, 8.5). Smoothness and polish are at the 8.5 bar with all three; this build is their correctness lists, which agreed.

### Fixed

- **A faster-route offer worked out while a stop was being added could still be taken,** dropping the new stop. An offer is tied to the state of the stops when it was asked for (`itineraryRevision`), checked when the answer comes back and again when it is accepted.
- **With one place on the trip twice, a failed stop took off the wrong one.** Each stop keeps its identity through the whole itinerary.
- **A stop waiting for a route stayed pending after the trip ended or arrived,** and one picked after arriving went onto the trip with nothing to route it. Pending stops are settled at arrival and at the end, and a stop is refused, with a word, when there is no trip to add it to.
- **A reroute left waiting by a trip that had been replaced rerouted the new trip** (build 45), saying "Rerouting" and replacing the route just chosen. A waiting request runs only for the trip that asked.
- **The trip was still saved under the mode picker's mode on every fix,** and speed limits, camera alerts and lane hints followed the picker. All of it follows the trip.
- **A reroute while the phone's map was out of view skipped saving the trip and updating the Live Activity** (build 45, which released the screen's hooks when it left view). The hooks stay in place, one slot each.


## [1.0.0] build 45 - 2026-11-15

Build 44 was run on Apple's CarPlay Simulator from the iPhone Duo (300 of 300 frames changed, 19% of a core, a stop added from the car through the shared rerouter) and scored by three reviewers: GPT 6.1 (7.5, 8.5, 8.5), GPT 6 Astra (7.5, 8.5, 8), Claude Opus 5.5 (8, 8, 8). All three called the shared rerouter the right structure and named the same remaining faults.

### Fixed

- **A stop added to a new trip while the old trip's reroute was still out was never routed.** The stale answer threw the waiting request away with it. What was asked for meanwhile now runs, whichever trip asked.
- **The same place added twice was treated as one stop.** Each added stop has its own identity, and is confirmed or taken back once.
- **A new route was saved under the mode picker's mode, not the trip's** (a drive started from the car, picker on Walking, came back after a relaunch as a walk), and the picker also switched off traffic refresh and faster-route checks for such a trip.
- **A faster-route offer could be accepted after the trip or its stops had changed,** putting the old trip's road under the new one. Offers carry their trip and stop count and are withdrawn when either changes.
- **A bicycle trip on the phone lost its frame-by-frame route line** (build 44).
- **An expired speed came back** when the car's map was recentred. It shows only while fixes are arriving.
- **Off the route with no signal, the car put up an alert every fifteen seconds.** It says so only when a stop had to come off.
- **A stop added before the first fix vanished without a word.**
- **After leaving the route, the car kept the name of the road it had left.** It takes the new road's from the first step, or shows none.
- The phone's screen releases its hooks into the rerouter when it goes away; the rerouter no longer holds the trip in a way that could outlive it.


## [1.0.0] build 44 - 2026-11-15

Build 43 was run on Apple's CarPlay Simulator from the iPhone Duo (every frame changed across a 100 second drive; the "Then" line, the short-trip preview, car search and the car's reroute all seen working; the arrival card not reached) and scored by three reviewers: GPT 6.1 (7.5, 8, 8.5), GPT 6 Astra (7.5, 8, 8.5), Claude Opus 5.5 (7.5, 8, 8). All three said correctness would not reach 8.5 by patching, and named the same smallest structural change: one place that reroutes a trip.

### Changed

- **A trip in progress gets its new routes from one place** (`TripRerouter`, owned by the trip). The phone's screen and the car each used to reroute for themselves, and every review round found a new fault where they met. There is one request at a time; a request that arrives while one is running waits and runs after it; each knows the trip it was for and the stops it carried, and commits or takes back only those; nothing is applied once arrived. Both screens use it, so a reroute from the car has the same settings, blocked roads and traffic colours as one from the phone. Tested with a stand-in for the route service: a stop added mid-reroute is routed, a failure takes off only its own stop, an answer for a replaced trip is dropped.
- **A trip knows how it is being made** (`NavigationViewModel.travelMode`, set at the start). Reroutes use that, not the mode picker; a bicycle trip is no longer taken for a drive by the car.

### Fixed

- **A stop added while a reroute was running was never routed through,** and showed up as a detour at some later reroute.
- **A new trip started over an old one on the car ran on the old trip's session,** which was never finished; started from the car during an arrival, it had no turn card. A different trip now gets a new session.
- **The speed worked out from fixes wobbled** (2.4, 3.0, 2.4 at a steady crawl) and dropped to zero at ten fixes a second. It is measured over the last few seconds of fixes; tested steady at one and ten fixes a second.
- **The speed stayed on the car's map after fixes stopped** ("25 mph" for a minute in a parked car, seen on the car screen). It is taken down after three seconds without one.
- **The road name went blank after every reroute** (build 43) for the rest of that road.
- **A dot ahead of a stopped car crept backward for up to half a minute.** It starts again from the car beyond 15 m, and closes smaller gaps at up to 3 m/s.
- A faster-route offer worked out for one trip could be shown on the next.


## [1.0.0] build 43 - 2026-11-15

Build 42 was run on Apple's CarPlay Simulator from the iPhone Duo (448 of 449 frames changed, 20% of a core; with fixes cut for 20 seconds the picture kept moving and the dot stayed on the route) and scored by three reviewers: GPT 6.1 (7, 7.5, 7.5), GPT 6 Astra (7, 7.5, 7.5), Claude Opus 5.5 (6.5, 7.5, 7.5). None counted lane guidance or junction pictures against it. Their must-have lists for 8.5 overlapped almost entirely; this build is those lists.

### Fixed

- **A trip started within ten seconds of arriving was ended by the arrival timer** (build 42), and had no turn card until then. The arrival belongs to the trip that arrived (`NavigationViewModel.tripGeneration`).
- **"Rerouting" straight after "You have arrived".** Pulling into the car park is off the route. Nothing reroutes once arrived.
- **A late reroute answer was treated as a failure on the trip that replaced it** ("Couldn't find a new route"), and one to the same destination was applied. Routes are applied only to the trip they were asked for, and a stale one is dropped without a word.
- **A bicycle trip could be rerouted as a drive.** The trip's own mode is kept; only a trip the car started is taken to be a drive.
- **A stop that failed to route stayed on the trip when the phone was doing the rerouting.** It comes off again whoever reroutes (`rollBackPendingStop`).
- **Clearing the car's search box let the search before it refill the list.**
- **A crawl with no speed in the fixes read as standing still** (build 42). Speed is measured against a fix two seconds back and against the worse of the two fixes' uncertainty; with neither speed nor clear movement the last speed fades out.
- **After a tunnel, a dot far ahead of a stopped car backed up for a minute and a half.** It starts again from the car and glides over.
- **A jump lost its glide, and a glide in progress could sweep across a later jump.**

### Changed

- **"Then" shows only when the two turns are close together** (300 m of road between them), not when this turn is near and the next is miles on. It comes on under 300 m and goes off over 400.
- **The road name is cleared when it is not known,** where the last road's name used to stay up.
- The trip preview no longer says "via via".


## [1.0.0] build 42 - 2026-11-15

The bar for this work is now 8.5 out of 10 from every reviewer on correctness, smoothness and polish. Build 41 was scored by three: GPT 6.1 (7, 7, 7), Claude Opus 5.5 (7, 7, 6.5) and, new this round, GPT 6 Astra (6, 6.5, 7). Each gave an ordered list of what would take its own score to 8.5. This build is the must-haves the lists share, and the bugs the newcomer found that three rounds had missed.

### Fixed

- **A drive started from the car could be rerouted as a walk.** The phone's reroute used whatever the mode picker was last left on, and a trip started from the car never sets it. It uses the trip's own mode now, and an answer that arrives after the trip has ended and another begun is dropped.
- **Two places with one name in the car's search both led to the first.** Each row carries its own place. A slow earlier search can no longer overwrite a later one's results.
- **A stop that no route could be found through stayed on the trip** and came back at the next reroute. It is taken off again.
- **A trip started from the car did not ask to keep fixes coming with the phone locked.**
- **The car's reroutes and added stops ignored the toll and highway settings.** They go through the same service as the phone's.
- **Each of the trip's callbacks has its own owner token,** so a disconnecting car clears only what it installed.
- **Matching a point to the road measured the error to one place and returned the distance of another** (build 41), which could move the dot 120 m in a step after a tunnel.
- **Speed worked out from fixes counted GPS jumps as driving.** Only movement larger than the two fixes' own uncertainty counts, up to 60 m/s.
- **The turn card showed the whole trip's time** beside the distance to the turn.

### Changed

- **The dot's motion is one small tested unit** (`RouteDotMotion`): a moving car, a stopped one, and one whose fixes have stopped. It coasts at full speed for 1.6 seconds without a fix and comes to rest by 5 (it used to stop dead at 1.6); stopped, it holds against GPS wander and comes back if it overshot; its speed is eased over a quarter second; it joins the road from elsewhere in a half-second glide where it used to appear there. Tests cover no reversal, coming to rest in a tunnel, no jolt, and the stopped cases.
- **Arrival stays on the card for ten seconds** ("Arrived at ..."), as Apple's and Google's do. The screen used to go back to a bare map the moment the car was within 30 m.
- **The next turn but one is shown** when it follows within 300 m (CarPlay's "Then").
- **The road being driven is given to the car** for its own display.
- **The trip preview** says "via" the main road, no longer repeats the time, the distance or the place's name, and frames the route clear of the bar and the buttons.
- Back from the whole-route view the map turns round quickly. The speed under the limit sign is larger.

### Not done from the lists

- Lane guidance and junction pictures (the route source gives none), route alternatives in the preview, exit numbers on the turn card, and moving voice and rerouting out of the screens into one trip service.


## [1.0.0] build 41 - 2026-11-15

Build 40 was run on Apple's CarPlay Simulator from the iPhone Duo and reviewed a third time by GPT 6.1 and Claude Opus 5.5.

On the car screen: every frame changed across 30 seconds of the Florida drive and 44 seconds through Carmel, Indiana (a trip started by typing on the car's own keyboard, on a route with roundabouts); the whole-route view kept the dot moving and eased back; unplugging dropped Kova to 1% of a core and replugging resumed the trip; the car rerouted itself when the drive left its route. Load 21% of a core on the highway, 29% in town.

Both reviewers: correctness 6, smoothness design 6, polish 7, and "ship, with these fixes". The fixes they both named are below.

### Fixed

- **Unplugging the car could leave the phone with no voice and no rerouting** (new in build 40). The car handed the trip's callbacks back on disconnect, without checking they were still its own. Opened after the car connected, the phone's screen had replaced them, and the car then cleared the phone's. The trip now records who installed them (`NavigationViewModel.callbackOwner`) and the car clears only its own.
- **The dot's speed lurched on each fix, and it could still step backward.** Build 40 closed on its target with a 0.18 second lag, so a fix that disagreed by two metres swung the dot's speed by eleven metres a second; a fix more than 25 m behind pulled it back; and with fixes stopped (a tunnel) it crept on and snapped back, over and over. The dot now moves at the car's speed plus a correction spread over about a second, between zero and 1.6 times the car's speed, so it cannot reverse; a stale fix stops carrying it on; only a jump of more than 40 m moves it at once.
- **A stopped dot stayed wherever it had got to,** even ahead of the car. It closes on the fix.
- **No speed in a fix was read as stopped** below 11 mph, which froze the dot in crawling traffic on a phone that reports none. The speed the fixes imply is used from walking pace up.
- **A trip started at a standstill could face the wrong way** until the car moved. It faces along the road ahead.
- **Back from the whole-route view the zoom took about seven seconds to finish.** The quick settle is held until it lands.
- A trip change queued at disconnect could still reach the car's templates; "East West Expressway" was shortened to "East W Expy".

### Known, not fixed

- A reroute made by the car (phone's screen never opened) uses Apple's directions without the toll and highway settings, and without traffic colours.
- Coming back onto the route after being off it, the dot is put on the road in one step.
- After the whole-route view the map can take up to three seconds to turn back to heading-up.


## [1.0.0] build 40 - 2026-11-15

Build 39 was run on Apple's CarPlay Simulator (the picture changed on every one of 240 recorded frames, 19% of a core) and reviewed a second time by GPT 6.1 and Claude Opus 5.5. Both found that build 39's own change to hold the dot on the road was wrong on curves, and both proposed the same replacement. Ratings of build 39: correctness 6 and 6, smoothness design 6 and 5, polish 7 and 7.

### Fixed

- **On a curve the dot's prediction could run backward, and the map could swing toward it.** Build 39 rounded the path ahead and put the dot on its nearest point each frame. The rounded path's second point can lie behind the car, so the prediction walked back before going forward; and the nearest point can be behind the dot or across a roundabout. The dot is now moved by distance along the road (`MeasuredPath`): it eases toward where the car should be, slows when a fix lands behind it, and never reverses. The path starts two points behind the car so the corner it is in is rounded exactly as the drawn line is. The map's bearing is the road's own direction from just behind the dot to a little ahead.
- **Off the route with the phone's screen never opened, nothing rerouted.** Only the phone's screen asked for a new route. The car now does when the phone's screen is not there to.
- **After unplugging and replugging, the car's mute button muted a voice nothing was using.** The first car's voice stayed wired to the trip. Each car hands the trip's callbacks back when it disconnects.
- **The wrong arrow after a day or night switch while heading up.**
- A fix already on its way at disconnect could restart the car's map; a cancelled limit lookup could free the slot of the one that replaced it; a parked car with no speed in its fixes could read a few mph; the whole-route move and the glide could both drive the camera for half a second.

### Changed

- **The map turns at most 60 degrees a second** on the car, so a roundabout is one even sweep. A real one at 20 mph turns at about 32.
- **Long road names on the car's turn card are shortened** the way signs are ("Florida's Tpke S"), so the card stays one line and covers less of the map. The arrival card below it is drawn by CarPlay at a size apps cannot change.
- Coming back from the whole-route view the zoom settles in half a second, not several.


## [1.0.0] build 39 - 2026-11-15

Build 38 was run on Apple's CarPlay Simulator from the iPhone Duo: the limit sign and the speed show together, the route is cut at the dot, the picture changed on 225 of 239 recorded frames (longest hold a sixth of a second), and the load was 15% of a core. It was then reviewed by two other models (GPT 6.1 and Claude Opus 5.5) working from the code alone. Both rated it 5 of 10 for correctness, 7 for the smoothness design and 7 for polish. What follows is what at least two of the three agreed on.

### Fixed

- **Disconnecting the car left its map and controller alive.** The location stream never ended and held the controller; the glide's display link held the map. After a disconnect the leftover controller restarted the glide on the next fix, on a map no longer on any screen, and every reconnect added another. The stream can now be stopped (`LocationManager.stop`), and the car's controller and map are torn down on disconnect.
- **The dot and camera were timed by the phone's screen, not the car's.** The glide used a plain display link, which follows the phone's display: a different clock from the one drawing the car's map, and one that may stop with the phone locked. It now runs on the screen the map is on. Not yet tested with the phone locked.
- **In the whole-route view the dot, the line and the speed froze,** and coming back from it the camera jumped. They keep following the car now; only the camera holds still, and it eases back from where it is.
- **Adding a stop and ending the trip before the directions came back could start the trip again.** The answer is applied only to the trip it was asked for.
- **Stopped at a light, GPS wander read as a few mph.** A real zero stays zero.
- **The dot could vanish after a day or night switch while stopped.**
- A limit could be written back after the trip had cleared it; the route's remaining points were copied on every fix to take 64 of them.

### Changed

- **The dot is held on the road through a bend.** It eased toward its predicted place in a straight line, a few metres behind, which cut across the inside of a corner or a roundabout. On the car's map it is put back on the path after each step, and the path it follows is rounded the way the drawn line is, so the two keep one shape.
- The car's zoom changes with speed over 2.5 seconds, not 0.4, and only when it would change by a tenth.

### Not done from the review

- A cap on how fast the map turns, and a gentler correction when a new fix lands behind the prediction. Both are tuning that needs a route with a roundabout to judge.
- Whether a half-size logo meets Mapbox's attribution terms was raised and is not confirmed.


## [1.0.0] build 38 - 2026-11-15

Build 37 was run on Apple's CarPlay Simulator from the iPhone Duo with Kova closed on the phone. The speed limit still did not show, and the cause turned out to be older than the fix in 37.

### Fixed

- **The car's map showed the limit or the speed, never both.** The sign's view kept the size of whatever it showed first: the limit alone in builds 32 to 34 (so the speed never appeared), the speed alone in 35 to 37 (so the sign never did). It now resizes with its content. The lookup itself was checked directly and answers in under half a second (25 mph in Mascotte, 50 on the way out).
- **A tail of blue route behind the car.** The car's route was a plain line redrawn every three seconds from the nearest point of the route. It is now the phone's live line, cut at wherever the dot is drawn, every frame.
- **The dot stepped once a second and cut corners.** The car's map had Mapbox's stock dot and one camera ease per fix. It now uses the phone's dot and its frame-by-frame glide: the dot runs along the road between fixes and the map turns through a bend or a roundabout with it.

### Changed

- **The speed limit is drawn as Apple's car map draws it:** a small white road sign on its own, "SPEED LIMIT" over the number, no box. The car's speed sits under it as small text, red when over.
- **Mapbox's logo and info button on the car's map are about half the size,** tucked into the bottom corners.


## [1.0.0] build 37 - 2026-11-15

Build 36 was installed through TestFlight from the Mac and run on Apple's CarPlay Simulator: the new compact speed pill shows the car's speed.

### Fixed

- **No speed limit on the car's map when Kova was opened from the car.** The limit was read from the phone's screen, which only looks limits up while it is on show. With the phone in a pocket and the trip started from the car, the car's map had the speed and no limit. The car now looks the limit up itself, on every fix, from the same service.


## [1.0.0] build 36 - 2026-11-15

Build 35 was installed on the iPhone Duo through TestFlight from the Mac (Device Hub mirrors the phone and passes clicks) and run on Apple's CarPlay Simulator. Seen working: Add Stop from the car (categories, places with distances, the trip rerouted through the stop), green ground on the car's map, the car's speed, and 15% of a core on a car trip.

### Changed

- **The speed limit on the car's map, redrawn after Apple's and Google's.** Both were looked at on the same car screen on the same road. Google: one dark pill, a small white sign with only the number, then the speed over "mph", red when over. Apple: a small white sign alone. Ours was the phone's full-size road sign beside a separate black box. It is now one compact dark pill with a small sign in it and the speed beside it, and the small sign alone when the speed is not known.


## [1.0.0] build 35 - 2026-11-15

Build 34 was run on Apple's CarPlay Simulator from the iPhone Duo and made public (Kova Beta): the phone's map reopens where the phone is after a car trip, and the speed limit sign is whole. The car's speed still did not show.

### Added

- **Add Stop from the car.** Apple's car map has it; ours only had it on the phone, which shows no controls during a car trip. Tapping the car's map during a trip shows Add Stop beside End: the kind of place, then the places on the road ahead with how far ahead and how far off route each is. The stop joins the shared trip. The phone's screen reroutes when it is running; with the phone locked, the car does it.
- **Green ground on the car's map,** as on the phone and on Apple's car map.
- **The car's map looks closer in town and further at speed,** as Apple's and Google's do: 550 m of road ahead below 30 mph, widening to 1,100 m at 60. Closer in, Mapbox draws the buildings, which the car's map did not show at all.

### Fixed

- **The car's speed never showed.** The car's map is refreshed on compass changes as well as on fixes, several times per fix; each refresh was taken for a fix, found no distance or time since the "last" one, and cleared the speed. Only a new fix sets it now.


## [1.0.0] build 34 - 2026-11-15

Build 33 was run on Apple's CarPlay Simulator from the iPhone Duo: the speed limit sign on the car's map is whole again, and the load on a car trip was 15% of a core. Two things were still wrong.

### Fixed

- **The phone's map reopened over lower Manhattan after a car trip, a third time.** Build 33 moved the camera once the new map had loaded, which did not take. A new map now starts on the phone's position (`initialViewport`) and only falls back to the fixed spot when the position is not known. Seen working on the simulator: a trip ended and the map opened on the simulator's own location.
- **Your speed still did not show on the car's map.** The simulated drive reports a speed of zero, not a missing one; the speed is now worked out from the fixes in that case too. Not yet seen working.


## [1.0.0] build 33 - 2026-11-15

Build 32 was run on Apple's CarPlay Simulator from the iPhone Duo. Three things were wrong.

### Fixed

- **The speed limit sign on the car's map was cut off** ("SPEE D..." over three dots). Build 32 shrank it by giving it a small frame, and the sign laid its text out inside that. It is sized at its own size first, then shrunk.
- **Your speed did not show on the car's map.** The fixes carried no speed; it is now worked out from the distance between fixes when a fix has none.
- **The phone's map still reopened over lower Manhattan after a car trip.** Build 32's fix set a camera position that the trip-end code then replaced with one that names no place. The map itself now opens on the phone's position whenever it is given no place to open on.


## [1.0.0] build 32 - 2026-11-15

Build 31 was run on Apple's CarPlay Simulator from the iPhone Duo: the speed limit sign and the End button both work, the load on a car trip was 16 to 17% of a core, and build 31 was added to the public Kova Beta group.

### Fixed

- **After a car trip the phone's map came back looking at lower Manhattan.** The phone's map is rebuilt when the car hands it back, and a new map opens on its built-in starting point. It now opens where the phone is.

### Added

- **Your speed beside the limit on the car's map,** red when over, as Google's car map shows it. The sign is smaller than in build 31, where it covered more road than it should.
- **A speaker button on the car's map** that mutes the voice for the trip, as Apple's car map has. The phone's voice follows it.


## [1.0.0] build 31 - 2026-11-15

Build 30 was run on Apple's CarPlay Simulator from the iPhone Duo, in the car's night mode, over the Mascotte to Orlando airport drive.

### Measured on build 30

- **Kova's load during a car trip is 15 to 20% of a core, down from 50 to 70% on build 28**, with Kova open on the phone. The phone showed the turn list and no map; the car showed the map.
- Seen working on the car screen: the trip preview coming up on its own from Recents, with arrival time, duration and distance and the route beside the card; one map button while driving; symbols in the top bar; the car's position clear of the cards; the map going dark with the car's Night Mode.
- After the app was updated with the car connected, Kova's icon on the car screen stayed dimmed and would not open until the car session was reconnected. Not caused by Kova as far as could be told; noted in case it recurs.

### Added

- **End, on the car screen.** A trip started from the car could only be ended from the phone. Tapping the car's map during a trip now shows an End button in the bar, which hides again on its own.
- **The speed limit on the car's map.** Google's car map shows the posted limit; ours showed it only on the phone, which now shows no map during a car trip. The same sign is drawn top right of the car's map while driving (`CarScreen.speedLimit`), when the phone has a limit for the road and the speed limit setting is on.


## [1.0.0] build 30 - 2026-11-15

### Changed

- **With a car connected, the phone shows the turns, not a second map.** This is what Apple Maps does: a trip was started in Apple Maps on Apple's CarPlay Simulator and Maps opened on the phone, which showed a black screen with the list of turns and a red End Route button while the car drew the map. Kova drew a full map on both, which is what took 50 to 70% of a core against 17% for the car's map alone. During a drive with a car screen connected the phone now shows the remaining turns, the arrival time and End Route on black (`CarTripPhoneView`), and its map is taken off the screen so nothing is drawn for it. It comes back when the trip ends or the car disconnects.
- **Fewer buttons on the car screen.** On a trip there is one map button (whole route and back) where there were three; the zoom pair is gone while driving. When browsing, the top bar's Favorites, Recents and Search are symbols, not words that ran the width of the screen.
- `WaypointDebugCarConnected` pretends a car screen is connected, so the phone's side of a car trip can be checked on a simulator.

## [1.0.0] build 29 - 2026-11-15

Kova was run for the first time on a real CarPlay session without a car: Apple's CarPlay Simulator (Xcode's Device Hub, Device > CarPlay Simulator) with the iPhone Duo on a USB cable, a simulated 43 mile drive from Mascotte to Orlando airport fed in with `devicectl device simulate location route`, and the phone's CPU read with Instruments. Everything below was seen there.

### Fixed

- **The car screen going slow, then freezing.** Measured on build 28: 17% of a core with only the car map drawing, 50 to 70% once the phone's map was on screen too, and four fifths of the main thread's time inside Mapbox's `MTKView draw`. Mapbox draws on the main thread, and with a car connected there are two maps, the phone's at 60 a second and the car's at the display's rate. As the map gets busier that reaches a whole core, the main thread has no time left, and iOS kills the app (the `0x8BADF00D` reports, whose stacks from the phone all show the main thread mid-redraw). Both maps now draw at 30 a second while a car is connected, 20 if the phone is hot (`MapboxFrameRate`, `CarScreen`). The saving is to be measured on this build; it is not yet proven to end the freeze.
- **Choosing a place from Recents or Favorites in the car did nothing.** The row stayed highlighted and the list stayed up. The trip preview and its Go button were drawn on the map underneath, where only Back found them. The list now comes off first.
- **The trip preview card was a name over an empty box.** It now carries the time and distance.
- **The route in the preview ran under the card and off the screen.** It is framed in the space beside the card.
- **A night map on a car set to day.** The car's map followed the phone's Dark Mode. It now follows what the car asks for (`CPTemplateApplicationScene.contentStyle`).
- **The car's position ran under the arrival card.** While driving, the car sits in the middle of what the guidance cards leave free.

### Notes

- The phone's own crash files can be pulled once it is paired (`devicectl device info files --domain-type systemCrashLogs`); copies and reader scripts are kept in `~/.kova-import`. Debug symbols for each upload are kept in `~/.kova-import/dsyms` from this build on.


## [1.0.0] build 28 - 2026-11-15

### Changed

- **A place opened from Add Stop gets the real place card.** Build 27 opened a small page of its own. It is now the same card a place has everywhere else in the app (photo header, All Photos, hours, ratings, Look Around, Save, Share), shown inside the Add Stop sheet, with **Add Stop** where Directions would be, since Directions would throw the running trip away (`PlaceDetailContent.stopAction`). The card is handed the record the list already holds (`knownPlace`, `PlaceDetailViewModel.adopt`) rather than looking the place up again: that lookup is a paid request, and by name alone "bp" missed and fell back to a card with no photos.

## [1.0.0] build 27 - 2026-11-15

### Added

- **Add Stop shows each place's photo and opens it.** Every result had the same red pin, so one bp could not be told from the next. A result now shows the place's own photo where Google has one (a bp shows its canopy and sign) and the category's symbol where it does not. Tapping the row opens the place inside the same sheet: up to three photos, how far ahead and off route it is, rating and review count, Open or Closed, today's hours, the address, and an Add Stop button. The Add button on the row still adds it in one tap. Photos are billed once each and then kept on disk.

## [1.0.0] build 26 - 2026-11-15

### Changed

- **Add Stop on a drive finds what is actually on the way.** It searched one point a third of the way along the rest of the route, so a 40 mile trip offered eight places around a single exit and nothing near the car, with no word on how far any of them was. The road ahead is now searched at up to three points (3 km, 14 km and 35 km on), every result is measured against the route, anything more than 2.5 km off it is dropped, and the list runs nearest first with a line such as "2.4 mi ahead · 0.3 mi off route", the rating and Open or Closed (`AlongRoute`, `SearchAlongRouteViewModel`). Only the nearest point is a paid Google search, as before; the further ones use Apple's free search.
- **Add Stop opens on a grid of eight kinds of place** (Gas, Food, Coffee, Groceries, Rest Stops, EV Charging, Parking, Hotels) rather than five chips over an empty screen. Google's opens the same way.
- **Add Stop while planning lists Home, Work, favourites and recent searches** before anything is typed. It opened on a blank list.

### Notes

- Google Maps was driven for real on the Android emulator (version 11.129, from 2024, the one the emulator ships with) from Mascotte. Its web map has no 3D or driving view. The current iPhone version could not be run here.

## [1.0.0] build 25 - 2026-11-15

### Changed

- **3D trees where Apple has them, and as close as Apple brings them in.** Apple Maps was looked at in 3D on 2026-11-15 in nine places. It stands trees in Central Park and in Miami's Bayfront and Lummus parks (round trees, conifers and palms), and none in downtown Orlando, Tampa, Clermont, Mascotte or on Manhattan's streets. They are absent at zoom 17.5, a few show at 18 and all by 19.5. Google's map draws none, Bayfront Park included. So Miami and Miami Beach join New York City as tree cities, and trees now come in at about zoom 17 (camera within 500 m) rather than zoom 15 (2,400 m). Everywhere else stays green ground.
- `WaypointDebugCamera` takes an optional fourth value, the pitch, so a tilted map can be checked from a launch.

## [1.0.0] build 24 - 2026-11-14

### Added

- **Green ground where the trees are.** Apple's Mac app, Apple's web map and Google Maps were put beside ours over Mascotte, Florida. Neither draws a tree there: Apple not flat, not in 3D and not in its Driving map; Google nowhere. What Apple draws is a soft green shape over every wood and leafy yard, and our ground between the roads was blank. The tiles the 3D trees were planted from already hold where tree cover is, so each tile's cover is smoothed (lone 8 m specks dropped, edges rounded) into one 512 px picture and laid flat under the roads, nine tiles around the map's centre or the car, from zoom 12.5 (`GreenCoverService`, `MapboxGreenLayers`). All of Florida and the loaded part of New York have it.

### Changed

- **3D trees only in a detailed city, tilted and close.** Following Apple: its 3D trees exist only in its detailed cities, on a tilted map seen up close. Ours now stand only inside New York City's box and only when the map is tilted 20° or more (or on a drive there). Florida gets the green ground and no 3D trees, which also takes thousands of 3D blocks off every Florida drive.

## [1.0.0] build 23 - 2026-11-14

### Added

- **Crash reports say where.** The Profile sheet's reports from the drive on build 21 read `0x8BADF00D`: the system killed the app because its main thread had stopped answering, at 4:39 and 5:03 pm, and the same kill is there for builds 10, 16 and 17. But a report kept one line and no call stack, so none says what the thread was stuck in. Each new report now keeps every thread's stack as MetricKit gives it, the summary is shown in full, and Share Reports sends the file.

- **The car screen, on the phone.** A debug build launched with `WaypointDebugCarScreen` shows the car's own map at a car screen's size (800 × 480) over the phone's, driven by the same trip; `WaypointDebugCarScreenDark` gives the night map and `WaypointDebugCarScreenLongRoute` redraws a 12,000 point line on every fix. This Mac has no CarPlay window, and car changes had been shipped unseen.
- **"Trees and Wider Roads in the Car (Testing)" in Settings**, off by default. The car screen draws our planted trees (a quarter of the phone's) and widened roads only with it on, so they can be tried in a real car before any tester gets them.

### Changed

- **The car is told less, less often.** On every GPS fix the car screen was sent the whole route line and two sets of estimates. The line now goes every 3 seconds, and estimates only when a number shown on screen changes. Not a proven fix for the freeze: a simulated 40 mile trip with the car's map on the phone ran with the main thread idle, so the hang has not been reproduced.

### Notes

- Build 22's entry blames the planted trees and widened roads for the freeze and says the night roads were pale outlines. Neither held up on the preview: at the car's driving zoom the trees and widened roads are barely drawn and add no measurable load (the whole car map adds about 60 MB and a few percent of CPU on the simulator), and the "outlines" in the photo were Standard's own thin streets. Redrawing the long route every fix did not show as load either. The cause of the freeze is still unknown.

## [1.0.0] build 22 - 2026-11-14

### Fixed

- **The car screen was slow, then froze.** First run in a real car (a Nissan, on a trip through Mascotte): the map lagged and after a while stopped. Build 20 had put our planted trees and widened roads on the car screen without a car to try them in, on top of a second full 3D map beside the phone's. Both are off the car screen again. No crash log was available (the phone was not reachable from the Mac), so this removes the likely cause; it is not a proven one. They return only after a run on a car screen.
- **Roads on the night car map were pale outlines.** The widened roads were drawn in the colour the phone's night roads come out as, but the car map dims its roads, so ours showed as a light rim around a dark road. Gone with the widened roads.
- **The route line on the night car map was navy on a dark map.** Standard's night light shaded it; it is now drawn in its own blue under any light.

## [1.0.0] build 21 - 2026-11-14

### Changed

- **The trip list is Apple's four big rows.** Pulled up, the trip bar showed eight small rows; it now shows Add Stop, Share ETA, Report an Incident and Voice Controls at Apple's size, over a bigger End Route. Nothing was lost: Add Stop opens the stops along the route with a search button for anywhere else, a speed trap is one of the incidents, the step list is a tap on the turn banner, and Voice Controls opens Sound Off, Alerts Only and Sound On. The turn banner and the side buttons step aside while the list is up, and on a closed iPhone Duo the status bar turns to its short horizontal pill so the card's distance isn't underneath it.
- **Overhead for the turn, as Apple drives.** Drivers who have timed Apple Maps put its switch from 3D to a flat overhead map about 0.3 miles before a turn on local roads, pulled back far enough to show the turn, with 3D returning after it; we flattened only in the last 230 m and never pulled back. In town the map now starts to flatten 480 m out, is flat by 336 m, and is framed so the junction is on screen, closing in as the car does. At motorway speed it stays in 3D until 230 m, where a slip road reads better tilted.

- **Fewer paid requests, same screens.** An audit of every billed call found the place card paying Google twice: the details call was already in the top price tier (its dining and payment fields put it there), and reviews were a second call at that tier on nearly every open. Reviews now ride along in the first call. Two views asking for the same place, nearby search or photo at the same moment share one request (`InFlight`); the gallery and the menu detector used to download the same photos side by side. Photos are asked for in three widths (400, 800, 1600) where views used nine, each of which was billed and cached separately. And a speed-limit lookup that comes back empty (a rural road) waits a kilometre before asking Mapbox again, where it used to ask on every GPS fix.
- **Tree tiles read from files first.** The app asks `tiles.kovamaps.com` (Cloudflare R2) for a tile and falls back to the database for any it doesn't find, so the tiles can move out of the database without a new build.

## [1.0.0] build 20 - 2026-11-14

### Added

- **Single trees, where they really stand and as tall as they are.** The tree cover from build 19 is 10 m data: it shows woods, but misses the one oak in a front yard and gives every tree a made-up height. Meta and the World Resources Institute publish a canopy height map of the world at about 1 m, in which every crown is a small hill; `supabase/imports/tree_peaks.py` finds the top of each hill and keeps it as one tree, dropping any on a road, in a building's footprint or on water. Each map tile now carries its trees as a 512 × 512 bitmap (4 m cells) and their heights on a 64 × 64 grid, in two new columns of `tree_cover_tiles`. The app draws each tree at its spot and height (a 4 m palm is small, a 25 m oak is big) and falls back to the old cover where a tile has no single trees yet. In woods, where every tree could never be drawn, six are kept per 34 m square. Build 19 keeps working: it reads only the old column.
- **Trees and wider roads on the car screen.** The CarPlay map plants its own trees around the car (two thirds as many as the phone, since both maps are on at once) and shows them from zoom 14.2, because the car's driving view looks further ahead and sits just under zoom 15. On a drive its streets and main roads are widened as on the phone, by half as much again. Not yet seen on a car screen: this Mac has no Simulator app to open one.

## [1.0.0] build 19 - 2026-11-14

### Added

- **Trees across all of Florida.** Mapbox stands a 3D tree up only where OpenStreetMap has a single mapped tree, which in Florida is almost nowhere, so woods, hammocks and leafy subdivisions drew as flat fields. The European Space Agency's WorldCover map (10 m, read from satellite images) marks every patch of tree cover; the whole state is now in our database as one small bitmap per map tile (`tree_cover_tiles`, about 48,000 tiles), with every road, railway, building, lake, pond and river cut out, so a tree never stands in a street, through a roof or in the water. The app plants the trees itself around the middle of the map, or around the car on a drive: one in about every third covered cell, nudged off the grid, in three greens and several sizes, always the same trees for the same ground. Up to 4,500 at once (fewer on a 4 GB phone), from zoom 15 in; not on the Transit map, satellite or indoor plans. Tower can switch them off with `features.map_trees`. Import script: `supabase/imports/tree_cover.py`.
- **The road you are on, in a pill under the car** during a drive, as Apple's and Google's driving maps have it. Asked of Apple's geocoder at most every 4 seconds and 70 m, and right after each turn.
- **Street names at the next turns.** The street you are about to join is called out in a white bubble beside its junction, for the next two turns, the way Google's driving map does it.

### Changed

- **Wider roads on a drive.** Mapbox Standard's street widths can't be configured, so during a drive streets and main roads are drawn again underneath Standard's own, wider and in the colour Standard's roads come out as under each light (measured for day, dawn, dusk and night). Motorways and trunk roads are left as they were.
- Credits list ESA WorldCover and Overture Maps.

### Removed

- The unused `map_detail_tiles` table from the build 18 experiment (extra house outlines, which turned out to duplicate Mapbox's).

### Not done

- Trees outside Florida and New York. The import works for any box. New York State and its neighbours' border counties were loaded after this build was uploaded (116,158 tiles); the build reads them from the database, so they show without a new build.
- Tree cover comes at 10 m, so a single yard tree between two houses is often missed, and a tree's height is not known (sizes are varied, not measured).
- Seen on the iPhone Duo simulator only, not on a phone or a car screen.

## [1.0.0] build 18 - 2026-11-14

### Fixed

- **Car screen showed metres** ("12,083 m", "45,575 meter"). CarPlay prints whatever unit it is handed; distances now go over in miles and feet, or kilometres and metres, by the person's setting.
- **Red turn card on the car screen.** CarPlay painted it in the app's accent colour. It is now Apple's dark card, with a bold white arrow and the road's name alone ("CR-474") instead of a sentence with the following turn tacked on.
- **No buttons on the car screen during a drive.** They faded out with the bar. They now stay: whole route / back to the car, zoom in, zoom out. The Favorites, Recents and Search buttons step aside while a trip is running.
- **Report an Incident covered half the screen on iPhone Duo.** The system dialog became a tall popover over the speed limit sign, the trip bar and the turn banner. It is now one small card of five tiles. The Accident tile's icon, which was blank, is drawn again.

### Changed

- **The car screen draws the same map as the phone**: Mapbox Standard with 3D buildings, trees, parks and water, day and night, in place of the older navigation style that drew roads on a bare field. The car sits in the lower half of the screen with more road ahead, the view is wider, and the puck is an arrow that points the way the car is going.
- The app asks our database for speed limits anywhere in the United States (lower 48, Alaska, Hawaii, Puerto Rico), not only inside Florida and New York State. Builds up to 17 keep asking only in those two states.

### Added

- **Traffic lights and stop signs along the route**, from OpenStreetMap, as small markers at their junctions: the twelve nearest within a mile of the car. Kept on the phone for a month; when OpenStreetMap's servers are full the map simply shows none and asks again a minute and a half later.
- **Main-road speed limits for the whole country.** The federal highway inventory (FHWA HPMS) for all 50 states, DC and Puerto Rico is in the database (946,778 road lines), with the short pieces of each road joined into longer lines. These are marked as not authoritative, so a state's or city's own record wins wherever we hold one (Florida, New York). The import script is `supabase/imports/hpms_speed_limits.py`.

### Not done

- **Opening on the car screen by itself when a trip is started on the phone.** CarPlay gives an app no way to bring itself to the front of the car's screen; the driver has to tap Kova Maps there once, after which it picks the trip up.
- The car screen changes are covered by unit tests but have not been seen on a car screen: the simulator here has no CarPlay display.

## [1.0.0] build 17 - 2026-11-13

### Fixed

- **Crash when a trip starts with the phone in CarPlay, for real this time** (builds 7 to 16). The crash log from the phone shows what build 15 only guessed at: CarPlay reports back whether each change to the car screen worked (push, pop, present, dismiss), and when the app passes no listener and the change fails, CarPlay raises the failure as an exception and the app is closed. Starting a trip popped the car screen back to the map with no listener; with nothing to pop, that failed every time. Every such call now listens for its result and logs a failure, and the pop is skipped when there is nothing to pop. The maneuver registration added in build 15 stays; it is required, it just wasn't this crash.
- **Turn banner shrinking to half width on iPhone Duo.** The banner measures its way around the status pill, and a measurement that finished just after the measuring was switched off put its padding back for good. A cancelled measurement now does nothing, and the padding only applies while measuring is on.
- **Route line trailing behind the dot.** The line was cut in two at the last GPS fix, once a second, while the dot glides ahead between fixes, so at speed a stub of bright line stuck out behind the dot and snapped forward each second. A drive's line is now one line trimmed exactly at the dot on every frame (`MapboxLiveRouteLine`), with traffic colours painted along it.
- **Map turning in jerks on bends.** The map's heading followed the short straight piece of route under the car, which jumps at every joint. It now aims at a point a little way up the road (8 to 25 m, by speed), so a bend is one steady sweep that starts just before it.

### Added

- New York State DOT's posted speed limits for the state highway system (63,036 stretches), asked for anywhere in New York State. New York City keeps using the city's own list first.

### Changed

- The car screen answers to a new Tower switch, `features.carplay_b17`. Builds 7 to 14 read `carplay` and builds 15 and 16 read `carplay_safe`; both can be switched off without touching this build.

### Not fixed

- **Freeze after closing a place card** (reported on build 16). The phone's record shows the main thread busy laying out the screen when the app was force-quit, which fits a layout loop, but it names no code of ours and the freeze did not reproduce on the simulator across three ways of closing a card. Still open.

## [1.0.0] build 16 - 2026-11-13

### Changed

- The trip bar at the bottom of a drive is styled like Apple Maps: a taller glass bar with rounder corners, bigger numbers and labels in three equal columns, and the arrival time shown without AM/PM.
- The turn banner at the top uses the same lighter glass as the trip bar.
- Includes the CarPlay fix from build 15.

## [1.0.0] build 15 - 2026-11-12

### Fixed

- **Crash when starting a drive with the phone in CarPlay** (builds 7 to 14). Since iOS 17.4 every turn put on the car's guidance card must first be registered with the navigation session (`addManeuvers`); the app set the card without registering it, which CarPlay rejects. Every step's card is now built and registered when the trip starts. The card also always has text: MapKit's first step has an empty instruction, and CarPlay requires at least one line, so a blank step reads "Continue". The cause comes from Apple's documented rule, not a crash log; no log was reachable.
- Opened straight from the car, the app hadn't read Tower's switches yet, so the CarPlay switch always read "on". It is read before the car screen decides, and checked again whenever a trip starts.

### Changed

- The car screen now answers to Tower's `features.carplay_safe` switch instead of `features.carplay`. Builds 7 to 14 still read `carplay`, so Tower can keep them off the car while builds 15 and later stay on.

## [1.0.0] build 14 - 2026-11-12

### Added (Florida)

- Floor plans inside eight more Florida airports: Fort Lauderdale, Jacksonville, Palm Beach, Fort Myers (RSW), Sarasota and St. Pete-Clearwater with gates, shops and rooms; Orlando Sanford and Daytona Beach with gates and terminal outlines. They come from OpenStreetMap and ship inside the app, so they work with no signal. Until now an airport only ever drew Mapbox's plan, and these airports have none, so they showed an empty directory.
- Street speed limits for five more counties, from each county's own road records: Palm Beach (62,923 streets), Lee (Fort Myers, Cape Coral; 80,248), Manatee (Bradenton; 39,670), Marion (Ocala; 47,535) and Lake (35,572). With these the database holds 531,576 Florida roads.
- Street speed limits for Osceola County (Kissimmee, St. Cloud, Celebration, Poinciana): 22,892 streets from the county's own road records, in our database. Jacksonville is not loaded: both layers found show 25 mph on nearly every street, which reads as a default, not posted limits.

### Changed

- Stores in a mall's directory show their floor wherever it can be worked out, and nothing where it can't. "Floor not mapped" is gone. Floors read "Level 1", "Level 2" as Apple Maps and the malls' own signs word them, with Level 1 the ground floor; a venue mapped from floor 0 is shifted up by one to match. A store's floor now comes from, in order: the same store mapped with a floor in OpenStreetMap, the floor its own address states ("Level 2", "3rd Floor", "Upper Level"), the mapped room it stands in, a mapped neighbour within a shopfront's width, and the mall's main floor. Before, a mall had none of this because only airports and stations read the mapped data.
- Floor data for stores ships inside the app for Dolphin Mall, Dadeland Mall, Brickell City Centre, International Plaza, Altamonte Mall and Aventura Mall, alongside the New York malls already bundled. Other malls use the address and whatever OpenStreetMap has when its servers answer.

### Fixed

- A store mapped on several floors with commas ("0,1,2", as Saks at Brickell City Centre is) lost all of them and showed no floor. It now reads as three floors.
- A place card's X could light up and leave the card open, most often after using Directions. The suspected cause is the same touch also landing on a pin or store name under the X and opening that place in the same instant; a map tap within 0.4 seconds of a card closing is now ignored. Not reproduced before the change, so this is a guard, not a confirmed fix.

### Changed

- The map now sizes itself to the phone. A 4 GB iPhone (11, 12, 13, SE) keeps half as many map tiles in memory as an 8 or 12 GB one and leaves out window textures and landmark icons; buildings, trees and landmarks stay. When iOS warns that memory is short the map hands back what it can at once instead of waiting to be closed.
- Map tiles saved on the phone take up to 500 MB where there is room, 250 MB under 20 GB free and 100 MB under 5 GB free, so the map never crowds a nearly full phone. The privacy manifest declares the free-space check.

## [1.0.0] build 13 - 2026-11-12

### Changed

- Store and restaurant names on the street are kept on the phone for 14 days, and transit stops and lines for 7. A place already looked at draws at once, costs no lookup, and still shows with no signal.
- On the Transit map, a mall's or park's store names step aside for stops and lines, as street stores already did. They come back in Explore.

## [1.0.0] build 12 - 2026-11-12

### Added

- The launch check-in to Kova Tower now says what kind of build this is (`channel`: `beta` from TestFlight, `production` from the App Store, `dev` from Xcode or a simulator, `test` from test runs) and which Tower controls it honours (`config_keys`: the five global keys and all ten feature switches). Tower counts only beta and production installs and can show which builds a switch reaches. Nothing changes on screen.

## [1.0.0] build 11 - 2026-11-12

### Fixed

- On a real closed iPhone Duo the turn banner in builds 9 and 10 was squeezed to a narrow stub in the top-left corner, wrapping "0.2 mi" over two lines, and everything sat a few points too far left. A real Duo reserves far more of the right edge for the status rail than the simulator does, and the trip screen was laid out against that reserve. It is now placed by the window's own width with fixed margins: the banner starts 10pt from the top and left and stops 90pt short of the right edge, beside the rail, as Apple's does.

## [1.0.0] build 10 - 2026-11-12

### Changed

- The three trip buttons on the closed iPhone Duo are centred on the status rail's clock and signal ring and are Apple's size (60pt), so the rail and the buttons read as one column. In build 9 they were smaller and sat a few points to the right of it.

## [1.0.0] build 9 - 2026-11-12

### Changed

- **Driving on the closed iPhone Duo is laid out like Apple Maps.** The clock and signal stay in their rail down the right edge, the turn banner fills the width beside it, and the trip buttons stand in the rail's column under the clock. The trip card runs the full width underneath.
- The trip buttons are three separate round buttons, in Apple's order: whole route, sound, report an incident. Search Along Route moved into the pulled-up trip card, under Add Stop.
- **The driving map goes flat for the turn.** It stays tilted in 3D on the open road, drops to an overhead 2D view over the last 230 m before a turn (fully flat by 70 m), and tilts back once the turn is made.

### Fixed

- The turn banner on the closed Duo flipped between a narrow and a full-width card every second, running under the clock. It was measuring its way around the status pill once a second and a reading sometimes came back empty. The banner no longer depends on that measurement, and the other screens that use it now need three readings in a row before moving back.

## [1.0.0] build 8 - 2026-11-11

### Added

- **Places named on the map, everywhere.** At a mall, a theme park, a walking district or an airport without a floor plan, the venue's shops, restaurants, rides and shows are drawn on the map with their names and icons, not only listed under Browse: at Universal CityWalk that is Voodoo Doughnut, NBC Sports Grill, The Cowfish, Bigfire, Antojitos and the rest. Rides and shows get their own category, "Rides & Attractions". Tap any of them for its card.
- Outside venues, once the map is close enough to read a block, every shop and restaurant on the street is named the same way (a square at a time, from Apple's place data), in place of the base map's handful of labels.
- 22 more Florida venues (90 in all): the Universal, Disney, SeaWorld, Busch Gardens and LEGOLAND parks, Kennedy Space Center, and walking districts in Orlando, Kissimmee, Tampa, Miami, Sarasota and Daytona Beach.

### Added (data, no app update needed), 2026-11-11

- Speed-limit lookups no longer time out the first time a city square is asked for: the table is now stored in place order. A cold Orlando square had failed once and then taken 3.7 seconds; squares never asked before now answer in about a second.
- 11 more Florida venues in the venue list (68 in all): St. Pete-Clearwater and Daytona Beach airports, the Orange County Convention Center, Kissimmee and Orlando Brightline stations, Universal CityWalk, Lincoln Road, and the Altamonte, Tyrone Square, University Town Center and Miami International malls.

## [1.0.0] build 7 - 2026-11-11

### Added

- **CarPlay.** Apple granted the navigation entitlement, so Kova Maps now appears on the car screen: the map, Favorites, Recents, Search, a one-tap drive Home, trip preview, turn-by-turn with the next turn and time and distance left, and a night map when the car's screen goes dark. The phone and the car share one trip: start it on either and it shows on both, end it on either and both stop, and a reroute redraws in the car. The car map points along the road you are driving. Turns are spoken even when the phone's screen was never opened. Not yet seen in a real car; see the test script in docs/CARPLAY_REQUEST.md.

## [1.0.0] build 6 - 2026-11-11

### Added (Kova Tower)

- The app now honours Tower's five newer switches: `speed_limits` (no sign, nothing fetched), `traffic_coloring` (routes and roads in their plain colours), `transit` (the transit layer hidden and no stop or line requests), `voice_guidance` (nothing spoken; the banner carries on) and `carplay` (the car screen shows "Kova is unavailable in the car right now"). A switch Tower doesn't send counts as on.
- Tower's iOS-only overrides (`platform_overrides.ios`) are read: a feature runs when neither the global switch nor the iOS one says false, the app is in maintenance when either says so, and an iOS announcement that is live replaces the global one. Maintenance pauses the features that talk to our servers but never silences the voice, hides the speed limit or blanks the car screen.

### Fixed (search)

- Keep hotels, malls and cinemas out of the Restaurants chip and Around Me food results: nearby searches now ask Google for each place's primary type and drop places whose main business isn't the category (cuisine subtypes like French or steak house stay). If that would leave nothing, the unfiltered list is shown.

- Category and Around Me searches widen from 5–8 km to 50 km when nothing is found, so rural areas find the nearest town; the empty message now says "within 30 miles".

### Added (Mapbox)

- 32 Florida venues join the venue list: six more airports (Fort Lauderdale, Jacksonville, Palm Beach, Fort Myers, Sanford, Sarasota), the big malls and outlets in Orlando, Kissimmee, Tampa, Miami, Fort Lauderdale, Palm Beach and Jacksonville, and the Brightline, Amtrak and bus stations. Each gets the map opening on arrival and a Browse directory of what's inside. They are rows in the `venues` table, so every installed build picks them up.
- Neighbourhood-street speed limits for Orlando and Orange County, Seminole County, the City of Tampa and Miami-Dade, from each government's own street file: 227,000 roads added to our database beside the state's record, which still wins where both cover a road. The app now asks the database through one function (`speed_limits_in_box`) that returns a whole city square at once. See docs/SPEED_LIMITS.md.
- The Transit map now works in Florida: SunRail, Brightline, Tri-Rail, Miami's Metrorail and Metromover, Tampa's streetcar and Jacksonville's Skyway drawn as lines, with their stations, and bus stops with route numbers at street zoom for 23 agencies statewide (37,341 stops). The data lives in our database (`transit_stops`, `transit_lines`), filled from each agency's public timetable by `Scripts/import_gtfs.py`, so adding a city is an import, not an app update. See docs/TRANSIT.md.

### Added (Florida)

- Speed limits across Florida from the state's own record. Florida DOT's roadway inventory (15,803 stretches of state road in all 67 counties) is now held in our database, and the speed limit sign reads it anywhere in Florida, on a trip or just driving, ahead of OpenStreetMap. County and neighbourhood streets still come from OpenStreetMap where it has them.
- Roadwork and lane closures in Florida, from Florida DOT's live work zone feed.
- Database: new `speed_limit_segments` table and a re-runnable import in `supabase/imports/`.

### Added (Mapbox)

- Profile → Map → Map View: choose 2D or 3D. It is how the map opens and what it goes back to after a trip; 2D is the default. The 2D/3D button and a two-finger drag still change the tilt at any moment.

### Fixed (Mapbox)

- The 2D/3D button now holds while the map is following you. A location update could cut the tilt short and leave the map stuck part-way, with the button reading "2D" over a map that looked flat, or flatten it again a second after the tap.
- A map tilted back down by hand and left a few degrees short of flat now settles fully flat, so the button and the map agree.
- Look Around showed two close buttons, ours half on top of Apple's. Only Apple's is left, and it closes the view.
- Settings and Favorites text said "Waypoint" in two places; they now say Kova Maps.

### Performance (Mapbox)

- Cooler on a drive. Profiling showed the app's own code is a percent or two of the work and the rest is the map drawing frames, so the budget is now set there: following a trip the map runs at 60 Hz rather than 120, a phone that is warming up gets 60 everywhere and a hot one 30 while following, and window textures and landmark icons step aside in Low Power Mode or once the phone is warm. 120 Hz stays for browsing with a finger on a cool phone.
- Stopped mid-trip (a red light, a car park) the map now rests. Each one-second location update used to re-send an unchanged camera for half a second, redrawing the whole 3D scene, and GPS wander of a metre or two kept the dot and map creeping.

- Same motion on 60 Hz and 120 Hz iPhones. The moving dot and camera are now worked out for the moment each frame reaches the screen rather than the moment the code happened to run, which evens out a faint shimmer in the glide (most visible at 60 frames a second on a 120 Hz screen). The map also goes to rest after a quarter second of stillness on either kind of screen; it was counted in frames before, so a 60 Hz phone kept drawing twice as long.

### Fixed (Mapbox)

- A "modifying state during view update" fault logged at launch is gone. The map reported its facing direction from inside the update that turned it; the report now arrives just after.

### Added (developer)

- `-WaypointDebugDeviceSize 402x874` (debug builds only) lays the whole app out in a window the size of an ordinary iPhone, with its status-bar and home-indicator spacing, on the iPhone Duo simulator. Used to check the home and trip screens at iPhone 17 and iPhone 13 mini sizes.

### Changed (Mapbox)

- On a trip the location button always returns to the road running straight up the screen. It used to flip the map to north-up when tapped while already following, which left the route running sideways with no obvious way back. North-up stays available from the compass and Settings.
- Browsing with heading-up on (the location button's second tap) now follows the direction you are travelling once you are moving faster than a walk, instead of the compass, and keeps the dot in the middle on a straight road. The choice is remembered for the next launch; a fresh install still opens north-up, as Apple Maps and Google Maps do.

### Fixed (Mapbox)

- The compass and the buttons beside it no longer go stale on a drive. The screen only learned which way the map was facing when the map came to rest, which never happens while the dot is moving, so the compass could stay up on a north-up map and (on the closed iPhone Duo) push the button column to the middle of the screen until the app was restarted.
- The trip arrow and the browsing cone are drawn straight up the screen whenever the map is heading-up, and keep pointing the true way when it is not. The arrow could also fail to draw at all on some launches; it is now two pre-built layers cross-faded rather than one layer re-aligned at runtime.
- Pulled-up trip card: End Route sits inside the card's glass again instead of hanging past its bottom edge, and the list uses all the room under the turn banner.
- "Search Here" no longer appears just because the app itself moved the map to a place you picked.

### Fixed (Mapbox)

- Closed iPhone Duo, trip card pulled up: the list uses tighter rows so everything down to End Route shows at once, with no scrolling and nothing hanging off the bottom of the screen; the three floating trip buttons and the speed-limit sign step out of the way instead of sliding under the status pill and the card.
- Heading-up arrow is pinned straight up the screen instead of being turned on the map to match the camera, which left it a few degrees crooked on a real drive. Same for the cone in compass mode.
- Closed iPhone Duo with a place card up: the compass sits beside the location button, so the button column no longer jumps to the middle of the map.
- Buttons and the turn banner re-check where the status pill is once a second, so a measurement taken while the pill was away corrects itself instead of sticking until the app is restarted.

## [1.0.0] build 5 - 2026-11-09

### Added (Mapbox)

- Kova Tower can now reach the app: a maintenance screen, a required-update screen, an update notice, an announcement banner, one-time messages, and switches for indoor maps, traffic reports, feedback, road work and sync. Anything unreachable or malformed means the app runs normally. A lock screen needs Tower's answer from the current launch (never a days-old saved copy, so a phone with no signal is not locked out), and nothing from Tower shows over turn-by-turn directions.
- The app sends a random install ID with its version and build once per launch so Tower can count installs per version; declared as Device ID, analytics, in the privacy manifest.
- Profile → About shows the version and the build number, so a tester can say exactly which upload they're on.
- Walking into an airport, station or mall the app maps inside now opens the floor plan by itself, the way Apple Maps does: the map drops to you at a zoom where gates and shops read, once per visit and never against a map you've moved, and the floor button follows the floor your phone reports.
- The unfolded iPhone Duo now gets the floor button and "Browse" at airports; only the folded screen offered them.
- Live road work and closures from state DOT feeds (WZDx, the Work Zone Data Exchange standard): pins while planning or driving a route, a spoken "Road closed ahead" on the run-in, and closures kept out of routes. Feeds live in an `incident_feeds` table (Minnesota, New Jersey, Washington and Arizona to start) so a new state is a row.
- Offline maps: "Download route for offline" in the directions menu saves the map around the route (Standard style, up to 150 km a side) to Mapbox's tile store, and Settings → Offline Maps lists, sizes and deletes what's saved.
- Parking and EV Charging join the home and search categories, and along-route search while driving.
- Speed and red-light camera alerts while driving: a warning bar under the turn banner with the distance and the camera's limit, spoken once on the approach (and again only if you're over the limit inside the zone), camera pins on the map during the drive, a Speed Camera Alerts switch in Settings, and "Report Speed Trap" in the trip menu. Mapped cameras come from OpenStreetMap; reported traps are shared with everyone through the incident layer and expire on their own.
- Every airport Mapbox maps inside now gets a floor picker, a directory and a "Browse" button on its own (the building names carry the airport code), with no hand-kept list: Atlanta, LAX, O'Hare, Dallas, Miami, Tampa, Heathrow and the rest.
- Venues live in a `venues` table in Supabase (bundled list as the fallback): the app refreshes it once per launch, so a new station or mall is a row in the dashboard, not an app update.
- Indoor floor plans are pre-built nightly for every venue in the table by a GitHub Actions job in the `waypoint-site` repo and served from its CDN; the app looks there before the public OpenStreetMap servers, which time out under load.
- `Scripts/imdf_to_indoor.py` converts Apple IMDF indoor archives (what airports, stadiums and malls publish) into the floor-plan format the app renders, so venues with their own plans can be ingested without new models.
- Orlando International Airport (MCO) joins the airports the app maps inside: Mapbox's floor plans for the main terminal, all four airsides and Terminal C, a floor picker, and "Browse MCO" listing the gates, shops and eateries from OpenStreetMap, prefetched into the app so the terminal loads instantly on airport Wi-Fi.
- Delete Account in the Profile sheet removes the account and everything backed up to it (a Postgres function in `supabase/schema.sql` does the server side), and a Legal section links the Privacy Policy and Terms of Use, both of which App Review requires in the app.
- Settings gains the essentials from Apple Maps and Google Maps: Preferred Travel (which mode the directions card opens with), Show Traffic, Show Speed Limit, Keep Map North Up, Keep Screen Awake while navigating, and Clear Recent Searches.
- Driving mode draws live traffic the way Apple Maps does: orange for slow, red for stop-and-go, dark red for jammed, over a dark casing so it reads on any road; free-flowing roads stay the map's colour.
- iPhone Duo: on the closed screen the place card, directions card and search page ask iOS for the ordinary horizontal status bar instead of the vertical rail, so the card's close and favourite buttons sit in the corners and nothing hides behind the clock.
- Search page rebuilt (GPT-6 Astra's design): a "Find your next stop" start with a Recent searches card and Near you photos, a Search results header, helpful empty states, and on iPhone Duo's open display a two-column photo grid in a panel that takes 60% of the screen instead of a 400pt box. On the closed screen the results run to the right edge instead of stopping short at the clock column.
- Directions card redesigned as a route deck: a one-line \"To <place>\" header with one options button (leave time, avoidances, steps, share), a trip row that opens the stops editor, the chosen route as a hero with duration, arrival, distance, fact chips and a full-width Go, and the other routes as a chip row at rest or a full list when pulled up or on iPhone Duo's open display.
- Search page: the best match gets a tinted card with a labelled Go button, and a typed query that has no matches yet says so instead of showing a blank list.
- Six more venues ship with indoor floor plans: Macy's Herald Square, Atlantic Terminal, Jamaica Station, Newport Centre, Roosevelt Field and the Staten Island Mall, with a Browse button like the airports and stations.
- Parked Car: when a drive ends, on the phone or in CarPlay, Waypoint pins where you stopped. It leads the Places row with the distance back to it, opens as a place card with walking directions, and can be forgotten from its long-press menu or Settings. Siri: "Where did I park with Waypoint". Walking and transit trips never set it, and "Remember Where I Park" in Settings turns it off.
- Every distance in the app, including the spoken "In a quarter mile, turn left", now follows the Distances setting; before, place rows, Discover, guides and the navigation bar still used the phone's region.
- Version 1.0.0 (3) for the first TestFlight build.
- Transit directions now present a Kova journey timeline with duration-weighted line colors and roundels, visible walks and scheduled transfer waits, tappable transfer cushions opening Connection Lab, compact selectable alternatives, and a full-width Start journey button. Unknown timing stays explicit; prioritization, tradeoffs, journey details and timing options remain available.
- Settings in the Profile sheet: distances and speeds in miles or kilometres (or automatic from the phone's region), temperature in °F or °C, the map's light preset, default toll and highway avoidance for new routes, and spoken directions on or off. Route cards, the speed-limit sign, turn steps and the weather widget all follow the choice.
- Home and Work: assign either to a saved place from the Profile sheet or the place editor. They lead the Places row on the home sheet, head the CarPlay Favorites list, and a Home button on the CarPlay map starts the drive home in one tap. Siri and Shortcuts gain "Take me home with Waypoint" and "Take me to work with Waypoint", which tell you to set one first instead of opening an idle map.

- Connection Lab: rehearse a 0–15 minute inbound delay across every loaded transit alternative. Each transfer shows scheduled time minus all intermediate walking and the hypothetical delay, exposing fragile connections before departure. Runs locally without extra requests; missing or inconsistent schedule/step data stays unavailable. Explicitly a schedule simulation, not a live prediction or boarding guarantee. Open Transit directions → Connection Lab.

- Transit tradeoffs: prioritize Fastest, Less walking, or Fewer transfers among existing alternatives. Each transit card shows transfers, estimated total walking (including the final walk when complete step data is available), and extra scheduled minutes versus the fastest option. Missing walking durations say unavailable rather than implying no walk.

- Send Feedback in the Profile sheet: report a bug, an idea, wrong map or transit data, or anything else, with an optional reply email when signed out, an optional screenshot, and diagnostics (app/iOS version, device model, renderer, map mode; approximate location only if opted in). Reports go to a write-only Supabase `feedback` table and private `feedback-screenshots` bucket, are queued on disk and retried on launch or reconnect when sending fails, and are limited to one every 30 seconds. Shaking the phone opens the form with a screenshot of the current screen.

- Tapping the turn banner while driving unrolls it into every turn left on the trip, scrollable, with the distance for each; tap again to fold it away. The road camera keeps its framing while the list is open.
- A pan mid-trip is a glance: ten seconds after the last touch the map goes back to the car in whichever of heading-up and north-up was in use. The route overview stays until you recentre.

### Changed (Mapbox)

- Explore and Driving draw building facades (windows and doors) and landmark icons wherever Mapbox has them.
- The driving map keeps its buildings, trees and landmarks in 3D and a thinned set of place labels, with night roads a step brighter. With all of that switched off, anywhere without a dense downtown (Orlando's suburbs) was flat grey footprints on a grey field.
- Traffic on the route line is blue where it is moving, yellow where it is slow and red where it is heavy, the same three colours as the traffic on the streets around it.
- iPhone Duo closed screen: while driving, the turn banner moves up into the corner beside the status pill as a narrower card, instead of starting a status bar's height down the screen with dead map beside the clock.
- Place cards fetch Google's reviews and blurb in a second request only when scrolled to them, instead of with every open. Nothing visible changes on open; most opens now stay out of Google's priciest pricing tier.
- docs/CARPLAY_REQUEST.md: what to send Apple for the CarPlay navigation entitlement, and what to flip once it is granted.
### Fixed (Mapbox)
- Music stayed quiet after a spoken direction. The audio session was switched on for each prompt and never handed back, and ducking lasts as long as the session is active, not as long as it is talking. It is now released when the last queued prompt ends (telling other apps so they come back up), and podcasts pause for a prompt instead of being talked over.
- The navigation arrow sat crooked. Heading-up, it is now drawn at exactly the map's bearing, so it points straight up the screen; before it turned on its own faster ease and disagreed with the map through every bend. At a red light or off the route line the direction of travel is held instead of falling back to the compass, which in a car reports how the phone sits in its mount.
- Closing a place card with the X could freeze the app and heat the phone. The collapsed sheet height was a detent whose identity changed every time the search bar re-measured, which is exactly what closing a card triggers, so the sheet could re-lay itself out without settling. The stop now has one fixed identity, the measured heights are whole points, and the sheet height is reported in 4pt steps rather than every frame. Not reproduced on a device yet.
- Speed limits could stay blank for the first miles on a phone that had never driven a road, while another phone showed them at once: the quick Mapbox answer waited for the slow, rate-limited OpenStreetMap tiles before either was shown. Mapbox's limits go up as soon as they arrive, and the lookup uses the car's position on the route rather than a raw fix that can sit two lanes off the centreline.
- On the closed Duo the card's grabber floats over the photo instead of holding a strip above it, and at full height the favourite and close buttons step left of the clock pill instead of hiding under it.
- The place card on iPhone Duo's closed screen is Liquid Glass again instead of a dark slab, the photo's fade is light, and after a fold the content no longer sits 40pt narrower than the card (it was pinned to the width the scroll view had while the status rail was up).
- Two freezes on iPhone Duo that ended with iOS killing the app (watchdog, "failed to terminate gracefully"): a control that steps around the status cluster could measure itself a little wider every layout pass; its inset is now capped at the rail's width so layout always settles. Folding the phone with a card up also put the vertical rail back and shifted the card under it: the card now re-decides after the width settles and asks for the horizontal bar again.
- The Discover and You tabs lost their horizontal status bar when the map itself wanted the rail: the app-wide switch overrode every page's own answer; it now defers to the page unless a card is up.
- The build installed over Tailscale was a Debug build (unoptimised SwiftUI, a 55 MB debug dylib), which is most of why the app felt sluggish on the phone; `Scripts/remote-install.sh` builds Release by default now, the same configuration TestFlight ships.
- Fit transit journeys on narrow, short screens with merged walks, minute labels, line-coloured alternatives, and earliest-arrival comparisons.

- iPhone Duo closed screen: the weather widget and the 3D/Look Around column no longer pile up at the top-left when a place or directions card leaves little map; both step aside under 300pt of visible map. Category chips fade out at the clock column instead of being cut mid-word. Search suggestions no longer repeat the same place three times. The place card's Save, Call and Website buttons use readable material instead of teal-on-teal.
- Opening a place card on iPhone Duo's closed screen froze the app: the card's edge-to-edge photo rows measured their own safe-area insets, padded by them, and re-measured forever. The card now measures once at its root.
- Persist Mapbox Map Matching speed limits for repeat trips using the exact ordered road trace, without storing access tokens; reuse fresh matches for 30 days and retain a 90-day fallback when refresh requests fail. Failed or empty lookups never become cached coverage.

- Transit sheet: when you're leaving now and live times are fresh, point to the first train you can actually make, from the walk to the station plus two minutes to reach the platform. Hidden for trips planned for a later time.
- Transit sheet: show how fresh live subway times are ("Live · updated 20s ago"). A feed more than 3 minutes old, or one that can't be reached, now says so and shows the schedule instead of passing old predictions off as live. The board refreshes every 30 s while open, and a failed fetch can be retried right away.
- Live departures and service alerts now cover express variants (6X, 7X, FX), which had no feed at all. Alerts also include outages at the boarding or exit station and alerts with no end time. If the alerts feed fails, the sheet says so instead of implying good service.
- Make airport indoor place labels, dots, connectors and gate tags tappable, opening the existing place card at the label’s location; hidden floors remain unselectable.

- Redraw the location puck's direction cone when compass accuracy changes, so the cone narrows or widens as the heading settles.
- Skip rewriting the puck's map layers when a fix changes only its timestamp, speed or predicted path; the skip used to compare those too and never fired.
- Write the puck's per-frame properties straight to the style instead of reading each layer back first.
- Log failed puck style edits instead of discarding them, and read the Mapbox token for speed-limit lookups once.
- Keep each subway line's drawn coordinates instead of unpacking its polyline on every map update.
- Prefer vehicle course over the phone compass on CarPlay, and keep the map's bearing when neither reading is valid instead of snapping north.
- Clear navigation camera padding when applying a browsing camera or place flight.
- Pause the map's glide display link once the puck and camera have settled, and wake it on the next fix or camera change, so a parked phone stops redrawing 120 times a second.
- Ask for 60 Hz instead of 120 Hz in Low Power Mode or when the phone runs hot.
- Only treat a standalone 429 as lost satellite imagery, so a tile path like /14/4290/6105 no longer flips the map out of satellite.
- Use Mapbox's night driving style on CarPlay after dark.
- Cap the subway line roundels at the 40 nearest.
- Preserve saved disk-cache entries when the app backgrounds before that cache has been read.
- Keep category loading state owned by the current search: cancelled requests can no longer clear a replacement's spinner. Clear old errors when retrying.

### Build and backend

- Pin Supabase (2.55.6) and GoogleSignIn (7.1.0) exactly, require arm64 instead of armv7, and add check constraints on traffic report kind and coordinates.

### Documentation

- Refresh the README: introduce Waypoint MB as the Mapbox edition, list the Liquid Glass home, Discover and Guides, nationwide speed limits, indoor maps, menu cards and iPhone Duo support, and bring the architecture diagram in line with the current services.

### iPhone Duo (Mapbox) — October 27, 2026

- On iPhone Duo unfolded, move the weather pill and the right-hand map controls in from the display's rounded corners, so the air-quality pill is no longer clipped and the buttons no longer hug the bezel.
- On iPhone Duo's closed screen, stretch the place card's buttons, Menu card, stats and sections across the full card with even margins, instead of stopping short of the status-bar column and leaving a lopsided gap on the right.
- Keep the home category chips inside the safe area, so on iPhone Duo they stop before the status-bar column on the right instead of scrolling under the clock and Wi-Fi icons.
- On wide windows (600 pt or more: iPhone Duo on its side, or a large iPhone in landscape), show the search page as a glass panel down the leading edge with the map live beside it, and cap the home search pill and chips at the panel's width.
- Track the window's width as well as its height, so folding or unfolding iPhone Duo mid-session re-lays out the screen.
- Unfolded, keep the search pill phone-sized and let the category chips run across beside the map instead of cutting off after "Coffee".
- Give the place card and directions card a minimum resting height, so on a short window (iPhone Duo unfolded is ~670 pt tall) the Directions, Save, Call and Website buttons are no longer cut off.
- Lift the 3D and Look Around buttons above the Mapbox wordmark while a place card is open, and hide the scale bar, which ran under the directions button and tab bar.
- Tint the turn banner dark so its white text reads on a Day map, cap the banner and trip bar at phone width on wide windows, and move the Mapbox wordmark beside the recenter button during navigation instead of mid-map.
- Unfolded, keep the search pill phone-sized and let the category chips run across beside the map instead of cutting off after "Coffee".
- Give the place card and directions card a minimum resting height, so on a short window (iPhone Duo unfolded is ~670 pt tall) the Directions, Save, Call and Website buttons are no longer cut off.
- Lift the 3D and Look Around buttons above the Mapbox wordmark while a place card is open, and hide the scale bar, which ran under the directions button and tab bar.
- Tint the turn banner dark so its white text reads on a Day map, cap the banner and trip bar at phone width on wide windows, and move the Mapbox wordmark beside the recenter button during navigation instead of mid-map.
- Show a row of the place's own photos under each search result, like Google Maps' list, so you can see the food before you tap; tapping one opens the place.
- Put the photo carousel straight under the action buttons on a place page, and add a Menu row for places that serve food. Google doesn't give apps menu data, so it opens the place's Google Maps page (or its website) where the menu lives.
- Fix the search page showing the map through its right edge on iPhone Duo's closed screen.
- Replace the Menu link with a glass Menu card on restaurant pages: Google's typical spend per person ("$30–40 per person"), menu pages picked out of the place's own photos by on-device text recognition (a photo that's mostly text and prices), and a link to the full menu. Google doesn't label menu photos for apps, so the pages are only shown when a photo reads as one.
- Unfolded, dock the place and directions card along the left edge beside the map (iOS 27 sheet placement) instead of floating it over the middle.
- On iPhone Duo's closed screen, run the place photos and buttons under the status-bar column, which only occupies the top corner, instead of leaving a dead strip down the card's right side.
- Load Google photos and details for big places tapped on the map, such as campuses and parks, whose map pin sits far from Google's centre point (City College's are ~400 m apart). Retry a failed Google lookup once before falling back to Apple's photo-less card.
- Keep more of the map cached: Mapbox's on-disk tile store grows from 50 MB to 500 MB, so areas you've browsed load instantly on the next launch, and the in-memory tile budget is raised so zooming back out or folding/unfolding redraws without blank tiles.

### Outside New York — October 25, 2026

- Stop treating other cities' transit as New York's. A ride that boards outside the five boroughs (LA Metro's "A Line", Chicago's "L") no longer takes the NYC subway colours, track geometry, station chains, next-stop callouts or MTA live arrivals; it keeps the colours Google supplies and shows scheduled times.
- Name New York in the Sources list, since the MTA and speed-limit data cover only that city.
- Voice search recognises the device language instead of only US English, falling back to US English if unsupported.
- Add region-gating tests. Still New York only: the MTA map overlay, bundled indoor venues, and NYC DOT speed limits.

### Housekeeping

- Remove the unused `TransitNavigationDetailSheet` view and ignore Xcode user state, logs, and editor folders in `.gitignore`.

### Nationwide speed limits — October 25, 2026

- Show posted speed limits while driving anywhere in the US, not just New York. Limits for the road ahead now also come from Mapbox Map Matching, which covers residential and rural roads; OpenStreetMap remains the fallback and NYC DOT data is still used only inside the five boroughs.
- Fall back to a second Overpass server when the main one is busy or rate-limited, so the sign survives heavy use.
- Show no limit, rather than a guess, when no source has data for a road. Limits display in mph for US locales.
- Speed cameras and school-zone warnings are not offered, since there is no nationwide licensed source.

### Liquid Glass home redesign (Mapbox) — October 25, 2026

- Redesign the home screen around floating Liquid Glass: search pill (mic, profile), scrolling category chips wired to category search, and map-mode, recenter and directions buttons. Explore, Discover and You live in a native glass tab bar.
- Replace the Apple-style search sheet with a full-screen glass search page: recents, a photo-led "Near You" carousel, trending photo grid, live suggestions with a one-tap route button, and photo results for categories.
- Add a Discover tab and Waypoint Guides: a photo shelf, a guide page, numbered map pins and a swipeable glass strip that flies the map from place to place. Guides are built from top-rated nearby Google places, not editorial.
- Make map modes distinct: Driving gets gold highways, no shop labels, flat buildings and zoom-scaled traffic; Transit keeps the chosen light instead of snapping to day; the selected mode is remembered. Satellite shows a "Use Explore" banner when Mapbox can't load imagery.
- Add a Map Light picker (Auto, Day, Dawn, Dusk, Night) to the map-modes card.
- Move the Mapbox wordmark, attribution and scale bar to the bottom-left above the tab bar, and lift the 3D, Look Around, floor and Browse controls clear of them.
- Make the profile avatar in the search pill readable in dark mode.
- Update the UI tests for the new home screen.

### TestFlight readiness (Mapbox) — October 25, 2026

- Ship the Mapbox build as `com.danielguzman.waypoint.mapbox` (widget `.mapbox.widgets`) with its own App Group `group.com.danielguzman.waypoint.mapbox`, so it can never replace the MapKit app. Add `CFBundleDisplayName` driven by `APP_DISPLAY_NAME` (default "Waypoint").
- `Scripts/archive.sh` now rejects a missing, non-`pk.` or `sk.` Mapbox token, warns on placeholder keys, and passes `-packageAuthorizationProvider netrc` and `-allowProvisioningUpdates`.
- `ci_post_clone.sh` writes the optional MTA, Supabase and Google Sign-In settings from Xcode Cloud environment variables.
- Remove a release-build `print` from Sign in with Apple failure handling.
- Point simulator permission commands, Secrets example and Supabase notes at the new bundle ID.
- Record the registered App Group, existing App IDs and the new App Store Connect record (Waypoint: Maps & Navigation) in `TESTFLIGHT.md`, and reduce the portal checklist to what remains.
- Document the Google OAuth client for the Mapbox bundle ID, the Supabase Google/Apple provider updates, and the Google consent-screen Testing-mode limit.
- Add `PRIVACY_LABEL.md` (App Privacy answers draft) and rewrite `TESTFLIGHT.md` with the ordered portal checklist, key requirements, NYC-only limits, and paste-ready beta description and "What to test".
- Document the published privacy policy URL, the saved TestFlight Test Information and the Mapbox billing/token setup in `TESTFLIGHT.md`. Record the published App Store Connect App Privacy answers.
- Record Mapbox usage notifications and the US-only App Store availability in `TESTFLIGHT.md`.
- Rename the app to **Kova Maps**, the first app under the Kova brand: home-screen name (`APP_DISPLAY_NAME`), permission prompts, in-app messages, the navigation notification title, `PRIVACY_LABEL.md`, README and `TESTFLIGHT.md`. The bundle ID, App Group, project and repo names are unchanged.
- Record the Kova umbrella privacy policy (`xDaniel1/kova-privacy`) replacing the Waypoint-only page.

### Navigation presentation — October 13, 2026

- Keep the location marker circular and visible over 3D buildings using a viewport-facing symbol.
- Center the driver horizontally in the usable screen area, with room above the arrival card. Animate recentering and predict the arrow and camera bearing through route turns.
- Continue marker smoothing while the camera is panned away; route overview releases follow mode and the bottom-left location button restores it.
- Render the map beneath the bottom safe area and move Mapbox credits below the navigation banner.
- Add a debug-only deterministic navigation replay, camera layout checks, and pan/overview/recenter UI checks.

### Mapbox 2 experiment — October 13, 2026

- Scope indoor geometry, floors, and Apple places to one mapped venue boundary.
- Keep unknown-floor places in the directory without drawing them on every floor; preserve multiple floors, decimal commas, fractional basements, and repeat-on levels.
- Guard indoor results against cancelled requests and clear venue-specific places when leaving a venue.
- Make indoor POIs tappable, scroll long floor lists, and select a floor using mapped content.
- Predict navigation presentation from timestamped GPS samples along the matched route, independently of heading updates. Ignore older fixes, bound prediction during signal loss, and stop the display driver when the map disappears or the app is inactive.
- Add venue isolation and irregular-GPS regression checks, plus an assertion that floor selection actually changes in the indoor UI test.

### Navigation refinement — September 23, 2026

- Immediately invalidate old routes when travel mode or route preferences change, so the previous mode's GO action cannot remain available during the request debounce. Ending directions clears loading state.
- Keep the blue-dot heading cone and navigation arrow rotating through north along the shortest arc.
- Honor Reduce Motion for search cards, compass/3D controls, speed/lane overlays, location indicators, and transit cards.
- Give transit itinerary and end-navigation controls 44-point tap targets and VoiceOver labels.
- Add opt-in live driving, walking, cycling, bus, and subway route replays through the navigation engine (`TEST_RUNNER_WAYPOINT_LIVE_TESTS=1`). These test actual provider geometry with simulated GPS; they do not measure on-device frame time, battery, or real transit travel.

### Added

- Bicycle directions — MapKit first, with Google Routes as the fallback where Apple has no cycling coverage.
- Driving routes come from Google's traffic-aware routing, so the amber and red stretches sit on the exact road they were measured on and survive a reroute. Arrive-by trips and any Google failure fall back to MapKit.
- Traffic you've already driven through stops being painted, the camera eases in as a turn gets close, and walking routes are dotted like Apple's.
- Reduce Motion is respected across the map, directions card and navigation, including the camera flights.
- Background location during active navigation: requests "Always" authorization contextually (only when a trip actually starts, not on launch — Apple rejects apps that ask upfront) and lets location updates keep flowing if the app is backgrounded mid-drive, so rerouting/ETA stay accurate. Turned back off when the trip ends.
- Local notifications for the next turn when the app is backgrounded during navigation, using the same phrasing as the in-app voice guidance. This is honestly *local*, not push — there's no backend server to send anything from, so true remote/silent push isn't something this app can build without one.

## [0.2.0] - 2026-08-02

### Fixed

- Search bar needed two taps before the keyboard would actually pop up — the glass background was eating the first tap for its press animation. Fixed with a `simultaneousGesture` so focus happens right away.
- Was hammering the Google API way more than needed. Place detail was re-fetching full details every time you opened the same place, even ones you'd already seen. Added a simple in-memory cache (1 hour TTL) so repeat opens are free. Also added a debounce on route recalculation so flipping avoid-tolls/highways toggles back to back doesn't fire a request per toggle.

### Fixed

- Favorites were unreachable: the only "Add to Favorites" control (a circle in the search-results list) only rendered when the results list was showing an empty query *and* a place was already selected — a state combination the app's own navigation never produced, since selecting a place always cleared the query-empty condition and left the results list. Added a real favorite-star toggle to the place detail card itself (`favoriteButton`, next to share/close), the reachable, expected location.

### Fixed

- All Google API calls (Places, Routes, Weather, Air Quality, Roads) started failing app-wide — place details, search, directions, weather, and Around Me all broke — after the Google API key was restricted to this app's iOS bundle ID in Cloud Console (the security fix flagged earlier in this project). That restriction is enforced by an explicit `X-Ios-Bundle-Identifier` request header, not inferred automatically, and nothing in the app was setting it. Added a shared `GoogleAPIRequest.addBundleIdentifierHeader()` used by every Google-calling service. Places *photos* needed a separate fix — `AsyncImage` has no way to attach custom headers — so added `GooglePhotoImage`, which fetches the image data manually with the header set, as a drop-in replacement everywhere a Google photo URL was rendered.
- Directions card's route-pager page dots read as jammed against the sheet's bottom edge with no breathing room, unlike Apple Maps' spacing — added bottom padding to match.

### Added

- Search-along-route — while navigating, a search button on the nav overlay lets you pull up Gas/Food/Coffee/EV Charging/Parking near where you're headed and add one as a stop without leaving the route. Right now it searches near a point about a third of the way down the remaining route rather than the whole path — good enough for now, might revisit later.
- Real multi-stop routing — "Add Stop" opens a search sheet and adds the place as an actual waypoint sent to Google Routes, so it's one real route through all your stops instead of separate legs glued together. Only shows one route option when you have stops since Google's Routes API doesn't do alternates + waypoints at the same time.
- Spoken turn-by-turn voice guidance using AVSpeechSynthesizer — announces the current turn, a heads-up before the next one, and arrival. Mute button actually works now.
- Auto-reroute — if you drift off the route it recalculates automatically instead of just sitting there wrong.
- Redid the home screen to look more like Apple Maps — partial-height sheet with search bar, saved places row, recents, favorites. Scrolling up expands it to full height.
- Swipeable route alternates in the directions card, matching how Apple Maps lets you page through route options.
- In-app directions — no more bouncing out to Apple Maps. Computes the route with MKDirections, draws it on our own map, shows distance/ETA. (Can't do real turn-by-turn since Apple doesn't expose that to third-party apps.)
- UI test suite covering search, category pills, place detail, and the directions flow.
- Google Places-backed place detail sheet — photos, ratings, reviews, hours, phone/website/address.
- Search sections only show up once you actually tap into the search bar, matching Apple Maps instead of dumping suggestions on you immediately.
- Full pass to make the UI look more like Apple Maps — custom map controls, glass search bar, real voice search, weather widget, Nearby section, tip card, Favorites with quick-add.
- Search with autocomplete, category pills, recents — Apple-Maps style bottom sheet.
- App icon + accent color.
- Initial project setup — folder structure, XcodeGen config, README/CHANGELOG/LICENSE.
- Base map view centered on current location, with a proper permission-denied screen instead of just showing a blank map.
- Crash/hang diagnostics (`CrashReportingService`), no third-party SDK or server: on iOS 27+, subscribes to MetricKit's `MetricManager.diagnosticReports` for real crash/hang/CPU/disk-write/memory-exception reports, persisted locally (last 20) and shown in a real "Diagnostics" section of the Profile sheet — replacing the profile screen's dead-end "Accounts aren't built yet" with something actually useful, and fixing its now-stale claim that favorites/recents are device-only (they sync via iCloud now). Below iOS 27, falls back to a same-launch "did last run end cleanly" signal (`lastRunEndedCleanly`, plain `UserDefaults`, works down to this project's iOS 26 floor) — cruder, but available immediately instead of MetricKit's typical multi-hour delivery delay. Honest limitation either way: this is on-device only, checked the next time someone opens the app — not a real-time alert.
- Congestion drawn directly on the map: driving routes now request Google's `speedReadingIntervals` (per-segment live-traffic speed) and draw the slow/jammed stretches as orange/red overlays on top of the base route line, in both the directions preview and during active navigation (`CongestionSegment`) — not just the existing whole-route "has traffic" badge. Honest gap: Google's Routes API only exposes per-segment *speed*, not discrete incident type/location (accident, closure, construction), so this draws congestion, not incident icons — that would need a different data source.
- Live Activity / Dynamic Island + home screen widget: a new `WaypointWidgetsExtension` target adds a Lock Screen/Dynamic Island Live Activity (`NavigationLiveActivityWidget`, via `LiveActivityService`) showing destination, ETA, current instruction, and remaining distance while navigating — started on GO, refreshed every ~20s or immediately after a reroute, ended with the trip. A home screen widget (`NextDestinationWidget`) shows the same destination/ETA for the active trip, or an honest "No active trip" state otherwise (no on-device trip prediction — that's a private Apple/Siri capability). The widget extension can't read the app's in-memory state directly, so `NavigationWidgetDataStore` writes a small snapshot to a shared App Group container and force-reloads the widget's timeline on every change. Live Activity updates are local (the app pushes them directly while running); they will NOT keep updating if the app is force-quit or fully backgrounded for a long time — that needs remote/push-updated Live Activities (APNs + a server component), out of scope here.
- "Around Me" quick-category grid on the home card: Gas, Food, and EV Charging chips that run a real Google Places Nearby Search around the user's current location (`AroundMeViewModel`), expanding into a result strip with photo, rating, and distance — tapping a result opens the same real place-detail card as any other search result. Tapping the open category again collapses the strip.
- Editable Favorites: rename a saved place and give it a custom emoji/color pin instead of the auto-derived category icon, via an edit sheet opened from a swipe action in the full Favorites list or a long-press on a Places circle (`EditFavoriteSheet`, `FavoritesStore.update`). Renaming only changes how the favorite displays (`FavoritePlace.displayTitle`) — selecting it still searches Google Places by the real name, so a nickname like "Mom's House" doesn't break re-opening the place card.
- iCloud sync for Favorites and Recents: both stores now read/write through `NSUbiquitousKeyValueStore` instead of local-only `UserDefaults`, so a favorite or recent search added on one device shows up on the user's other signed-in devices (`KeyValueStore` protocol makes the backing store swappable, so tests use an in-memory fake instead of needing a real iCloud account). Requires enabling the iCloud → Key-value storage capability for this App ID in the Apple Developer portal — the `com.apple.developer.ubiquity-kvstore-identifier` entitlement alone isn't enough without that. Honest limitation: iCloud key-value storage is last-write-wins per key, not a per-item merge, so editing favorites from two offline devices at once will have the later sync overwrite the earlier one's changes to the whole list.
- Search-along-route: during active navigation, a search button in the nav overlay opens category chips (Gas, Food, Coffee, EV Charging, Parking) that query Google Places Nearby Search around a point roughly a third of the way along the remaining route, and tapping a result adds it as a real stop that recalculates the live route in place (`SearchAlongRouteViewModel`, `SearchAlongRouteSheet`). Honest simplification: this searches near one point ahead rather than a true corridor along the whole remaining polyline — building an actual route-corridor search is real additional work this doesn't attempt yet.
- Real multi-stop routing: "Add Stop" opens a search sheet (`AddStopSheet`) and inserts the chosen place as a real waypoint (`DirectionsViewModel.stops`, `RouteStop`), passed to Google Routes as `intermediates` so the whole trip is one live-traffic-aware route through every stop in order, not separate legs stitched together. Stops show as orange pins on the map and as removable rows in the directions card. Google's Routes API doesn't support alternates alongside waypoints, so a route with stops shows exactly one option rather than three. The MapKit fallback has no multi-waypoint API, so a route with stops honestly reports it needs the Google Routes API rather than silently dropping stops.
- Real spoken turn-by-turn voice guidance (`VoiceGuidanceService`, `AVSpeechSynthesizer`): speaks the current maneuver on nav start, a "coming up" cue ~500ft before the next turn, the turn itself as you reach it, and an arrival announcement. The mute button is now a real toggle instead of an inert icon.
- Automatic rerouting: two consecutive GPS fixes more than 45m from the route polyline trigger a recalculation via the same `GoogleRoutesService` call Directions uses, carrying over the trip's avoid-tolls/highways/ferries preferences, and swap the new route in live.
- Apple-Maps-style home card: the app now opens with the sheet resting at a partial height showing the search bar, a "Places" row of saved-place circles with straight-line distances, a grouped "Recents" card, and a "Your Places"/Favorites collection tile. Scrolling the card pulls the sheet to full height. Each section header's chevron opens the full list (`SavedListSheet`) with swipe-to-remove. Apple's Home/Work entries and the curated "Guides We Love" shelf are editorial/private data we have no source for, so this shows only places you've actually saved on the device.
- Swipeable route alternates in the directions card: at rest the card pages horizontally through one route at a time with page dots, and swiping re-highlights the matching line on the map; pulled to full height it lists every alternate at once with the selected one outlined in blue — matching Apple Maps' collapsed/expanded directions card.
- In-app directions: "Get Directions" no longer hands off to Apple Maps. `DirectionsViewModel` computes a route via `MKDirections` for a Drive/Walk/Transit mode picker, drawn as a `MapPolyline` on our own map with the camera fit to it; the same bottom sheet shows a distance/ETA summary. Real turn-by-turn voice guidance is a private system feature Apple doesn't expose to third-party apps, so this deliberately shows the calculated route and ETA only, and says so in the UI rather than implying more.
- XCUITest suite (`WaypointUITests`) covering the collapsed search bar, focus-reveals-sections behavior, category pills, live suggestion selection into the place detail card, the profile sheet, the map style menu, and the full in-app directions flow (mode switching, staying in-app). Runs against a real Google Places API key.
- Google Places–backed place detail sheet: photo carousel, star ratings, reviews (author, rating, relative time, text), open/closed status with expandable weekly hours, tap-to-call phone, tap-to-open website, and tap-to-directions address. `GooglePlacesService` resolves a MapKit search result to a Google place via Text Search (New), then fetches Details with an explicit field mask. The same bottom sheet morphs from search into the place card, matching Apple Maps rather than stacking a second sheet. Google's Places API does not expose structured menu data or in-app ordering (that's private to Google's own app), so this surfaces photos/reviews/hours/contact info honestly rather than faking a menu.
- Search sections (tip card, Places, categories, Nearby, Recents) now only appear once the search field is focused — the collapsed sheet shows just the search bar, matching Apple Maps instead of always showing suggestions.
- Full Apple-Maps-mirrored UI pass: custom-positioned glass map controls (3D toggle + compass bottom-left, map-style menu + location button bottom-right, via MapKit's scope-based standalone controls), a blue-tinted glass search field with a profile placeholder button, real on-device voice search (`SpeechRecognitionService` via `SFSpeechRecognizer`/`AVAudioEngine`), a WeatherKit-backed floating weather widget (hidden until the WeatherKit capability is enabled with a paid account), an honestly-labeled "Nearby" section (`NearbyPlacesService`, real `MKLocalPointsOfInterestRequest` data) and dismissible tip card in place of Apple's private Siri/transit suggestions, and a local Favorites/"Places" feature (`FavoritesStore`) with a quick-add row.
- Apple-Maps-style search: a persistent Liquid Glass bottom sheet (collapsed/medium/large detents, map stays interactive underneath) with a floating search field, category shortcut pills (Restaurants, Coffee, Gas, Groceries, Hotels), live autocomplete suggestions via `MKLocalSearchCompleter`, and a "Recents" list persisted locally via `RecentSearchesStore`. Selecting a result resolves it with `MKLocalSearch`, drops a marker on the map, and recenters the camera.
- App icon (indigo-to-teal gradient with a pin/waypoint glyph) and accent color, replacing the placeholder that disabled icon compilation.
- Initial project scaffold: folder structure, XcodeGen `project.yml`, `.gitignore`, README, CHANGELOG, LICENSE, and gitignored `Secrets.xcconfig` / committed `Secrets.xcconfig.example` for the Google Places API key.
- Base MapKit map view centered on the user's current location, using `CLLocationUpdate.liveUpdates()` via `LocationManager` and `MapViewModel`. Shows a graceful in-app prompt with a link to Settings when location permission is denied or restricted, instead of a blank map.

### Fixed

- API key wasn't actually being read at runtime — Xcode's auto-generated Info.plist doesn't support custom keys, so `GOOGLE_PLACES_API_KEY` never made it into the app no matter what was in Secrets.xcconfig. Switched to a real Info.plist to fix it.
- Drive/Walk/Transit picker didn't actually switch modes when tapped. Swapped the native segmented picker for custom buttons wired directly to the view model.

### Changed

- Moved route preferences (avoid tolls/highways/etc) into the "Options" chip instead of a separate row, matching where Apple puts it.
- Bumped deployment target to iOS 26 to use Liquid Glass instead of the old material backgrounds.
