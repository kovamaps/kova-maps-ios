#!/usr/bin/env python3
"""Pre-fetches OpenStreetMap indoor data for airports and major venues into IndoorCells/.

The core cells are then copied into the app bundle (`indoor_bundle_core.py`); publish every cell
to R2 with `supabase/imports/publish_indoor.py`.

Writes one file per map cell, named and bounded exactly as IndoorMapService requests them, so
these venues load instantly and offline.

    python3 Scripts/fetch_indoor_venues.py                 # fill in cells that are missing
    python3 Scripts/fetch_indoor_venues.py --refresh       # rebuild every cell
    python3 Scripts/fetch_indoor_venues.py --refresh JFK SFO   # rebuild only these areas
    python3 Scripts/fetch_indoor_venues.py --refresh "Roosevelt Field"   # or venues (VENUES)
    python3 Scripts/fetch_indoor_venues.py --osm-api       # skip Overpass, read OpenStreetMap's own API
    python3 Scripts/fetch_indoor_venues.py --postpass      # read Postpass instead: the same elements, in seconds
    python3 Scripts/fetch_indoor_venues.py --no-overture   # skip the Overture names (no duckdb needed)

Every area it writes is then run through `indoor_enrich.py`: gates with no floor get the one
their neighbouring gates agree on, and unnamed shop units get a name from Overture Maps Places.
Then `indoor_prune.py` runs over every venue: a floor with no named place on it (only stairs,
lifts or unnamed rooms) is taken off the data, so it gets no floor button.

Airports are fetched with one Overpass request for the whole terminal area, then cut into cells
locally: one busy-server round trip instead of twenty. Each cell keeps every element whose
bounds touch the cell widened by MARGIN, the same box the app asks Overpass for.

Only the tags the app reads are kept and coordinates are rounded to 6 decimals (about 10 cm),
which roughly halves the bundle against a raw Overpass response.
"""
import collections, json, math, pathlib, sys, time, unicodedata, urllib.error, urllib.parse, urllib.request

from indoor_levels import clean_level

CELL, MARGIN = 0.006, 0.002
OUT = pathlib.Path(__file__).resolve().parent.parent / "IndoorCells"  # all cells; indoor_bundle_core.py picks what ships
# Public Overpass instances, tried in turn. They are volunteer-run and often busy (504, refused,
# timeouts), so each round goes through all of them before backing off.
ENDPOINTS = [
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.private.coffee/api/interpreter",
    "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
]
# Generic: no personal or project details go to third-party servers.
USER_AGENT = "indoor-map-prefetch/1.0"

VENUES = {
    "Canal Street": (40.7188, -74.0008),
    "Lexington Avenue–59th Street": (40.7627, -73.9677),
    "Delancey Street–Essex Street": (40.7185, -73.9882),
    "Grand Central": (40.7527, -73.9772), "Oculus": (40.7114, -74.0112), "Brookfield Place": (40.7126, -74.0152),
    "Fulton Center": (40.7102, -74.0091), "Penn Station": (40.7506, -73.9935), "Moynihan Train Hall": (40.7517, -73.9963),
    "Port Authority": (40.7570, -73.9903), "Hudson Yards": (40.7537, -74.0011),
    # Malls and stations with real floor plans in OSM. Queens Center,
    # Cross County, Westchester Airport and the ferry terminals were
    # tried and have no indoor data worth shipping yet.
    "Roosevelt Field": (40.7395, -73.6130),
    "Jamaica Station": (40.6999, -73.8080),
    "Atlantic Terminal": (40.6843, -73.9772), "Macy's Herald Square": (40.7508, -73.9895),
    # Listed (KnownVenue.bundled) but had no bundled cell until the 2026-11-23 audit: 30 shops with floors.
    "Columbus Circle": (40.7684, -73.9827),
}

# Airports, as south, west, north, east around the terminals and their landside (garages, rental
# cars, rail stations, pick-up curbs), not the airfield. Each is fetched whole and cut into cells.
AIRPORTS = {
    "LAN": (42.7745, -84.5913, 42.7757, -84.5878),
    "MLI": (41.4521, -90.5084, 41.4548, -90.5051),
    "MOB": (30.6806, -88.2459, 30.6832, -88.2432),
    "EUG": (44.118, -123.215, 44.1204, -123.211),
    "SBA": (34.424, -119.8372, 34.4257, -119.8357),
    "ITO": (19.714, -155.044, 19.7156, -155.037),
    "FAI": (64.8166, -147.8703, 64.8187, -147.866),
    "ABE": (40.651, -75.4365, 40.6536, -75.433),
    "RAP": (44.0376, -103.0617, 44.0399, -103.0595),
    "ROA": (37.3199, -79.9717, 37.322, -79.9694),
    "MSN": (43.1335, -89.3466, 43.1379, -89.3451),
    "MDT": (40.1944, -76.7571, 40.1971, -76.7541),
    "CID": (41.887, -91.703, 41.8896, -91.6989),
    "BTV": (44.4677, -73.1559, 44.4708, -73.1537),
    "FAR": (46.9193, -96.8267, 46.9206, -96.823),
    "BIL": (45.8032, -108.5389, 45.8049, -108.5356),
    "PVU": (40.2132, -111.7144, 40.2152, -111.712),
    "BUF": (42.9325, -78.735, 42.937, -78.729),
    "CHS": (32.8834, -80.039, 32.8867, -80.035),
    "RIC": (37.505, -77.334, 37.511, -77.329),
    "GSP": (34.889, -82.2195, 34.894, -82.215),
    "GSO": (36.1025, -79.9385, 36.107, -79.933),
    "ECP": (30.3535, -85.8005, 30.3565, -85.7975),
    "LEX": (38.0355, -84.6005, 38.0385, -84.597),
    "CAE": (33.9445, -81.1265, 33.9475, -81.124),
    "JAN": (32.309, -90.078, 32.312, -90.0735),
    "JFK": (40.636, -73.797, 40.652, -73.771),
    "LGA": (40.767, -73.889, 40.779, -73.858),
    "EWR": (40.684, -74.188, 40.700, -74.172),
    "MCO": (28.410, -81.326, 28.442, -81.294),
    "ATL": (33.634, -84.449, 33.646, -84.416),
    "LAX": (33.938, -118.414, 33.949, -118.393),
    "ORD": (41.970, -87.913, 41.987, -87.886),
    "SFO": (37.609, -122.396, 37.622, -122.380),
    "MIA": (25.790, -80.295, 25.801, -80.271),
    "DFW": (32.888, -97.048, 32.914, -97.030),
    "BOS": (42.358, -71.033, 42.372, -71.013),
    # Florida airports Mapbox has no floor plans for; OpenStreetMap maps their gates, shops and rooms.
    "FLL": (26.064, -80.153, 26.080, -80.135), "JAX": (30.487, -81.693, 30.499, -81.680),
    "PBI": (26.684, -80.096, 26.693, -80.085), "RSW": (26.520, -81.764, 26.535, -81.747),
    "SFB": (28.771, -81.249, 28.781, -81.239), "SRQ": (27.383, -82.559, 27.392, -82.548),
    "PIE": (27.899, -82.699, 27.911, -82.686), "DAB": (29.180, -81.063, 29.189, -81.053),
    # Tampa: Mapbox draws its plan; ours gives the directory its gates' terminals and floors
    # (added by the 2026-11-23 indoor audit: 6 terminal outlines, 60 gates, 230 indoor features).
    "TPA": (27.970, -82.544, 27.988, -82.526),
    # Top-30 US airports outside NY/FL with good indoor mapping (gates on floors, rooms, shops),
    # added after the 2026-11-23 audit. Boxes from their terminal outlines plus the garages.
    "DEN": (39.845, -104.684, 39.866, -104.662),
    "SEA": (47.436, -122.307, 47.451, -122.294),
    "MSP": (44.870, -93.230, 44.893, -93.193),
    "IAH": (29.982, -95.355, 29.992, -95.329),
    # The rest of the top US airports whose terminals OpenStreetMap maps inside (probed 2026-11-23:
    # floored gates, shops or indoor ways). Boxes: every passenger terminal and concourse outline
    # (not cargo, FBOs or hangars) plus ~280 m for the curbs and garages.
    "SAN": (32.728, -117.209, 32.737, -117.187),
    "IAD": (38.94, -77.458, 38.956, -77.437),
    "LAS": (36.077, -115.158, 36.09, -115.13),
    "SLC": (40.782, -111.996, 40.793, -111.976),
    "DCA": (38.844, -77.048, 38.861, -77.038),
    "HNL": (21.327, -157.929, 21.339, -157.908),
    "DTW": (42.2, -83.367, 42.232, -83.342),
    "BWI": (39.174, -76.677, 39.186, -76.659),
    "SJC": (37.359, -121.935, 37.374, -121.918),
    "SNA": (33.672, -117.868, 33.685, -117.857),
    "SMF": (38.689, -121.598, 38.698, -121.583),
    "PHX": (33.431, -112.015, 33.441, -111.991),
    "AUS": (30.199, -97.674, 30.205, -97.66),
    "BNA": (36.123, -86.676, 36.138, -86.663),
    "PDX": (45.585, -122.603, 45.594, -122.584),
    "RDU": (35.871, -78.8, 35.882, -78.786),
    "MCI": (39.294, -94.727, 39.303, -94.715),
    "CLE": (41.402, -81.846, 41.416, -81.833),
    # The remaining large and medium US hubs (and three small ones) whose terminals OSM maps
    # inside, probed 2026-11-24 (branch indoor/more-venues). Boxes: every passenger terminal and
    # concourse outline and every gate (not cargo, FBOs or hangars), plus ~280 m.
    "PHL": (39.87, -75.256, 39.885, -75.232), "CLT": (35.215, -80.952, 35.228, -80.936), "MDW": (41.781, -87.749, 41.792, -87.737),
    "STL": (38.734, -90.372, 38.748, -90.35), "PIT": (40.491, -80.252, 40.501, -80.238), "IND": (39.711, -86.303, 39.721, -86.29),
    "SJU": (18.433, -66.011, 18.443, -65.998), "CMH": (39.994, -82.891, 40.002, -82.877), "HOU": (29.65, -95.283, 29.658, -95.272),
    "SDF": (38.18, -85.746, 38.189, -85.735), "ABQ": (35.034, -106.622, 35.052, -106.611), "BOI": (43.565, -116.227, 43.572, -116.215),
    "TUS": (32.116, -110.943, 32.126, -110.932), "TUL": (36.187, -95.894, 36.195, -95.884), "DAL": (32.841, -96.855, 32.849, -96.845),
    "BHM": (33.558, -86.758, 33.566, -86.747), "MHT": (42.924, -71.444, 42.931, -71.433), "OAK": (37.706, -122.22, 37.716, -122.207),
    "SAT": (29.522, -98.477, 29.532, -98.467), "MSY": (29.991, -90.263, 29.999, -90.251), "MKE": (42.943, -87.908, 42.954, -87.895),
    "CVG": (39.047, -84.662, 39.058, -84.649), "ONT": (34.057, -117.608, 34.064, -117.582), "BDL": (41.927, -72.694, 41.936, -72.678),
    # Large airports outside the US whose terminals OSM maps inside (40+ named places on floors),
    # probed 2026-12-24 (#144). Boxes: every passenger terminal outline that holds them.
    "ZRH": (47.4490, 8.5550, 47.4545, 8.5640), "SIN": (1.3489, 103.9822, 1.3668, 103.9945),
    "FRA": (50.0435, 8.5586, 50.0537, 8.5925), "MUC": (48.3485, 11.7770, 48.3590, 11.7960),
    "CPH": (55.6255, 12.6420, 55.6335, 12.6600), "AMS": (52.3030, 4.7560, 52.3130, 4.7740),
    "CDG": (49.0010, 2.5560, 49.0080, 2.5830), "ORY": (48.7255, 2.3560, 48.7320, 2.3700),
    "LHR": (51.4680, -0.4908, 51.4741, -0.4471), "LGW": (51.1538, -0.1790, 51.1640, -0.1600),
    "VIE": (48.1165, 16.5560, 48.1212, 16.5710), "BER": (52.3607, 13.5040, 52.3678, 13.5150),
    "DUS": (51.2765, 6.7600, 51.2824, 6.7690), "HAM": (53.6301, 10.0033, 53.6350, 10.0064),
    "BCN": (41.2858, 2.0695, 41.2921, 2.0828), "MAD": (40.4861, -3.5938, 40.4968, -3.5894),
    "YVR": (49.1904, -123.1858, 49.1994, -123.1733), "HND": (35.5415, 139.7657, 35.5567, 139.7900),
    "HKG": (22.3094, 113.9230, 22.3183, 113.9400),
    # Sydney's domestic terminals too, since #150.
    "SYD": (-33.9403, 151.1637, -33.9313, 151.1813),
    # The next airports by named places on floors, counted worldwide on 2026-12-24 (#150). Boxes: the terminals.
    "NRT": (35.7620, 140.3830, 35.7820, 140.3945), "KIX": (34.4292, 135.2374, 34.4395, 135.2525),
    "ICN": (37.4440, 126.4440, 37.4540, 126.4570), "ICN T2": (37.4620, 126.4271, 37.4741, 126.4413),
    "TPE": (25.0738, 121.2282, 25.0846, 121.2414), "DOH": (25.2594, 51.6039, 25.2707, 51.6181),
    "IST": (41.2572, 28.7349, 41.2682, 28.7501), "SAW": (40.9037, 29.3082, 40.9096, 29.3195),
    "DEL": (28.5490, 77.0786, 28.5624, 77.0903), "MNL": (14.5159, 121.0099, 14.5225, 121.0170),
    "MEL": (-37.6757, 144.8430, -37.6660, 144.8530), "AKL": (-37.0082, 174.7763, -37.0040, 174.7937),
    "JNB": (-26.1369, 28.2288, -26.1293, 28.2367), "PTY": (9.0603, -79.3919, 9.0679, -79.3861),
    "SCL": (-33.4028, -70.7965, -33.3961, -70.7912), "GRU": (-23.4292, -46.4865, -23.4234, -46.4729),
    "DUB": (53.4222, -6.2513, 53.4308, -6.2384), "STN": (51.8884, 0.2524, 51.8941, 0.2642),
    "LTN": (51.8786, -0.3787, 51.8815, -0.3716), "HEL": (60.3128, 24.9547, 60.3200, 24.9747),
    "OSL": (60.1900, 11.0900, 60.1975, 11.1060), "RIX": (56.9211, 23.9763, 56.9254, 23.9800),
    "BRU": (50.8967, 4.4780, 50.9050, 4.4926), "PRG": (50.1039, 14.2619, 50.1111, 14.2700),
    "WAW": (52.1697, 20.9679, 52.1747, 20.9733), "BUD": (47.4321, 19.2569, 47.4357, 19.2664),
    "ATH": (37.9301, 23.9418, 37.9390, 23.9503), "FCO": (41.7930, 12.2440, 41.8010, 12.2590),
    "MXP": (45.6240, 8.7113, 45.6315, 8.7173), "GVA": (46.2288, 6.1039, 46.2353, 6.1135),
    "LIS": (38.7644, -9.1370, 38.7740, -9.1240), "OPO": (41.2339, -8.6729, 41.2391, -8.6701),
    "PMI": (39.5446, 2.7268, 39.5514, 2.7386), "CGN": (50.8775, 7.1178, 50.8818, 7.1239),
    "STR": (48.6891, 9.1912, 48.6913, 9.1978),
    # The next 53, by gates and named places on floors, counted on 2026-12-25 (#158). Boxes: the passenger
    # terminals with places or gates, and the gates round them.
    "YYZ": (43.6731, -79.6372, 43.6882, -79.6068), "YUL": (45.4548, -73.7579, 45.4605, -73.7446), "YOW": (45.3205, -75.6739, 45.3262, -75.6609),
    "MEX": (19.4202, -99.0871, 19.4382, -99.0772), "CUN": (21.0356, -86.8836, 21.049, -86.8666), "LIM": (-12.0319, -77.1193, -12.0219, -77.1094),
    "GIG": (-22.8204, -43.2558, -22.8094, -43.2390), "SDU": (-22.9141, -43.1671, -22.9060, -43.1657), "DXB": (25.2408, 55.3405, 25.2603, 55.3758),
    "AUH": (24.4258, 54.636, 24.4571, 54.6498), "KWI": (29.2367, 47.9599, 29.2533, 47.9763), "MCT": (23.5969, 58.2832, 23.6048, 58.2906),
    "BOM": (19.0939, 72.8709, 19.1001, 72.8769), "BLR": (13.1965, 77.7077, 13.2014, 77.72), "KUL": (2.7449, 101.702, 2.7554, 101.7162),
    "CGK": (-6.133, 106.6488, -6.1129, 106.6718), "PVG": (31.1306, 121.7944, 31.1603, 121.8144), "CAN": (23.3829, 113.2910, 23.4079, 113.3072),
    "CTS": (42.7838, 141.675, 42.7901, 141.6824), "BNE": (-27.4063, 153.108, -27.3828, 153.1223), "PER": (-31.9457, 115.9578, -31.9229, 115.976),
    "ADL": (-34.9423, 138.5296, -34.9363, 138.5435), "CHC": (-43.4921, 172.5372, -43.4864, 172.5425), "WLG": (-41.3317, 174.8096, -41.3277, 174.8122),
    "CPT": (-33.972, 18.5958, -33.9657, 18.5985), "DUR": (-29.6207, 31.1036, -29.6164, 31.1079), "CMN": (33.3658, -7.5835, 33.3767, -7.5774),
    "NCE": (43.6563, 7.2024, 43.6656, 7.2149), "LYS": (45.7152, 5.0762, 45.7245, 5.0836), "TLS": (43.6284, 1.3692, 43.6330, 1.3772),
    "MRS": (43.4384, 5.2167, 43.4439, 5.2246), "MAN": (53.3587, -2.2884, 53.3698, -2.2671), "BHX": (52.4501, -1.7382, 52.4543, -1.7314),
    "EDI": (55.9459, -3.3659, 55.9499, -3.3561), "GLA": (55.8639, -4.4382, 55.8672, -4.4302), "BRS": (51.3844, -2.7228, 51.3870, -2.7025),
    "LCY": (51.5032, 0.0452, 51.5042, 0.0523), "ALC": (38.2834, -0.5676, 38.2886, -0.5498), "AGP": (36.6722, -4.4961, 36.6788, -4.487),
    "BGY": (45.6648, 9.6953, 45.667, 9.702), "BLQ": (44.5286, 11.2911, 44.5305, 11.2953), "CTA": (37.4694, 15.064, 37.4709, 15.0691),
    "OTP": (44.5681, 26.0767, 44.5725, 26.0821), "BEG": (44.8171, 20.2869, 44.8229, 20.2934), "ZAG": (45.7385, 16.0735, 45.7440, 16.0835),
    "SOF": (42.6881, 23.4008, 42.6919, 23.4158), "KRK": (50.0718, 19.7997, 50.0733, 19.8038), "GDN": (54.3803, 18.4615, 54.3831, 18.4695),
    "TLL": (59.4155, 24.7988, 59.4174, 24.8035), "BTS": (48.1687, 17.1984, 48.1705, 17.2014), "RNO": (39.5042, -119.7757, 39.5073, -119.7727),
    "ANC": (61.1723, -149.9901, 61.179, -149.9767), "OMA": (41.2972, -95.8997, 41.3017, -95.8976),
}

# Probed 2026-11-28 and left out, too little on floors in OSM (named shops or amenities with a
# floor; no unit outlines for Overture to name, no public IMDF): ROC 1, TLH 0, 30th Street 0,
# Newark Penn 0, Hoboken 6, Secaucus 3, Baltimore Penn 2, MiamiCentral 0, American Dream 12,
# Garden State Plaza 4, Sawgrass Mills 1, Lenox Square 4, Mall at Millenia 1, Short Hills 0,
# Burlington 8 (all on one floor), Natick 1, Yankee Stadium 0, Citi Field 0, Lincoln Financial
# Field 0, Hard Rock Stadium 0, Kaseya Center 0, Mercedes-Benz Stadium 0, and hospitals (NYU
# Langone 6, Mount Sinai 4, NYP Columbia 0, Bellevue 0, Mass General 4, Brigham 0, HUP 1, CHOP 1,
# Jefferson 0, Jackson Memorial 0, UHealth Miami 0).

# Malls where OpenStreetMap has stores tagged with their floor. A mall with a `shop=mall` outline
# draws our plan (its floors and stores); without one, these still give the directory its floors.
MALLS = {
    # Batch 30.
    "Pinecrest Village Plaza": (25.65328, -80.32959, 25.65419, -80.32840),
    "San Gabriel Promenade": (34.10360, -118.08776, 34.10480, -118.08645),
    "Calle Real Center": (34.44067, -119.82476, 34.44097, -119.82347),
    "Alhambra Courtyard": (34.09677, -118.12434, 34.09884, -118.12168),
    "President Square": (34.12424, -118.05941, 34.12519, -118.05883),
    "Westminster Colony Plaza": (33.74504, -117.96542, 33.74566, -117.96369),
    "University Commerce Center": (39.05778, -77.44661, 39.05834, -77.44573),
    "Creekside Village Calabasas": (34.14402, -118.70123, 34.14550, -118.69823),
    "Calvert Village Marketplace": (38.54441, -76.59204, 38.54585, -76.58958),
    # Batch 28.
    "Cigar Factory": (32.79697, -79.93534, 32.79839, -79.93415),
    "Downtown Crown": (39.11357, -77.20878, 39.11608, -77.20326),
    "Royal Plaza": (34.26378, -118.52324, 34.26436, -118.52271),
    "Pilgrim Shopping Plaza": (40.83305, -74.22701, 40.83688, -74.22352),
    "Granite Hill Shoppes": (43.06983, -71.45046, 43.07125, -71.44836),
    # Batch 27.
    "Ruffin Village": (32.83052, -117.12873, 32.83128, -117.12682),
    "Flagler Park Plaza": (25.76981, -80.33273, 25.77332, -80.32839),
    # Batch 26.
    "Boulevard Shops": (34.24557, -118.53713, 34.24694, -118.53627),
    "Shoppes at Questover": (38.67477, -90.46535, 38.67623, -90.46309),
    "Stratham Plaza": (43.00957, -70.91830, 43.01093, -70.91636),
    "The Marketplace": (37.38417, -121.92874, 37.38577, -121.92691),
    "Magnolia Shopping Center": (34.43501, -119.80440, 34.43705, -119.80255),
    "Turnpike Shopping Center": (34.43620, -119.79211, 34.43856, -119.78958),
    "Prince Frederick Shopping Center": (38.53598, -76.58670, 38.53683, -76.58535),
    "Emory Walk Shopping Center": (33.78956, -84.30797, 33.79007, -84.30701),
    # Batch 25.
    "The Arbors": (33.61733, -117.70673, 33.62193, -117.70160),
    "The Orchard": (33.61559, -117.70423, 33.61977, -117.69967),
    "Lake Forest Marketplace": (33.61625, -117.70779, 33.61892, -117.70518),
    "Seabrook Commons": (42.89198, -70.87050, 42.89595, -70.86440),
    "City Square Center": (37.45464, -121.91231, 37.45787, -121.90948),
    # Batch 24.
    "The Village at Meridian": (43.61966, -116.35432, 43.62645, -116.34699),
    "The Palms at Town & Country": (25.68644, -80.38867, 25.69182, -80.38219),
    "Wolfchase Galleria": (35.19866, -89.78975, 35.20345, -89.78638),
    "Brambleton Town Center": (38.98219, -77.53968, 38.98674, -77.53410),
    "The Crossroads Carmel": (36.53591, -121.91191, 36.53901, -121.90722),
    "Camino Real Marketplace": (34.42671, -119.87755, 34.43001, -119.86987),
    "Villa Park Town Center": (33.81411, -117.82276, 33.81590, -117.81987),
    "Milpitas Square": (37.42038, -121.91912, 37.42416, -121.91554),
    "Danville Town & Country": (37.81138, -121.99886, 37.81542, -121.99546),
    "Meadows on the Parkway": (39.99706, -105.23628, 39.99991, -105.23205),
    "Lake Washington Square": (28.14495, -80.67170, 28.14667, -80.66873),
    "The Outlets at Orange": (33.77952, -117.89616, 33.78594, -117.8891),
    "Carlsbad Premium Outlets": (33.12399, -117.32335, 33.12885, -117.31895),
    "West Village Dallas": (32.80761, -96.79824, 32.80907, -96.7965),
    "Platform Culver City": (34.02612, -118.38939, 34.02765, -118.38683),
    "The Outlet Collection Seattle": (47.29741, -122.249, 47.30096, -122.24282),
    "The Avenues Jacksonville": (30.18191, -81.55537, 30.18702, -81.553),
    "Vancouver Mall": (45.65712, -122.58692, 45.65941, -122.58046),
    "Trolley Square": (40.75648, -111.87376, 40.75831, -111.87131),
    "Pearl Highlands Center": (21.39564, -157.979, 21.39773, -157.97468),
    "Pier 57": (47.60587, -122.34236, 47.60626, -122.3406),
    "Carousel Mall": (45.99322, -123.92678, 45.99373, -123.92606),
    "Jungle Jim's International Market": (39.33476, -84.52596, 39.33671, -84.52286),
    "Main Street Promenade": (41.77416, -88.15107, 41.7746, -88.14958),
    "The Culver Steps": (34.02409, -118.39385, 34.0249, -118.39281),
    "McCully Shopping Center": (21.28986, -157.83326, 21.29038, -157.83224),
    "934 3rd Avenue": (40.65586, -74.0083, 40.65738, -74.00614),
    "5728 Rosemead Boulevard": (34.10433, -118.07338, 34.10483, -118.0731),
    "711 Fair Oaks Avenue": (34.11707, -118.15107, 34.1177, -118.15052),
    "Shoppes at Dockside": (26.13993, -81.79209, 26.1408, -81.79183),
    "The Wharf G Building": (30.29428, -87.62883, 30.29507, -87.62814),
    "The Wharf L Building": (30.29354, -87.62857, 30.2943, -87.62793),
    "450 Southwest Powerhouse Drive": (44.04533, -121.31541, 44.04599, -121.31494),
    "5th Street Public Market": (44.05326, -123.08966, 44.05427, -123.0882),
    "Lexington Market": (39.29096, -76.62226, 39.29134, -76.62128),
    "The Boulevard Staten Island": (40.56492, -74.11213, 40.56656, -74.10946),
    "Bell Tower Plaza": (33.62035, -117.70237, 33.62144, -117.70161),
    "Powers Ferry Center": (33.90581, -84.46611, 33.90723, -84.46496),
    "Murrayhill Marketplace": (45.44173, -122.82898, 45.44233, -122.82815),
    "The Bloc": (34.04676, -118.25988, 34.0485, -118.25795),
    "Fremont Town Center": (37.48965, -121.9269, 37.49048, -121.9263),
    "4820 University Drive": (34.73776, -86.65365, 34.73851, -86.65305),
    "South Shore Commons": (40.5271, -74.23311, 40.52747, -74.23209),
    "900 Hylan Boulevard": (40.59797, -74.07268, 40.59829, -74.07211),
    "5850 Eubank": (35.14621, -106.52723, 35.14744, -106.52577),
    "Broadway Alley Building": (47.62049, -122.32154, 47.62066, -122.32104),
    "660 9th Street North": (26.15477, -81.79635, 26.1552, -81.79615),
    "Stow Country Plaza": (42.43319, -71.48808, 42.43353, -71.48753),
    "Cedar Hills Crossing": (45.49994, -122.81004, 45.50076, -122.80826),
    "Village Square at Cross Keys": (39.35482, -76.64715, 39.35621, -76.64513),
    "Foothill Village": (40.73881, -111.82769, 40.74103, -111.82677),
    "301 West Valley Boulevard": (34.07965, -118.10449, 34.08029, -118.10381),
    "227 West Valley Boulevard": (34.07973, -118.10311, 34.08028, -118.1022),
    "Lion Plaza": (37.32169, -121.82401, 37.32236, -121.82341),
    "Timonium Crossing": (39.4394, -76.62732, 39.44026, -76.62629),
    "Carmel Country Plaza": (32.95337, -117.23022, 32.95464, -117.22994),
    "Mira Mesa Commercial Center": (32.91645, -117.12644, 32.91664, -117.12541),
    "Mira Mesa Square": (32.919, -117.12147, 32.91923, -117.12077),
    "Berkeley Square Plano": (33.02733, -96.78923, 33.02757, -96.7883),
    "Liberty Plaza Naples": (26.20658, -81.80141, 26.20679, -81.80064),
    "Tottenville Square": (40.51577, -74.23476, 40.51707, -74.23378),
    "Hylan Shopping Center": (40.59684, -74.08462, 40.59759, -74.08389),
    "Liberty Square Westminster": (33.74437, -117.95618, 33.74474, -117.95579),
    "Marina Center": (33.98593, -118.44374, 33.9865, -118.44294),
    "South Bay Place": (33.87329, -118.35453, 33.8747, -118.35282),
    "King Plaza": (47.53824, -122.28328, 47.5388, -122.28205),
    "The Mercado Rancho Bernardo": (33.02343, -117.07628, 33.02442, -117.07503),
    "The Plaza Rancho Bernardo": (33.01674, -117.07423, 33.01787, -117.07341),
    "Franklin Galleria": (43.19727, -70.87395, 43.19767, -70.87337),
    "50th and France": (44.91194, -93.3307, 44.91244, -93.33032),
    "908 Main": (39.97893, -105.13202, 39.97906, -105.13156),
    "Wintergreen Plaza": (39.07427, -77.13911, 39.07534, -77.13808),
    "UB Commons": (43.00148, -78.78564, 43.00228, -78.78416),
    "George Town Plaza": (34.04137, -118.45979, 34.04211, -118.45905),
    "Dairy Block": (39.75284, -104.99744, 39.7536, -104.99647),
    # Newport Mall: a whole box since batch 17, as its north end is in a second cell.
    "Newport Centre": (40.72489, -74.03893, 40.72908, -74.03627),
    "Woodbridge Center": (40.55554, -74.3012, 40.55768, -74.29659),
    "Cielo Vista Mall": (31.77377, -106.38159, 31.77721, -106.37723),
    "Milwaukee Public Market": (43.03509, -87.90858, 43.03542, -87.90761),
    "Shops at Canal Place": (29.95064, -90.06587, 29.95214, -90.06411),
    "Little Tokyo Galleria": (34.04444, -118.23951, 34.04566, -118.23823),
    "Far East Plaza": (34.06111, -118.24004, 34.0617, -118.23896),
    "Pier 39": (37.80842, -122.41139, 37.81143, -122.40897),
    "Mockingbird Commons": (32.83662, -96.75509, 32.83826, -96.75306),
    "Pioneer Place": (45.51715, -122.67821, 45.51874, -122.67565),
    "Atlantic Times Square": (34.0669, -118.13421, 34.06969, -118.13319),
    "Manono Street Marketplace": (19.71268, -155.07002, 19.71321, -155.06873),
    "The Shops at Charleston Place": (32.78062, -79.93349, 32.78239, -79.93163),
    "Cordova Mall": (30.47375, -87.20963, 30.47768, -87.20543),
    "Northlake Mall Charlotte": (35.3508, -80.85413, 35.35347, -80.84827),
    "The Pavilion Bainbridge Island": (47.62695, -122.52209, 47.62754, -122.52114),
    "Madison Public Market": (43.09294, -89.36231, 43.09369, -89.36125),
    "Santa Monica Plaza": (34.04815, -118.44356, 34.04863, -118.44263),
    "The Greenery Mall": (25.68689, -80.32091, 25.68808, -80.31966),
    "Throggs Neck Shopping Center": (40.8225, -73.8388, 40.82463, -73.8365),
    "Port Angeles Wharf": (48.12051, -123.43088, 48.12126, -123.43005),
    "Solaris Vail": (39.64206, -106.37638, 39.64295, -106.37479),
    "9th & Front Shopping Platz": (47.59586, -120.66129, 47.59625, -120.66072),
    "Del Mar Highlands Town Center": (32.94942, -117.23391, 32.95255, -117.23193),
    "Sunset Collection": (34.09347, -118.37824, 34.09403, -118.37752),
    "Sunset Plaza Silver Lake": (34.09508, -118.28364, 34.09569, -118.28267),
    "Whalers Village": (20.92086, -156.6959, 20.92196, -156.69365),
    "La Encantada": (32.32436, -110.93085, 32.32562, -110.9288),
    "Provo Towne Centre": (40.21611, -111.66414, 40.21805, -111.66234),
    "Manoa Marketplace": (21.30716, -157.81173, 21.3101, -157.80918),
    "Witch City Mall": (42.52174, -70.89396, 42.52274, -70.89233),
    "Glenbrook Square": (41.11382, -85.14073, 41.11693, -85.13745),
    "Tyrone Square Mall": (27.79137, -82.73641, 27.79535, -82.72959),
    "Ocean County Mall": (39.97887, -74.18029, 39.98254, -74.17653),
    "Hilldale": (43.07142, -89.45406, 43.07441, -89.45235),
    "North Market": (39.97154, -83.00452, 39.97225, -83.00414),
    "Windward Mall": (21.41868, -157.80649, 21.42081, -157.80382),
    "NewPark Mall": (37.52515, -122.00414, 37.52768, -121.99996),
    "The Shops at Wailea": (20.68554, -156.44135, 20.68894, -156.43925),
    "Parkway Place Mall": (34.7057, -86.58877, 34.70887, -86.58579),
    "Fifth + Broadway": (36.16025, -86.78005, 36.1617, -86.77872),
    "Edgewater Public Market": (39.74892, -105.05776, 39.74945, -105.05677),
    "Thornes Marketplace": (42.31785, -72.63109, 42.31851, -72.63039),
    "Town Square Mall Breckenridge": (39.48228, -106.04602, 39.4828, -106.04555),
    "La Cima Mall": (39.47658, -106.04484, 39.47757, -106.04419),
    "Sundial St. Pete": (27.77367, -82.63539, 27.77422, -82.63416),
    "Outlets at Castle Rock": (39.41232, -104.87705, 39.41863, -104.87042),
    "Tanger Kansas City at Legends": (39.12504, -94.82873, 39.12795, -94.82201),
    "Design Center Santa Fe": (35.68375, -105.94439, 35.68423, -105.9433),
    "Salem Center North": (44.94304, -123.03692, 44.94418, -123.0353),
    "Salem Center South": (44.94212, -123.03746, 44.94296, -123.03583),
    "The Paseo": (34.14458, -118.14586, 34.14575, -118.14154),
    "Deerbrook Mall": (30.00709, -95.2719, 30.01167, -95.26879),
    "Eagle Rock Plaza": (34.14062, -118.22649, 34.14153, -118.22364),
    "Mercado Central": (44.94794, -93.25314, 44.94826, -93.25266),
    "The Avenue Milwaukee": (43.03752, -87.91618, 43.03874, -87.91103),
    "Mizner Park": (26.35249, -80.08629, 26.35596, -80.08389),
    "Reed Opera House": (44.94085, -123.03925, 44.94117, -123.03853),
    "Gateway Mall": (44.06965, -123.04769, 44.07705, -123.04225),
    "Ballston Quarter": (38.87824, -77.11176, 38.87977, -77.10939),
    "Tawa Gateway": (34.07726, -118.10239, 34.07905, -118.10026),
    "Metreon": (37.78359, -122.40401, 37.78498, -122.40225),
    "Town Center at Lake Forest Park": (47.75219, -122.28088, 47.75655, -122.27699),
    "Weller Court": (34.0496, -118.24262, 34.05065, -118.24196),
    "Sawtelle Place": (34.03879, -118.44209, 34.03955, -118.44126),
    "The Outlet Collection at Riverwalk": (29.94302, -90.06324, 29.94837, -90.06172),
    "Asian Garden Mall": (33.74121, -117.96894, 33.74469, -117.96814),
    "Governor's Square": (30.43383, -84.25758, 30.43907, -84.24979),
    "Promenade Temecula": (33.52364, -117.15650, 33.52608, -117.15243),
    "Westfield Meriden": (41.54958, -72.81052, 41.55218, -72.80516),
    "Belden Village Mall": (40.85618, -81.43043, 40.85797, -81.42464),
    "South Hill Mall": (47.15598, -122.30149, 47.16058, -122.29423),
    "Santa Rosa Plaza": (38.43731, -122.71773, 38.44107, -122.71508),
    "Wilton Mall": (43.1009, -73.7411, 43.10407, -73.73537),
    "Kentucky Oaks Mall": (37.07752, -88.6916, 37.08069, -88.68566),
    "Northlake Mall": (33.84851, -84.25672, 33.85145, -84.25309),
    "Arbor Place": (33.72717, -84.74751, 33.72868, -84.74387),
    "Rimrock Mall": (45.76377, -108.58121, 45.76731, -108.5773),
    "Valdosta Mall": (30.84171, -83.32235, 30.84559, -83.3189),
    "Arnot Mall": (42.15871, -76.87634, 42.16123, -76.86933),
    "Sugarloaf Mills": (33.979, -84.08475, 33.98255, -84.0769),
    "City Center Bishop Ranch": (37.76229, -121.9606, 37.76426, -121.95809),
    "River Park Square": (47.65917, -117.42485, 47.66001, -117.42216),
    "Hamilton Place Mall": (35.03236, -85.16035, 35.03675, -85.15707),
    "East Towne Mall": (43.12302, -89.30776, 43.12741, -89.3029),
    "West Town Mall": (35.92216, -84.04028, 35.92744, -84.03498),
    "Mall of Georgia": (34.0622, -83.9872, 34.0669, -83.981),
    "Haywood Mall": (34.8479, -82.3352, 34.8516, -82.3303),
    "The Streets at Southpoint": (35.901, -78.949, 35.9074, -78.9372),
    "Hanes Mall": (36.0664, -80.3025, 36.0724, -80.2985),
    "Four Seasons Town Centre": (36.0385, -79.8401, 36.0409, -79.8356),
    "Summit Mall": (41.132, -81.6205, 41.1356, -81.6153),
    "Southland Center": (42.1992, -83.2568, 42.2014, -83.2521),
    "Shops at South Town": (40.5602, -111.8973, 40.564, -111.8928),
    "The Gateway Mall": (40.765, -111.9052, 40.7705, -111.9025),
    "Superstition Springs Center": (33.3886, -111.6919, 33.3925, -111.6874),
    "Arrowhead Towne Center": (33.6409, -112.2286, 33.6434, -112.2219),
    "Tucson Mall": (32.2877, -110.9777, 32.2906, -110.9707),
    "Northridge Fashion Center": (34.2374, -118.5574, 34.2405, -118.555),
    "The Mall at Robinson": (40.4523, -80.1591, 40.4571, -80.1558),
    "Briarwood Mall": (42.2391, -83.7488, 42.2416, -83.7446),
    "Oakland Mall": (42.5359, -83.1143, 42.5397, -83.1076),
    "Fox Valley Mall": (41.7564, -88.2156, 41.7594, -88.2108),
    "Hawthorn Mall": (42.2416, -87.953, 42.2446, -87.9483),
    "Valley River Center": (44.0662, -123.109, 44.0699, -123.1037),
    "Maplewood Mall": (45.029, -93.0243, 45.0337, -93.0204),
    "La Place at Beachwood Place": (41.5, -81.4974, 41.501, -81.4955),
    "Tacoma Mall": (47.2148, -122.4726, 47.2171, -122.4651),
    "Ridgedale Center": (44.9663, -93.4399, 44.97, -93.4344),
    "North Point Mall": (34.0464, -84.2974, 34.0503, -84.2917),
    "Barton Creek Square Mall": (30.2557, -97.8093, 30.2596, -97.8044),
    "Freehold Raceway Mall": (40.2507, -74.3022, 40.2559, -74.2983),
    "Dulles Town Center": (39.0301, -77.4266, 39.0343, -77.4205),
    "Park Meadows Retail Resort": (39.5609, -104.8784, 39.5641, -104.8744),
    "Destiny USA": (43.0663, -76.1751, 43.0723, -76.1703),
    "Cherry Hill Mall": (39.9399, -75.0282, 39.9449, -75.0221),
    "Eastview Mall": (43.027, -77.4486, 43.0315, -77.4411),
    "Southdale Center": (44.8791, -93.3275, 44.8825, -93.323),
    "Glendale Galleria": (34.1424, -118.2599, 34.147, -118.255),
    "Kings Plaza Shopping Center": (40.6088, -73.9221, 40.6115, -73.9183),
    "Natick Mall": (42.3001, -71.3863, 42.3038, -71.382),
    "Burlington Mall": (42.4804, -71.2157, 42.4847, -71.2113),
    "Oakbrook Center": (41.8468, -87.9575, 41.8544, -87.9482),
    "Westfield Garden State Plaza": (40.9149, -74.0782, 40.9203, -74.0741),
    "The Galleria": (29.7355, -95.4668, 29.7404, -95.4609),
    "Lenox Square": (33.8447, -84.3646, 33.8487, -84.3605),
    "Woodfield Mall": (42.0436, -88.0414, 42.0495, -88.032),
    "American Dream": (40.8053, -74.0723, 40.8118, -74.0639),
    "City Point": (40.69009, -73.98339, 40.69168, -73.98242),
    "Queens Place": (40.73515, -73.87519, 40.73633, -73.87328),
    "Staten Island Mall": (40.57937, -74.16763, 40.58438, -74.16329),
    "Dolphin Mall": (25.7845, -80.3850, 25.7912, -80.3765), "Dadeland Mall": (25.6878, -80.3160, 25.6936, -80.3092),
    "Brickell City Centre": (25.7660, -80.1953, 25.7689, -80.1920), "International Plaza": (27.9622, -82.5238, 27.9672, -82.5177),
    "Altamonte Mall": (28.6626, -81.3823, 28.6700, -81.3737), "Aventura Mall": (25.9527, -80.1478, 25.9615, -80.1378),
    # The two largest US malls with their stores mapped on floors in OSM (2026-11-23 audit).
    "Mall of America": (44.8520, -93.2465, 44.8580, -93.2380), "King of Prussia": (40.0850, -75.3975, 40.0910, -75.3865),
    # More large US malls with 40+ stores mapped on their floors and a `shop=mall` outline (probed
    # 2026-11-23). Boxes: the outline plus ~150 m.
    "South Coast Plaza": (33.6862, -117.896, 33.696, -117.8839),
    "Tysons Corner Center": (38.914, -77.2264, 38.9202, -77.2162),
    "Del Amo Fashion Center": (33.8262, -118.353, 33.836, -118.3453),
    "Ala Moana Center": (21.2878, -157.8492, 21.2952, -157.8384),
    "Fashion Show": (36.1243, -115.1768, 36.1302, -115.1663),
    "NorthPark Center": (32.8652, -96.7774, 32.8718, -96.7695),
    "Westfield Valley Fair": (37.3226, -121.9505, 37.328, -121.9403),
    "Westfield Century City": (34.0552, -118.4229, 34.0624, -118.4151),
    "Prudential Center": (42.3442, -71.0852, 42.35, -71.0742),
    "Fashion Centre at Pentagon City": (38.8601, -77.0636, 38.8667, -77.0574),
    "Somerset Collection": (42.5577, -83.1884, 42.565, -83.1798),
    "Bellevue Square": (47.6125, -122.2075, 47.6188, -122.1997),
    # The largest and busiest US malls with their stores mapped on floors in OSM (20+ named stores
    # with a floor inside a `shop=mall` outline), probed 2026-11-24 (branch indoor/more-venues).
    # The last seven are regional malls with 90+ such stores in OSM (picked by size, not from any
    # other map's data).
    # Boxes: the outline plus ~150 m.
    "Westfield Southcenter": (47.4562, -122.2633, 47.4616, -122.2536),
    "Gurnee Mills": (42.3843, -87.9638, 42.3942, -87.9514),
    "The Shops at Santa Anita": (34.1317, -118.0546, 34.1382, -118.0465),
    "Easton Town Center": (40.0468, -82.9205, 40.0589, -82.9014),
    "Westfield Galleria at Roseville": (38.7702, -121.2733, 38.7776, -121.2658),
    "Fashion Outlets of Chicago": (41.9725, -87.8703, 41.9778, -87.8638),
    "Twelve Oaks Mall": (42.4888, -83.4745, 42.4953, -83.4648),
    "The Mall at Green Hills": (36.1049, -86.8208, 36.1093, -86.812),
    "Chandler Fashion Center": (33.2985, -111.903, 33.3049, -111.8944),
    "Perimeter Mall": (33.92, -84.3451, 33.9269, -84.3375),
    "Memorial City Mall": (29.7782, -95.5447, 29.7843, -95.5351),
    "Mayfair": (43.0604, -88.0477, 43.0673, -88.041),
    "Jordan Creek Town Center": (41.5671, -93.8085, 41.5721, -93.8007),
    "Washington Square": (45.447, -122.7838, 45.453, -122.7772),
    "Galleria Dallas": (32.927, -96.8219, 32.9334, -96.8173),
    "Montclair Place": (34.0841, -117.6981, 34.0895, -117.6893),
    "Clackamas Town Center": (45.432, -122.5809, 45.4396, -122.5658),
    "Rosedale Center": (45.0103, -93.1767, 45.0157, -93.1676),
    "Eastridge": (37.3216, -121.8178, 37.3287, -121.81),
    "Springfield Town Center": (38.7719, -77.1776, 38.7772, -77.1713),
    "The Mall in Columbia": (39.2131, -76.8641, 39.2185, -76.8576),
    "Short Pump Town Center": (37.6532, -77.6246, 37.659, -77.6142),
    "City Creek Center": (40.766, -111.8956, 40.7706, -111.8866),
    "Arden Fair": (38.5985, -121.432, 38.6046, -121.4229),
    "Ross Park Mall": (40.5393, -80.0113, 40.5469, -80.0037),
    "Stonestown Galleria": (37.7257, -122.4797, 37.7303, -122.4747),
    "Hillsdale Shopping Center": (37.5347, -122.3033, 37.5398, -122.2974),
    "Danbury Fair": (41.3746, -73.4878, 41.3842, -73.4733),
    "Fashion Island": (33.6114, -117.8801, 33.6205, -117.8709),
    "Westfield Plaza Bonita": (32.6524, -117.0686, 32.6598, -117.063),
    "San Francisco Ferry Building": (37.7933, -122.3961, 37.7978, -122.3908),
    "Westfield Oakridge": (37.2497, -121.8677, 37.2553, -121.858),
    "Westfield Culver City": (33.9825, -118.3971, 33.9887, -118.3893),
    "Crabtree Valley Mall": (35.8372, -78.6842, 35.8437, -78.6758),
    "Willow Grove Park": (40.1374, -75.1275, 40.143, -75.1194),
    "Scottsdale Fashion Square": (33.4988, -111.9363, 33.5073, -111.9246),
    "CambridgeSide": (42.3657, -71.0795, 42.3706, -71.073),
    "Beverly Center": (34.0722, -118.3809, 34.0777, -118.375),
    "International Market Place": (21.276, -157.8287, 21.2807, -157.8236),
    "Santa Monica Place": (34.0114, -118.4969, 34.0159, -118.4906),
    "The Forum Shops at Caesars": (36.1167, -115.1805, 36.1212, -115.1711),
    "Providence Place": (41.8245, -71.4196, 41.8306, -71.4135),
    "Walden Galleria": (42.9102, -78.7658, 42.9174, -78.7583),
    "The Shops at Crystals": (36.1055, -115.1774, 36.11, -115.1716),
    "CoolSprings Galleria": (35.9536, -86.8175, 35.961, -86.8105),
    "Flatiron Crossing": (39.9306, -105.1378, 39.9357, -105.1298),
    "Royal Hawaiian Center": (21.2757, -157.8318, 21.2812, -157.826),
    "Coronado Center": (35.1045, -106.5775, 35.1098, -106.5682),
    "Woodland Hills Mall": (36.0596, -95.8879, 36.067, -95.8758),
    "Park City Center": (40.0637, -76.3439, 40.0706, -76.3341),
    "The Mall at Fairfield Commons": (39.7639, -84.0602, 39.7707, -84.053),
    "Boise Towne Square": (43.6057, -116.2825, 43.6117, -116.2737),
    "Pheasant Lane Mall": (42.6986, -71.4397, 42.704, -71.4342),
    "Dayton Mall": (39.631, -84.226, 39.637, -84.2151),
    # Malls outside the US with 60+ named stores on floors, probed 2026-12-24 (#144). Boxes: the outline.
    "Forum des Halles": (48.8611, 2.3444, 48.8630, 2.3483), "Les 4 Temps": (48.8894, 2.2345, 48.8938, 2.2412),
    "Metropolis at Metrotown": (49.2245, -123.0033, 49.2283, -122.9952), "CF Pacific Centre": (49.2815, -123.1205, 49.2851, -123.1152),
    "The Trafford Centre": (53.4630, -2.3525, 53.4675, -2.3444), "Bullring": (52.4764, -1.8966, 52.4785, -1.8919),
    # The next largest by named places on floors, from a count of the whole world on 2026-12-24 (#148).
    "CF Toronto Eaton Centre": (43.6522, -79.3822, 43.6561, -79.3795), "Square One": (43.5912, -79.6450, 43.5950, -79.6390),
    "CF Sherway Gardens": (43.6095, -79.5600, 43.6130, -79.5545), "Westfield Stratford City": (51.5420, -0.0110, 51.5455, -0.0040),
    "Meadowhall": (53.4125, -1.4160, 53.4155, -1.4090), "Centro Colombo": (38.7530, -9.1910, 38.7560, -9.1865),
    "Part-Dieu": (45.7600, 4.8530, 45.7625, 4.8585), "Galeria Krakowska": (50.0655, 19.9440, 50.0685, 19.9475),
    "Złote Tarasy": (52.2290, 21.0005, 52.2312, 21.0045), "NorteShopping": (41.1795, -8.6570, 41.1825, -8.6520),
    # The next, 150 to 840 named places each (#150). Boxes: the outline.
    "SM Mall of Asia": (14.5330, 120.9797, 14.5373, 120.9842), "SM City Clark": (15.1664, 120.5776, 15.1707, 120.5829),
    "Jockey Plaza": (-12.0877, -76.9784, -12.0844, -76.9741), "SM City Baguio": (16.4078, 120.5984, 16.4101, 120.5999),
    "Westfield Belconnen": (-35.2395, 149.0630, -35.2373, 149.0672), "Paradise Center": (42.6570, 23.3131, 42.6588, 23.3162),
    "Shopping Barra": (-13.0078, -38.5255, -13.0056, -38.5236), "Yas Mall": (24.4852, 54.6053, 24.4919, 54.6126),
    "Silesia City Center": (50.2690, 19.0014, 50.2724, 19.0090), "Karrinyup": (-31.8783, 115.7753, -31.8753, 115.7820),
    "Westfield London": (51.5050, -0.2243, 51.5100, -0.2183), "Sambil Margarita": (10.9942, -63.8146, 10.9997, -63.8096),
    "Bramalea City Centre": (43.7140, -79.7249, 43.7172, -79.7203), "Sunway Carnival Mall": (5.3977, 100.3975, 5.4007, 100.3990),
    "Bluewater": (51.4365, 0.2673, 51.4410, 0.2752), "Parkway Parade": (1.3005, 103.9043, 1.3023, 103.9062),
    "Westfield Mall of the Netherlands": (52.0867, 4.3808, 52.0912, 4.3875), "Aeon Mall Kyoto Katsuragawa": (34.9614, 135.7059, 34.9660, 135.7100),
    "Riviera Gdynia": (54.5021, 18.5304, 54.5068, 18.5335), "Westfield Mall of Scandinavia": (59.3690, 18.0004, 59.3719, 18.0066),
    "AFI Cotroceni": (44.4288, 26.0498, 44.4319, 26.0542), "Vaughan Mills": (43.8241, -79.5437, 43.8269, -79.5330),
    "Galeria Katowicka": (50.2582, 19.0156, 50.2595, 19.0182), "Westfield North Lakes": (-27.2447, 153.0126, -27.2395, 153.0202),
    "Oshawa Centre": (43.8874, -78.8815, 43.8925, -78.8776), "Galeria Bałtycka": (54.3818, 18.5991, 54.3834, 18.6026),
    "Ülemiste keskus": (59.4203, 24.7919, 59.4229, 24.7967), "SM Megamall": (14.5821, 121.0550, 14.5870, 121.0579),
    "Băneasa Shopping City": (44.5054, 26.0884, 44.5087, 26.0909), "Aupark": (48.1321, 17.1056, 48.1345, 17.1108),
    "Upper Canada Mall": (44.0550, -79.4879, 44.0576, -79.4834), "Scarborough Town Centre": (43.7746, -79.2602, 43.7776, -79.2551),
    "Plus City": (48.2418, 14.2340, 48.2451, 14.2381), "Robina Town Centre": (-28.0793, 153.3831, -28.0756, 153.3878),
    "Sylvia Park": (-36.9192, 174.8395, -36.9127, 174.8429), "CF Limeridge": (43.2157, -79.8628, 43.2196, -79.8596),
    "Galeria Północna": (52.3162, 20.9649, 52.3187, 20.9689), "Bonarka City Center": (50.0268, 19.9485, 50.0291, 19.9539),
    "Cap 3000": (43.6567, 7.1955, 43.6602, 7.1992), "Derbion": (52.9180, -1.4754, 52.9209, -1.4709),
    "Westfield Warringah Mall": (-33.7700, 151.2632, -33.7653, 151.2692), "CF Fairview Pointe-Claire": (45.4624, -73.8338, 45.4654, -73.8291),
    # The flagship malls still missing, 14 to 214 named stores on floors each (#158). Boxes: the outline.
    "The Mall at Millenia": (28.4834, -81.4339, 28.4877, -81.4293), "Kahala Mall": (21.2744, -157.7881, 21.2786, -157.7847),
    "Pearlridge Center": (21.3846, -157.9432, 21.3862, -157.94), "Meadows Mall": (36.1709, -115.199, 36.1736, -115.1942),
    "SouthPark Mall": (41.3069, -81.8231, 41.31, -81.8176), "Yorktown Center": (41.8358, -88.0114, 41.8438, -88.0009),
    "Fairlane Town Center": (42.3154, -83.2242, 42.3184, -83.2217),
    "Pacific Place": (47.6122, -122.3362, 47.6135, -122.3344), "Palisades Center": (41.0957, -73.9601, 41.0993, -73.9526),
    "Menlo Park Mall": (40.5452, -74.3373, 40.5503, -74.3342), "Cumberland Mall": (33.8788, -84.4703, 33.8816, -84.4664),
    "Tysons Galleria": (38.9231, -77.2257, 38.9252, -77.2238), "Yorkdale Shopping Centre": (43.7238, -79.4558, 43.7274, -79.4486),
    "Rideau Centre": (45.424, -75.6932, 45.4266, -75.6893), "CF Richmond Centre": (49.165, -123.1396, 49.1695, -123.1369),
    "Chinook Centre": (50.9947, -114.0756, 51.0012, -114.0721), "Centre Eaton de Montréal": (45.5021, -73.5726, 45.504, -73.5699),
    "CF Polo Park": (49.882, -97.2008, 49.8857, -97.1972), "The Amazing Brentwood": (49.2664, -123.0031, 49.2698, -122.9976),
    "The Dubai Mall": (25.1942, 55.2745, 25.1998, 55.2826), "Mall of the Emirates": (25.1159, 55.1967, 25.12, 55.2044),
    "Siam Paragon": (13.7456, 100.5339, 13.748, 100.536), "Terminal 21": (13.7372, 100.5599, 13.7387, 100.5609),
    "Funan": (1.2908, 103.8492, 1.292, 103.8508), "Raffles City": (1.293, 103.8524, 1.2948, 103.8543),
    "Jewel Changi Airport": (1.3594, 103.9887, 1.361, 103.9907), "VivoCity": (1.2631, 103.8205, 1.2656, 103.8237),
    "The Shoppes at Marina Bay Sands": (1.2818, 103.8571, 1.2863, 103.8607), "Harbour City": (22.2941, 114.1646, 22.2999, 114.1695),
    "Melbourne Central": (-37.8119, 144.9615, -37.8097, 144.964), "Emporium Melbourne": (-37.8131, 144.963, -37.8118, 144.9647),
    "QV Melbourne": (-37.8115, 144.9643, -37.8099, 144.9671), "Chadstone Shopping Centre": (-37.8892, 145.0784, -37.8836, 145.0867),
    "Westfield Chermside": (-27.3862, 153.0298, -27.3798, 153.0347), "Westfield Parramatta": (-33.819, 150.9992, -33.8164, 151.0036),
    "Parque Arauco": (-33.4039, -70.5806, -33.4004, -70.5743), "Costanera Center": (-33.4191, -70.6081, -33.4169, -70.6054),
    "Westfield Hamburg-Überseequartier": (53.5386, 9.9964, 53.5415, 10.0014), "Europa Passage": (53.5508, 9.9947, 53.5522, 9.9976),
    "Mall of Berlin": (52.5098, 13.3788, 52.5114, 13.3839), "Alexa": (52.5179, 13.4141, 52.5202, 13.4175),
    "MyZeil": (50.1142, 8.6805, 50.1156, 8.6822), "Höfe am Brühl": (51.3431, 12.3724, 51.344, 12.3769),
    "Westfield Centro": (51.4887, 6.8751, 51.4921, 6.8828), "Riem Arcaden": (48.1316, 11.689, 48.133, 11.6936),
    "pep Neuperlach": (48.0994, 11.6428, 48.1025, 11.6461), "Olympia-Einkaufszentrum": (48.1823, 11.5313, 48.1843, 11.5369),
    "Westfield Donau Zentrum": (48.241, 16.4324, 48.2437, 16.4398), "Westfield Shopping City Süd": (48.1067, 16.3161, 48.1124, 16.3201),
    "Glatt": (47.4077, 8.5942, 47.409, 8.597), "Sihlcity": (47.3568, 8.5224, 47.3582, 8.524), "Hoog Catharijne": (52.0888, 5.1101, 52.0924, 5.1158),
    "Créteil Soleil": (48.7777, 2.455, 48.7821, 2.4572), "Westfield Vélizy 2": (48.7791, 2.2186, 48.7832, 2.2221),
    "Euralille": (50.6362, 3.0718, 50.6385, 3.077), "Centro Vasco da Gama": (38.7668, -9.0977, 38.7685, -9.096),
    "MAR Shopping Matosinhos": (41.2076, -8.6885, 41.2101, -8.6859), "Diagonal Mar": (41.4084, 2.2146, 41.411, 2.2185),
    "La Vaguada": (40.4789, -3.7088, 40.481, -3.7048), "Westfield Arkadia": (52.2557, 20.9822, 52.2587, 20.9868),
    "Manufaktura": (51.778, 19.441, 51.78, 19.4469), "Posnania": (52.3946, 16.9534, 52.3984, 16.9589),
    "Westfield Wroclavia": (51.0953, 17.033, 51.0975, 17.0367), "Magnolia Park": (51.1173, 16.9867, 51.1209, 16.9924),
    "Westend": (47.5117, 19.0571, 47.5147, 19.0612), "Arena Mall": (47.4978, 19.0893, 47.499, 19.0944),
    "Eurovea": (48.1395, 17.1199, 48.1408, 17.1271), "Mall of Tripla": (60.1973, 24.9281, 60.1994, 24.9345),
    "Kamppi": (60.1683, 24.9312, 60.1699, 24.9346), "Itis": (60.2097, 25.0785, 60.2137, 25.0857), "Sello": (60.2174, 24.8107, 60.2189, 24.8138),
    "Iso Omena": (60.1595, 24.7358, 60.163, 24.7408), "REDI": (60.186, 24.9773, 60.1879, 24.9813),
    "Viru Keskus": (59.4353, 24.7545, 59.4371, 24.7573), "T1 Mall of Tallinn": (59.4236, 24.7918, 59.4251, 24.7965),
    "Akropole Rīga": (56.9218, 24.1725, 56.9257, 24.1783), "Nordstan": (57.707, 11.9667, 57.7102, 11.9716),
    "Field's": (55.6293, 12.5755, 55.6313, 12.5796), "Manchester Arndale": (53.4822, -2.2436, 53.4848, -2.2388),
    "Metrocentre": (54.955, -1.6739, 54.9593, -1.6643), "Liverpool ONE": (53.4018, -2.9901, 53.4053, -2.9823),
    "Cabot Circus": (51.4571, -2.587, 51.4595, -2.5838), "St David's": (51.478, -3.1774, 51.4821, -3.1733),
    "Buchanan Galleries": (55.8626, -4.2538, 55.8648, -4.2499), "Westgate Oxford": (51.7486, -1.2635, 51.7517, -1.2596),
    "Brent Cross": (51.5752, -0.2261, 51.5777, -0.2214), "Dundrum Town Centre": (53.2858, -6.2437, 53.2883, -6.2403),
}

# Stations outside New York with their halls mapped inside (rooms, shops and services on floors).
# Boxes: the station building plus ~150 m.
STATIONS = {
    "Kansas City Union Station": (39.08439, -94.58662, 39.08615, -94.58442),
    "Portland Union Station": (45.5283, -122.6778, 45.5298, -122.6758),
    "Denver Union Station": (39.7512, -105.003, 39.7553, -104.9975),
    "Washington Union Station": (38.8953, -77.0093, 38.8999, -77.003),
    "Los Angeles Union Station": (34.0538, -118.2386, 34.0584, -118.2331),
    "Ogilvie Transportation Center": (41.8805, -87.6431, 41.8845, -87.6379),
    # Added 2026-11-24 (indoor/more-venues): stations whose outline holds shops or services on floors.
    "Salesforce Transit Center": (37.7863, -122.4004, 37.7919, -122.3933),
    "Chicago Union Station": (41.877, -87.6416, 41.8804, -87.6368),
    "South Station": (42.3479, -71.0585, 42.3536, -71.0525),
    "North Station": (42.3643, -71.0648, 42.3683, -71.0594),
    "Back Bay Station": (42.3458, -71.0777, 42.349, -71.0729),
    # The big stations outside the US with their halls mapped inside, probed 2026-12-24 (#144).
    # Boxes: the station building.
    "Toronto Union Station": (43.6437, -79.3827, 43.6457, -79.3781),
    "King's Cross St Pancras": (51.5292, -0.1286, 51.5340, -0.1225), "Paddington": (51.5158, -0.1791, 51.5188, -0.1759),
    "Waterloo": (51.5000, -0.1156, 51.5039, -0.1111), "Liverpool Street": (51.5175, -0.0827, 51.5197, -0.0803),
    "London Bridge": (51.5023, -0.0873, 51.5059, -0.0814), "Victoria": (51.4941, -0.1461, 51.4971, -0.1415),
    "Gare du Nord": (48.8799, 2.3538, 48.8820, 2.3569), "Gare de l'Est": (48.8762, 2.3580, 48.8776, 2.3609),
    "Gare de Lyon": (48.8434, 2.3711, 48.8453, 2.3767), "Gare Montparnasse": (48.8386, 2.3170, 48.8416, 2.3221),
    "Gare Saint-Lazare": (48.8750, 2.3232, 48.8782, 2.3284),
    "Berlin Hauptbahnhof": (52.5243, 13.3683, 52.5257, 13.3706), "Hamburg Hauptbahnhof": (53.5520, 10.0053, 53.5540, 10.0083),
    "München Hauptbahnhof": (48.1396, 11.5540, 48.1418, 11.5629), "Frankfurt Hauptbahnhof": (50.1052, 8.6603, 50.1081, 8.6645),
    "Leipzig Hauptbahnhof": (51.3437, 12.3791, 51.3472, 12.3848), "Köln Hauptbahnhof": (50.9422, 6.9560, 50.9440, 6.9600),
    "Zürich Hauptbahnhof": (47.3771, 8.5364, 47.3790, 8.5414), "Bern": (46.9477, 7.4355, 46.9492, 7.4404),
    "Basel SBB": (47.5455, 7.5877, 47.5483, 7.5918), "Wien Hauptbahnhof": (48.1840, 16.3750, 48.1861, 16.3806),
    "Roma Termini": (41.8975, 12.5007, 41.9021, 12.5096),
    "Amsterdam Centraal": (52.3774, 4.8979, 52.3807, 4.9033), "Utrecht Centraal": (52.0885, 5.1079, 52.0916, 5.1134),
    "Stockholm Central": (59.3293, 18.0558, 59.3309, 18.0594),
    "Hannover Hauptbahnhof": (52.3755, 9.7390, 52.3780, 9.7430),
    # The next by named places on floors, Japan's first (#150). Boxes: the station and the halls joined to it.
    "Tokyo Station": (35.6785, 139.7640, 35.6835, 139.7695), "Shinjuku": (35.6870, 139.6975, 35.6930, 139.7025),
    "Shibuya": (35.6565, 139.6980, 35.6605, 139.7035), "Ikebukuro": (35.7280, 139.7089, 35.7315, 139.7113),
    "Ueno": (35.7115, 139.7755, 35.7155, 139.7790),
    "Yokohama": (35.4640, 139.6205, 35.4675, 139.6240), "Nagoya": (35.1690, 136.8800, 35.1725, 136.8835),
    "Kyoto": (34.9841, 135.7558, 34.9863, 135.7613), "Osaka Umeda": (34.7009, 135.4934, 34.7065, 135.4992),
    "Hakata": (33.5878, 130.4196, 33.5919, 130.4214), "Sendai": (38.2580, 140.8807, 38.2615, 140.8837),
    "Hiroshima": (34.3963, 132.4743, 34.3993, 132.4787),
    "Taipei Main": (25.0458, 121.5161, 25.0485, 121.5189), "Hong Kong West Kowloon": (22.3028, 114.1642, 22.3059, 114.1676),
    "Southern Cross": (-37.8195, 144.9508, -37.8172, 144.9539), "Birmingham New Street": (52.4768, -1.9003, 52.4785, -1.8975),
    "Glasgow Central": (55.8566, -4.2593, 55.8603, -4.2573), "Edinburgh Waverley": (55.9512, -3.1918, 55.9529, -3.1855),
    "Lille Europe": (50.6376, 3.0727, 50.6420, 3.0772), "Freiburg Hauptbahnhof": (47.9974, 7.8415, 47.9991, 7.8430),
    "Lille Flandres": (50.6355, 3.0698, 50.6371, 3.0748), "Marseille Saint-Charles": (43.3022, 5.3789, 43.3042, 5.3825),
    "Bordeaux Saint-Jean": (44.8244, -0.5572, 44.8272, -0.5547), "Bruxelles-Midi": (50.8343, 4.3336, 50.8373, 4.3379),
    "Nürnberg Hauptbahnhof": (49.4457, 11.0807, 49.4467, 11.0831), "Dresden Hauptbahnhof": (51.0393, 13.7294, 51.0415, 13.7336),
    "Essen Hauptbahnhof": (51.4506, 7.0133, 51.4523, 7.0161), "Bremen Hauptbahnhof": (53.0824, 8.8122, 53.0844, 8.8153),
    "Berlin Alexanderplatz": (52.5209, 13.4102, 52.5221, 13.4143), "Berlin Friedrichstraße": (52.5199, 13.3857, 52.5210, 13.3887),
    "Berlin Ostbahnhof": (52.5093, 13.4307, 52.5118, 13.4367), "Berlin Gesundbrunnen": (52.5478, 13.3865, 52.5495, 13.3905),
    "Wien Westbahnhof": (48.1963, 16.3372, 48.1973, 16.3394),
    "Wien Mitte": (48.2050, 16.3835, 48.2080, 16.3865), "Salzburg Hauptbahnhof": (47.8123, 13.0444, 47.8139, 13.0457),
    "Winterthur": (47.4991, 8.7228, 47.5008, 8.7244), "Luzern": (47.0488, 8.3096, 47.0504, 8.3113),
    "Warszawa Centralna": (52.2279, 21.0005, 52.2294, 21.0043), "Wrocław Główny": (51.0973, 17.0352, 51.0992, 17.0379),
    "Poznań Główny": (52.4008, 16.9099, 52.4030, 16.9134), "Praha hlavní nádraží": (50.0821, 14.4333, 50.0842, 14.4372),
    "Oslo S": (59.9100, 10.7504, 59.9119, 10.7554), "Helsinki Central": (60.1707, 24.9403, 60.1724, 24.9425),
    "Milano Centrale": (45.4850, 9.2029, 45.4877, 9.2067), "Torino Porta Nuova": (45.0608, 7.6768, 45.0628, 7.6795),
    "Firenze Santa Maria Novella": (43.7759, 11.2460, 43.7776, 11.2489), "Napoli Centrale": (40.8514, 14.2714, 40.8538, 14.2728),
    # The next stations by named places on floors in their own building (#158).
    "Düsseldorf Hauptbahnhof": (51.2187, 6.792, 51.2209, 6.7959), "Mannheim Hauptbahnhof": (49.4791, 8.4688, 49.4803, 8.4709),
    "Karlsruhe Hauptbahnhof": (48.9934, 8.3989, 48.9945, 8.4022), "Erfurt Hauptbahnhof": (50.9711, 11.0346, 50.9734, 11.042),
    "Genève-Cornavin": (46.2095, 6.1419, 46.211, 6.1436), "London Euston": (51.5273, -0.1369, 51.5308, -0.132),
    "Manchester Piccadilly": (53.4769, -2.2316, 53.4779, -2.2304), "Linz Hauptbahnhof": (48.2899, 14.2906, 48.2914, 14.2921),
    "Innsbruck Hauptbahnhof": (47.2627, 11.4002, 47.2644, 11.4009), "Göteborg Centralstation": (57.7084, 11.9718, 57.7098, 11.9744),
    "Gare de Rennes": (48.1024, -1.6732, 48.1037, -1.6714), "Gare de Nantes": (47.216, -1.5433, 47.218, -1.5411),
    "Gare de Montpellier Saint-Roch": (43.6035, 3.8792, 43.6055, 3.8816), "Gare de Toulouse-Matabiau": (43.6106, 1.4531, 43.6122, 1.454),
    "Liège-Guillemins": (50.6232, 5.5647, 50.6259, 5.5679), "Bruxelles-Nord": (50.8594, 4.3603, 50.8613, 4.3614),
    # O'Hare's rental car center, with its airport train, Metra and bus stops (batch 23).
    "O'Hare Multi-Modal Facility": (41.99238, -87.88264, 41.99351, -87.88188),
}

# Stadiums and arenas whose concourses OSM maps inside (named stands and eateries on floors),
# probed 2026-11-24 (indoor/more-mapping). Boxes: the `leisure=stadium` outline plus ~70 m.
# Kind `other` (KnownVenue). Left out: Madison Square Garden, Barclays Center and TD Garden,
# built over Penn Station, Atlantic Terminal and North Station (their circles would take the
# stations' halls), and open-air stadiums (Fenway Park: its outline has no `building`, see
# `is_hall`), and stadiums whose bundle keeps no named place on a floor (Allegiant,
# Lumen Field, U.S. Bank Stadium, Ball Arena, Climate Pledge Arena, SoFi, AT&T, MetLife).
HALLS = {
    # Campus and public buildings (batch 30).
    "Manhattan Area Technical College": (39.19683, -96.61624, 39.19814, -96.61519),
    "J.E.R. Chilton YMCA at Rockwall": (32.94477, -96.46049, 32.94531, -96.45989),
    "Brier Creek Medical Complex": (35.91753, -78.78032, 35.91803, -78.77990),
    # Campus and public buildings (batch 29).
    "Home2 Suites Shepherdsville": (38.06631, -85.69490, 38.06671, -85.69413),
    "Hampton Inn Louisville I-65 @ Brooks Rd.": (38.06258, -85.70435, 38.06307, -85.70367),
    "Durham Technical Community College Orange Campus": (36.04085, -79.09321, 36.04131, -79.09245),
    # Changeset 165014983, on the edge of both Santiago Canyon buildings, cites the college's parking rules page
    # (Campus-Parking.aspx) beside a survey and aerial photos. In these cells it moved corners and tagged walkways; no
    # room or name comes from it.
    "Santiago Canyon College Humanities": (33.79576, -117.76644, 33.79652, -117.76528),
    "Driftmier Engineering Center": (33.93853, -83.37589, 33.93910, -83.37402),
    "Santiago Canyon College Science": (33.79505, -117.76598, 33.79596, -117.76518),
    "Comfort Inn Humboldt Bay": (40.76772, -124.19262, 40.76799, -124.19185),
    "Gateway Technical College IMET Center": (42.70783, -87.91435, 42.70890, -87.91362),
    # Its mapper says some tags are a research team's own and temporary (discussion of 177500808): "Front Desk", "Lobby",
    # "Waiting area". Compare the labels before rebuilding this cell.
    "Good Shepherd Hyland Center": (40.59235, -75.46417, 40.59295, -75.46338),
    "Arrabelle at Vail": (39.64304, -106.38870, 39.64373, -106.38814),
    "The Lodge at Vail": (39.63964, -106.37543, 39.64070, -106.37416),
    # Campus and public buildings (batch 28).
    "Braille Institute": (33.83886, -117.98543, 33.83928, -117.98504),
    "DTCC Wynn Student Services Center": (35.97286, -78.88147, 35.97361, -78.88100),
    "Wyndham Grand Pittsburgh Downtown": (40.44124, -80.00701, 40.44218, -80.00585),
    "Shedd Aquarium": (41.86699, -87.61465, 41.86825, -87.61271),
    "Anthem Community Church": (35.99397, -115.10282, 35.99423, -115.10224),
    "Lynchburg City Hall": (37.41376, -79.14292, 37.41437, -79.14223),
    "Kirner-Johnson Building": (43.04799, -75.40996, 43.04890, -75.40890),
    # Campus and public buildings (batch 27).
    "Henderson Multigenerational Center": (36.01870, -115.07966, 36.01964, -115.07805),
    "Getty Villa": (34.04513, -118.56525, 34.04581, -118.56442),
    "Centre Church": (38.83225, -77.47121, 38.83331, -77.46978),
    "Warren M. Lee Center for the Fine Arts": (42.78831, -96.92395, 42.78931, -96.92264),
    "Brentwood Library": (35.99402, -86.79033, 35.99508, -86.78886),
    "Engineering and Computer Science West": (32.98575, -96.75232, 32.98647, -96.75113),
    # Campus buildings (batch 26).
    "Life Science Building": (41.37958, -83.64096, 41.38024, -83.64036),
    "Psychology Building": (41.38020, -83.64004, 41.38075, -83.63954),
    # Campus and public buildings (batch 25).
    "Tarrant County College Southeast": (32.63836, -97.07331, 32.63992, -97.06971),
    "Health, Science, and Technology Building": (40.60939, -75.37706, 40.60979, -75.37605),
    "Southwest Justice Center": (33.58172, -117.12152, 33.58239, -117.12026),
    "Cedar Point Center": (41.39660, -82.59531, 41.39703, -82.59430),
    "Foundation Hall": (41.39718, -82.59445, 41.39773, -82.59404),
    "Hayes Hall": (41.37771, -83.63988, 41.37812, -83.63936),
    "Central Hall": (41.37686, -83.63823, 41.37729, -83.63709),
    "Vista Grande Dining Complex": (35.29897, -120.65628, 35.29961, -120.65546),
    # Student centers (batch 23).
    "Hinds University Center": (35.31089, -83.18315, 35.31155, -83.18246),
    "UT Dallas Student Union": (32.98609, -96.7493, 32.98724, -96.74846),
    "UW-Stout Memorial Student Center": (44.87257, -91.92696, 44.8736, -91.92606),
    # A student center (batch 22).
    "Taggart Student Center": (41.7426, -111.81407, 41.74334, -111.81247),
    # Medical and office buildings (batch 21).
    "Meridian Pavilion": (47.70869, -122.33512, 47.70904, -122.33418),
    "Goodlette Medical Park": (26.15648, -81.79198, 26.15706, -81.79139),
    "Fifty West Fairfax": (38.87151, -77.36937, 38.87203, -77.3686),
    "Research One": (38.95516, -104.73142, 38.95566, -104.73086),
    # Buildings of medical offices (batch 20).
    "Wendover Medical Center": (36.08834, -79.78638, 36.08906, -79.7855),
    "Corporate Commons Three": (40.60394, -74.18128, 40.60492, -74.18012),
    # Campus buildings, a hospital and an office park with clinics (batch 19).
    "Kent State University Library": (41.14626, -81.34314, 41.14703, -81.34179),
    "Bowman Hall": (41.14798, -81.34721, 41.14892, -81.34573),
    "BGSU Fine Arts Center": (41.37621, -83.63454, 41.377, -83.63294),
    "BGSU Health and Human Services": (41.37843, -83.63559, 41.37887, -83.63457),
    "UCHealth Memorial Hospital North": (38.96635, -104.756, 38.96829, -104.75441),
    # Student unions and casino resorts (batch 18): their dining halls, shops and rooms are on floors.
    "Kent State Student Center": (41.14694, -81.34417, 41.14819, -81.3421),
    "Bowen-Thompson Student Union": (41.37678, -83.6413, 41.37811, -83.64028),
    "Russell House University Union": (33.99597, -81.02787, 33.997, -81.02649),
    "Tresidder Memorial Union": (37.42368, -122.17132, 37.42474, -122.1706),
    "Carlton Union Building": (29.03617, -81.30229, 29.03709, -81.30157),
    "University Center River Falls": (44.85195, -92.62192, 44.85249, -92.62044),
    "UCSB University Center": (34.41128, -119.84867, 34.41184, -119.84722),
    "Cohon University Center": (40.44276, -79.94277, 40.44423, -79.94138),
    "Ilani Casino Resort": (45.85242, -122.70865, 45.85434, -122.70558),
    "Grand Sierra Resort": (39.52228, -119.78075, 39.52486, -119.77701),
    "Hard Rock Hotel and Casino Atlantic City": (39.35853, -74.42192, 39.36174, -74.41783),
    "Coors Field": (39.75474, -104.99582, 39.75734, -104.99231),
    "ArtsQuest Center at SteelStacks": (40.61387, -75.36798, 40.61422, -75.36719),
    "Capital One Arena": (38.8969, -77.0226, 38.8993, -77.0193),
    # Probed 2026-12-24 (#144), with some 95 other stadiums, arenas and convention centres in North
    # America and Europe: these are the ones with enough named places on floors inside their outline.
    "The O2": (51.5014, 0.0007, 51.5045, 0.0057), "Little Caesars Arena": (42.3400, -83.0563, 42.3420, -83.0537),
    "San Jose McEnery Convention Center": (37.32772, -121.8906, 37.3302, -121.88695),
    "Walter E. Washington Convention Center": (38.9031, -77.0238, 38.9071, -77.0221),
}

# Buildings that are a venue but carry no tag that says so (the Farley building is `commercial`):
# the tags they get in our cells, so the app has an outline to draw the plan in. Shapes stay
# OpenStreetMap's. (type, id) -> (a point in it, tags).
VENUE_OUTLINES = {
    # The property line. The mall is a dozen touching buildings (`SITE_BUILDINGS`, and the anchors' own),
    # and the one tagged as the mall leaves out Level 99, Puttshack, Dave & Buster's and T Market.
    ("way", 336100152): ((42.3018, -71.3840), {"shop": "mall", "name": "Natick Mall"}),
    # The named retail landuse includes parking. The central building contains the indoor units.
    ("way", 431115604): ((34.239, -118.556), {"shop": "mall", "name": "Northridge Fashion Center"}),
    ("way", 264667030): ((40.7515, -73.9958), {"building": "train_station", "name": "Moynihan Train Hall"}),
    ("way", 75309461): ((40.7123, -74.0155), {"shop": "mall", "name": "Brookfield Place"}),  # 225 Liberty Street
    # The mall is a type=building relation, which carries no outline. This is its main building.
    ("way", 865550856): ((38.4388, -122.7164), {"shop": "mall", "name": "Santa Rosa Plaza"}),
    ("way", 55881881): ((33.5249, -117.1538), {"shop": "mall", "name": "Promenade Temecula"}),  # unnamed in OSM
    # Shopping buildings OpenStreetMap tags only as retail or a marketplace, some without a name.
    ("way", 191798128): ((32.32533, -110.92993), {"shop": "mall", "name": "La Encantada"}),
    ("way", 347678229): ((40.21708, -111.66315), {"shop": "mall", "name": "Provo Towne Centre"}),
    ("way", 487083430): ((43.07376, -89.45293), {"shop": "mall", "name": "Hilldale"}),
    ("way", 61479665): ((39.9719, -83.00433), {"shop": "mall", "name": "North Market"}),
    ("way", 828131424): ((36.16069, -86.77922), {"shop": "mall", "name": "Fifth + Broadway"}),
    ("way", 301177395): ((39.74919, -105.05726), {"shop": "mall", "name": "Edgewater Public Market"}),
    ("way", 225418547): ((39.47734, -106.04462), {"shop": "mall", "name": "La Cima Mall"}),
    ("way", 31667484): ((27.77408, -82.63478), {"shop": "mall", "name": "Sundial St. Pete"}),
    ("way", 432503873): ((43.09332, -89.36178), {"shop": "mall", "name": "Madison Public Market"}),
    ("way", 389154836): ((48.12088, -123.43047), {"shop": "mall", "name": "Port Angeles Wharf"}),
    ("way", 695529234): ((39.6425, -106.37559), {"shop": "mall", "name": "Solaris Vail"}),
    ("way", 318029103): ((47.59605, -120.66101), {"shop": "mall", "name": "9th & Front Shopping Platz"}),
    ("way", 958998005): ((32.94968, -117.23357), {"shop": "mall", "name": "Del Mar Highlands Town Center"}),
    ("way", 31817980): ((32.95078, -117.23292), {"shop": "mall", "name": "Del Mar Highlands Town Center"}),
    ("way", 31818250): ((32.9519, -117.23241), {"shop": "mall", "name": "Del Mar Highlands Town Center"}),
    ("way", 429386228): ((34.09377, -118.37791), {"shop": "mall", "name": "Sunset Collection"}),
    ("way", 111204655): ((34.09529, -118.28306), {"shop": "mall", "name": "Sunset Plaza Silver Lake"}),
    ("way", 86300551): ((40.55665, -74.29898), {"shop": "mall", "name": "Woodbridge Center"}),
    ("way", 173390792): ((31.77549, -106.37941), {"shop": "mall", "name": "Cielo Vista Mall"}),
    ("way", 53160687): ((43.03527, -87.90812), {"shop": "mall", "name": "Milwaukee Public Market"}),
    ("way", 427817590): ((34.04505, -118.23887), {"shop": "mall", "name": "Little Tokyo Galleria"}),
    ("way", 199829618): ((37.80993, -122.41018), {"shop": "mall", "name": "Pier 39"}),
    ("way", 463892891): ((32.83744, -96.75408), {"shop": "mall", "name": "Mockingbird Commons"}),
    ("way", 350283328): ((45.51795, -122.67693), {"shop": "mall", "name": "Pioneer Place"}),
    ("way", 65057053): ((34.06829, -118.1337), {"shop": "mall", "name": "Atlantic Times Square"}),
    ("way", 1444787860): ((32.7815, -79.93256), {"shop": "mall", "name": "The Shops at Charleston Place"}),
    # An arts centre, listed as a hall (HALLS).
    ("way", 527943492): ((40.61397, -75.36745), {"shop": "mall", "name": "ArtsQuest Center at SteelStacks"}),
    ("way", 828131425): ((36.16127, -86.77952), {"shop": "mall", "name": "Fifth + Broadway"}),
    ("way", 640351229): ((43.00187, -78.78446), {"shop": "mall", "name": "UB Commons"}),
    ("way", 391067904): ((34.04176, -118.45925), {"shop": "mall", "name": "George Town Plaza"}),
    ("way", 297240627): ((39.75324, -104.99689), {"shop": "mall", "name": "Dairy Block"}),
    # Listed as halls (HALLS).
    ("way", 200742158): ((41.14757, -81.34305), {"shop": "mall", "name": "Kent State Student Center"}),
    ("way", 182401910): ((41.37743, -83.64079), {"shop": "mall", "name": "Bowen-Thompson Student Union"}),
    ("way", 255545832): ((33.99648, -81.02696), {"shop": "mall", "name": "Russell House University Union"}),
    ("way", 26252222): ((37.42419, -122.17083), {"shop": "mall", "name": "Tresidder Memorial Union"}),
    ("way", 170749361): ((29.03664, -81.30190), {"shop": "mall", "name": "Carlton Union Building"}),
    ("way", 241532478): ((44.85221, -92.62115), {"shop": "mall", "name": "University Center River Falls"}),
    ("way", 221234882): ((34.41155, -119.84794), {"shop": "mall", "name": "UCSB University Center"}),
    ("way", 27574394): ((40.44354, -79.94196), {"shop": "mall", "name": "Cohon University Center"}),
    ("way", 489712820): ((45.85339, -122.70724), {"shop": "mall", "name": "Ilani Casino Resort"}),
    ("way", 31711600): ((39.52345, -119.77886), {"shop": "mall", "name": "Grand Sierra Resort"}),
    ("relation", 14005266): ((39.36018, -74.42040), {"shop": "mall", "name": "Hard Rock Hotel and Casino Atlantic City"}),
    # Second buildings of venues already listed (batch 19).
    ("way", 37570557): ((43.07231, -89.45312), {"shop": "mall", "name": "Hilldale"}),
    ("way", 191798129): ((32.32471, -110.93025), {"shop": "mall", "name": "La Encantada"}),
    ("way", 225418545): ((39.47684, -106.04433), {"shop": "mall", "name": "La Cima Mall"}),
    ("way", 228410219): ((47.53850, -122.28314), {"shop": "mall", "name": "King Plaza"}),
    ("way", 31817138): ((33.02392, -117.07570), {"shop": "mall", "name": "The Mercado Rancho Bernardo"}),
    ("way", 31816230): ((33.01730, -117.07383), {"shop": "mall", "name": "The Plaza Rancho Bernardo"}),
    ("way", 245015221): ((43.19746, -70.87365), {"shop": "mall", "name": "Franklin Galleria"}),
    ("way", 1311387622): ((44.91221, -93.33051), {"shop": "mall", "name": "50th and France"}),
    ("way", 142721748): ((39.97899, -105.13179), {"shop": "mall", "name": "908 Main"}),
    ("way", 1352090350): ((39.07481, -77.13882), {"shop": "mall", "name": "Wintergreen Plaza"}),
    # Listed as halls (HALLS).
    ("way", 200738656): ((41.14664, -81.34251), {"shop": "mall", "name": "Kent State University Library"}),
    ("way", 231973684): ((41.14845, -81.34644), {"shop": "mall", "name": "Bowman Hall"}),
    ("relation", 2430897): ((41.37660, -83.63351), {"shop": "mall", "name": "BGSU Fine Arts Center"}),
    ("way", 182556863): ((41.37862, -83.63508), {"shop": "mall", "name": "BGSU Health and Human Services"}),
    ("way", 1465268011): ((38.96732, -104.75525), {"shop": "mall", "name": "UCHealth Memorial Hospital North"}),
    # Two-floor plazas (batch 20).
    ("relation", 4758138): ((39.35550, -76.64652), {"shop": "mall", "name": "Village Square at Cross Keys"}),
    ("relation", 19558568): ((40.73990, -111.82722), {"shop": "mall", "name": "Foothill Village"}),
    ("way", 30657626): ((34.08003, -118.10440), {"shop": "mall", "name": "301 West Valley Boulevard"}),
    ("way", 30657600): ((34.08001, -118.10299), {"shop": "mall", "name": "227 West Valley Boulevard"}),
    ("way", 366050765): ((37.32193, -121.82369), {"shop": "mall", "name": "Lion Plaza"}),
    ("way", 52888165): ((39.43966, -76.62699), {"shop": "mall", "name": "Timonium Crossing"}),
    ("way", 31810248): ((32.95400, -117.23008), {"shop": "mall", "name": "Carmel Country Plaza"}),
    ("way", 31816677): ((32.91654, -117.12592), {"shop": "mall", "name": "Mira Mesa Commercial Center"}),
    ("way", 31818683): ((32.91909, -117.12113), {"shop": "mall", "name": "Mira Mesa Square"}),
    ("way", 221923129): ((33.02745, -96.78876), {"shop": "mall", "name": "Berkeley Square Plano"}),
    ("way", 522946926): ((26.20669, -81.80103), {"shop": "mall", "name": "Liberty Plaza Naples"}),
    ("way", 245140748): ((40.51641, -74.23442), {"shop": "mall", "name": "Tottenville Square"}),
    ("way", 247647796): ((40.59723, -74.08415), {"shop": "mall", "name": "Hylan Shopping Center"}),
    ("way", 86811072): ((33.74458, -117.95599), {"shop": "mall", "name": "Liberty Square Westminster"}),
    ("way", 414206396): ((33.98622, -118.44322), {"shop": "mall", "name": "Marina Center"}),
    ("relation", 6584261): ((33.87400, -118.35369), {"shop": "mall", "name": "South Bay Place"}),
    # Listed as halls (HALLS).
    ("way", 412509647): ((36.08870, -79.78585), {"shop": "mall", "name": "Wendover Medical Center"}),
    ("way", 963761101): ((40.60447, -74.18065), {"shop": "mall", "name": "Corporate Commons Three"}),
    # Malls, markets and plazas (batch 21).
    ("way", 1144933735): ((44.05374, -123.08895), {"shop": "mall", "name": "5th Street Public Market"}),
    ("way", 1113151676): ((39.29115, -76.62177), {"shop": "mall", "name": "Lexington Market"}),
    ("way", 906960940): ((40.56559, -74.11079), {"shop": "mall", "name": "The Boulevard Staten Island"}),
    ("way", 138516380): ((33.62091, -117.70221), {"shop": "mall", "name": "Bell Tower Plaza"}),
    ("way", 294063881): ((33.90659, -84.46546), {"shop": "mall", "name": "Powers Ferry Center"}),
    ("way", 440714472): ((45.44203, -122.82885), {"shop": "mall", "name": "Murrayhill Marketplace"}),
    ("way", 428021795): ((34.04766, -118.25890), {"shop": "mall", "name": "The Bloc"}),
    ("way", 261631716): ((37.48995, -121.92653), {"shop": "mall", "name": "Fremont Town Center"}),
    ("way", 940832624): ((34.73816, -86.65356), {"shop": "mall", "name": "4820 University Drive"}),
    ("way", 241852393): ((40.52731, -74.23260), {"shop": "mall", "name": "South Shore Commons"}),
    ("way", 244063423): ((40.59814, -74.07233), {"shop": "mall", "name": "900 Hylan Boulevard"}),
    ("way", 170984011): ((35.14673, -106.52641), {"shop": "mall", "name": "5850 Eubank"}),
    ("way", 206047412): ((47.62057, -122.32129), {"shop": "mall", "name": "Broadway Alley Building"}),
    ("way", 1499750435): ((26.15500, -81.79619), {"shop": "mall", "name": "660 9th Street North"}),
    ("way", 46809496): ((42.43336, -71.48780), {"shop": "mall", "name": "Stow Country Plaza"}),
    ("way", 674864813): ((45.50015, -122.80889), {"shop": "mall", "name": "Cedar Hills Crossing"}),
    # Listed as halls (HALLS).
    ("way", 220179252): ((47.70886, -122.33465), {"shop": "mall", "name": "Meridian Pavilion"}),
    ("way", 523285511): ((26.15677, -81.79185), {"shop": "mall", "name": "Goodlette Medical Park"}),
    ("way", 259940210): ((38.87177, -77.36898), {"shop": "mall", "name": "Fifty West Fairfax"}),
    ("way", 156198305): ((38.95542, -104.73113), {"shop": "mall", "name": "Research One"}),
    # Malls and plazas (batch 22).
    ("way", 5876771): ((47.29916, -122.24568), {"shop": "mall", "name": "The Outlet Collection Seattle"}),
    ("way", 360431652): ((30.18447, -81.55386), {"shop": "mall", "name": "The Avenues Jacksonville"}),
    ("way", 32894036): ((45.65827, -122.58328), {"shop": "mall", "name": "Vancouver Mall"}),
    ("way", 148470118): ((40.75739, -111.87253), {"shop": "mall", "name": "Trolley Square"}),
    ("relation", 18635786): ((21.39669, -157.97666), {"shop": "mall", "name": "Pearl Highlands Center"}),
    ("way", 166910699): ((47.60608, -122.34155), {"shop": "mall", "name": "Pier 57"}),
    ("way", 119616172): ((45.99348, -123.92643), {"shop": "mall", "name": "Carousel Mall"}),
    ("way", 36942971): ((39.33574, -84.52467), {"shop": "mall", "name": "Jungle Jim's International Market"}),
    ("way", 450446133): ((41.77431, -88.15033), {"shop": "mall", "name": "Main Street Promenade"}),
    ("way", 839956442): ((34.02445, -118.39336), {"shop": "mall", "name": "The Culver Steps"}),
    ("way", 301999597): ((21.29013, -157.83275), {"shop": "mall", "name": "McCully Shopping Center"}),
    ("way", 249605281): ((40.65664, -74.00713), {"shop": "mall", "name": "934 3rd Avenue"}),
    ("way", 868207358): ((34.10459, -118.07324), {"shop": "mall", "name": "5728 Rosemead Boulevard"}),
    ("way", 41788985): ((34.11742, -118.15097), {"shop": "mall", "name": "711 Fair Oaks Avenue"}),
    ("way", 523504114): ((26.14037, -81.79196), {"shop": "mall", "name": "Shoppes at Dockside"}),
    ("way", 617747395): ((30.29465, -87.62866), {"shop": "mall", "name": "The Wharf G Building"}),
    ("way", 617747397): ((30.29387, -87.62821), {"shop": "mall", "name": "The Wharf L Building"}),
    ("way", 438346314): ((44.04567, -121.31518), {"shop": "mall", "name": "450 Southwest Powerhouse Drive"}),
    # Listed as halls (HALLS).
    ("relation", 17733103): ((41.74296, -111.81327), {"shop": "mall", "name": "Taggart Student Center"}),
    # Campus and public buildings, listed as halls, and shopping centers (batch 30).
    ("way", 222022798): ((39.19757, -96.61552), {"shop": "mall", "name": "Manhattan Area Technical College"}),
    ("way", 260232782): ((32.94506, -96.46022), {"shop": "mall", "name": "J.E.R. Chilton YMCA at Rockwall"}),
    ("way", 115012329): ((35.91778, -78.78014), {"shop": "mall", "name": "Brier Creek Medical Complex"}),
    ("way", 1135030762): ((25.65363, -80.32895), {"shop": "mall", "name": "Pinecrest Village Plaza"}),
    ("relation", 6940236): ((34.10443, -118.08735), {"shop": "mall", "name": "San Gabriel Promenade"}),
    ("way", 121020739): ((34.44075, -119.82429), {"shop": "mall", "name": "Calle Real Center"}),
    ("way", 107437164): ((34.09785, -118.12308), {"shop": "mall", "name": "Alhambra Courtyard"}),
    ("way", 472476426): ((34.12473, -118.05909), {"shop": "mall", "name": "President Square"}),
    ("way", 479263503): ((33.74534, -117.96478), {"shop": "mall", "name": "Westminster Colony Plaza"}),
    ("way", 189152751): ((39.05805, -77.44619), {"shop": "mall", "name": "University Commerce Center"}),
    ("way", 675315803): ((34.14463, -118.69971), {"shop": "mall", "name": "Creekside Village Calabasas"}),
    ("way", 289075630): ((38.54509, -76.59093), {"shop": "mall", "name": "Calvert Village Marketplace"}),
    # Campus and public buildings, listed as halls (batch 29).
    ("way", 1456990605): ((38.06651, -85.69452), {"shop": "mall", "name": "Home2 Suites Shepherdsville"}),
    ("way", 921906675): ((38.06287, -85.70410), {"shop": "mall", "name": "Hampton Inn Louisville I-65 @ Brooks Rd."}),
    ("way", 616807390): ((36.04107, -79.09291), {"shop": "mall", "name": "Durham Technical Community College Orange Campus"}),
    ("way", 407454028): ((33.79622, -117.76615), {"shop": "mall", "name": "Santiago Canyon College Humanities"}),
    ("relation", 17249577): ((33.93879, -83.37507), {"shop": "mall", "name": "Driftmier Engineering Center"}),
    ("way", 184681708): ((33.79532, -117.76562), {"shop": "mall", "name": "Santiago Canyon College Science"}),
    ("way", 926129901): ((40.76786, -124.19227), {"shop": "mall", "name": "Comfort Inn Humboldt Bay"}),
    ("way", 375860519): ((42.70832, -87.91398), {"shop": "mall", "name": "Gateway Technical College IMET Center"}),
    ("way", 1436194394): ((40.59274, -75.46374), {"shop": "mall", "name": "Good Shepherd Hyland Center"}),
    ("way", 224014276): ((39.64347, -106.38857), {"shop": "mall", "name": "Arrabelle at Vail"}),
    ("way", 224523137): ((39.64012, -106.37465), {"shop": "mall", "name": "The Lodge at Vail"}),
    # Campus and public buildings, listed as halls, and shopping centers (batch 28).
    ("relation", 14548427): ((33.83905, -117.98519), {"shop": "mall", "name": "Braille Institute"}),
    ("way", 204985084): ((35.97327, -78.88121), {"shop": "mall", "name": "DTCC Wynn Student Services Center"}),
    ("way", 222405386): ((40.44167, -80.00650), {"shop": "mall", "name": "Wyndham Grand Pittsburgh Downtown"}),
    ("relation", 17430414): ((41.86755, -87.61386), {"shop": "mall", "name": "Shedd Aquarium"}),
    ("relation", 16330416): ((35.99413, -115.10250), {"shop": "mall", "name": "Anthem Community Church"}),
    ("way", 319629820): ((37.41411, -79.14249), {"shop": "mall", "name": "Lynchburg City Hall"}),
    ("way", 156411560): ((43.04837, -75.40956), {"shop": "mall", "name": "Kirner-Johnson Building"}),
    ("way", 263441440): ((32.79811, -79.93504), {"shop": "mall", "name": "Cigar Factory"}),
    ("way", 668404587): ((39.11492, -77.20583), {"shop": "mall", "name": "Downtown Crown"}),
    ("way", 1280089761): ((34.26403, -118.52307), {"shop": "mall", "name": "Royal Plaza"}),
    ("way", 308834714): ((40.83509, -74.22597), {"shop": "mall", "name": "Pilgrim Shopping Plaza"}),
    ("way", 753686459): ((43.07083, -71.44964), {"shop": "mall", "name": "Granite Hill Shoppes"}),
    # Campus and public buildings, listed as halls, and shopping centers (batch 27).
    ("way", 575298842): ((36.01920, -115.07918), {"shop": "mall", "name": "Henderson Multigenerational Center"}),
    ("relation", 6180870): ((34.04548, -118.56482), {"shop": "mall", "name": "Getty Villa"}),
    ("relation", 3104520): ((38.83280, -77.47064), {"shop": "mall", "name": "Centre Church"}),
    ("way", 159052924): ((42.78874, -96.92327), {"shop": "mall", "name": "Warren M. Lee Center for the Fine Arts"}),
    ("way", 658245274): ((35.99458, -86.78967), {"shop": "mall", "name": "Brentwood Library"}),
    ("relation", 8384532): ((32.98612, -96.75162), {"shop": "mall", "name": "Engineering and Computer Science West"}),
    ("way", 533688744): ((32.83095, -117.12765), {"shop": "mall", "name": "Ruffin Village"}),
    ("way", 831442555): ((25.77143, -80.33077), {"shop": "mall", "name": "Flagler Park Plaza"}),
    # Campus buildings, listed as halls, and shopping centers (batch 26).
    ("way", 182407710): ((41.37986, -83.64059), {"shop": "mall", "name": "Life Science Building"}),
    ("way", 182407707): ((41.38048, -83.63985), {"shop": "mall", "name": "Psychology Building"}),
    ("way", 1544733085): ((34.24618, -118.53649), {"shop": "mall", "name": "Boulevard Shops"}),
    ("way", 480688808): ((38.67554, -90.46456), {"shop": "mall", "name": "Shoppes at Questover"}),
    ("way", 839903415): ((43.01020, -70.91734), {"shop": "mall", "name": "Stratham Plaza"}),
    ("way", 597611791): ((37.38477, -121.92787), {"shop": "mall", "name": "The Marketplace"}),
    ("way", 133532951): ((34.43591, -119.80372), {"shop": "mall", "name": "Magnolia Shopping Center"}),
    ("way", 491946256): ((34.43773, -119.79056), {"shop": "mall", "name": "Turnpike Shopping Center"}),
    ("way", 285375451): ((38.53663, -76.58623), {"shop": "mall", "name": "Prince Frederick Shopping Center"}),
    ("way", 51313329): ((33.78977, -84.30760), {"shop": "mall", "name": "Emory Walk Shopping Center"}),
    # Campus and public buildings, listed as halls, and shopping centers (batch 25).
    ("way", 431816266): ((32.63911, -97.07158), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 1380858991): ((32.63877, -97.07323), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 1380858990): ((32.63956, -97.07221), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 1362904263): ((32.63977, -97.07179), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 431816489): ((32.63872, -97.07042), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 1362904199): ((32.63895, -97.07050), {"shop": "mall", "name": "Tarrant County College Southeast"}),
    ("way", 1502375376): ((40.60965, -75.37659), {"shop": "mall", "name": "Health, Science, and Technology Building"}),
    ("relation", 14879736): ((33.58213, -117.12082), {"shop": "mall", "name": "Southwest Justice Center"}),
    ("way", 186995096): ((41.39687, -82.59482), {"shop": "mall", "name": "Cedar Point Center"}),
    ("way", 186995095): ((41.39732, -82.59436), {"shop": "mall", "name": "Foundation Hall"}),
    ("way", 182401904): ((41.37791, -83.63963), {"shop": "mall", "name": "Hayes Hall"}),
    ("way", 182401883): ((41.37707, -83.63766), {"shop": "mall", "name": "Central Hall"}),
    ("way", 672441026): ((35.29933, -120.65585), {"shop": "mall", "name": "Vista Grande Dining Complex"}),
    ("way", 344004792): ((33.61872, -117.70500), {"shop": "mall", "name": "The Arbors"}),
    ("way", 64622193): ((33.61702, -117.70292), {"shop": "mall", "name": "The Orchard"}),
    ("way", 64622187): ((33.61757, -117.70600), {"shop": "mall", "name": "Lake Forest Marketplace"}),
    ("way", 413189609): ((42.89385, -70.86668), {"shop": "mall", "name": "Seabrook Commons"}),
    ("way", 550367730): ((37.45618, -121.91072), {"shop": "mall", "name": "City Square Center"}),
    # Shopping centers (batch 24).
    ("way", 673420266): ((43.62278, -116.35031), {"shop": "mall", "name": "The Village at Meridian"}),
    ("relation", 15749047): ((25.68895, -80.38542), {"shop": "mall", "name": "The Palms at Town & Country"}),
    ("way", 1051651764): ((35.20103, -89.78828), {"shop": "mall", "name": "Wolfchase Galleria"}),
    ("way", 950188205): ((38.98564, -77.53633), {"shop": "mall", "name": "Brambleton Town Center"}),
    ("way", 36858088): ((36.53716, -121.90935), {"shop": "mall", "name": "The Crossroads Carmel"}),
    ("way", 672565797): ((34.42864, -119.87306), {"shop": "mall", "name": "Camino Real Marketplace"}),
    ("way", 663975837): ((33.81474, -117.82220), {"shop": "mall", "name": "Villa Park Town Center"}),
    ("way", 26448796): ((37.42323, -121.91780), {"shop": "mall", "name": "Milpitas Square"}),
    ("way", 885643827): ((37.81332, -121.99705), {"shop": "mall", "name": "Danville Town & Country"}),
    ("way", 134064182): ((39.99821, -105.23392), {"shop": "mall", "name": "Meadows on the Parkway"}),
    ("way", 1443017727): ((28.14588, -80.67026), {"shop": "mall", "name": "Lake Washington Square"}),
    # Outlet centers and shopping streets (batch 23).
    ("way", 289960977): ((33.78209, -117.89228), {"shop": "mall", "name": "The Outlets at Orange"}),
    ("way", 33990121): ((33.12654, -117.32016), {"shop": "mall", "name": "Carlsbad Premium Outlets"}),
    ("relation", 6265853): ((32.80827, -96.79741), {"shop": "mall", "name": "West Village Dallas"}),
    ("way", 893434293): ((34.02665, -118.38806), {"shop": "mall", "name": "Platform Culver City"}),
    # The mall's own building. What OpenStreetMap tags as the mall is its property line (`LEFT_OUT`), parking and all (#254).
    ("relation", 11673986): ((41.38043, -73.48068), {"shop": "mall", "name": "Danbury Fair"}),
    # Listed as halls (HALLS).
    ("way", 32668169): ((35.31113, -83.18275), {"shop": "mall", "name": "Hinds University Center"}),
    ("way", 470346956): ((32.98691, -96.74881), {"shop": "mall", "name": "UT Dallas Student Union"}),
    ("way", 358879148): ((44.87305, -91.92662), {"shop": "mall", "name": "UW-Stout Memorial Student Center"}),
}

# Tags the app reads (IndoorMapParsing); everything else is dropped from the bundle.
KEEP_TAGS = {
    "name", "ref", "level", "level:ref", "building:levels", "repeat_on", "indoor", "shop", "amenity", "aeroway", "highway", "building",
    "parking", "railway", "public_transport", "station", "type", "leisure", "operator", "cuisine", "room", "access", "bus", "train",
    # `level:ref` is the floor as the building's signs number it, and `building:levels` how many
    # storeys a mall's outline has: indoor_enrich.py's pass 4 reads the venue's floor numbering
    # and whether a mall mapped on one floor really has one.
    # Recorded by record_gate_ways (the floors of the ways a gate stands on), for indoor_enrich.py.
    "level:ways", "level:jet_bridge", "conveying", "craft",
}
# Amenities with a floor that are clutter on a floor plan, not places people look for.
NOISE_AMENITIES = {
    "waste_basket", "recycling", "bench", "clock", "vending_machine", "parking_entrance", "waste_disposal",
    "bicycle_parking", "smoking_area", "dog_toilet", "fire_extinguisher", "letter_box", "post_box",
    "telephone", "shelter", "trolley_bay", "luggage_trolley",
}


# Cells whose OSM-API fallback couldn't complete a relation: written without the complete flag.
INCOMPLETE = set()


def cell(lat, lon):
    return math.floor(lat / CELL), math.floor(lon / CELL)


def cells_in(box):
    s, w, n, e = box
    (r0, c0), (r1, c1) = cell(s, w), cell(n, e)
    return [(r, c) for r in range(r0, r1 + 1) for c in range(c0, c1 + 1)]


def cell_box(row, col):
    """The box the app asks Overpass for: the cell widened by MARGIN on every side."""
    s, w = row * CELL - MARGIN, col * CELL - MARGIN
    return s, w, s + CELL + 2 * MARGIN, w + CELL + 2 * MARGIN


def bundle_clauses(box, b):
    """What only the published cells ask for: outlines OSM doesn't tag as venues, the buildings on a mall's
    property, and the places `service_kind` files under `amenity`."""
    s, w, n, e = box
    return ("".join(f"{kind}({oid});" for (kind, oid), ((lat, lon), _) in VENUE_OUTLINES.items()
                    if s <= lat <= n and w <= lon <= e)
            + f"way(id:{','.join(str(i) for i in sorted({i for _, i in SITE_BUILDINGS} | WINGS))})({b});"
            + "".join(f"nwr[{floor}][name][{key}]({b});" for floor in ("level", "repeat_on") for key in SERVICE_TAGS))


def query(box, timeout=25):
    """Keep in step with IndoorMapService.fetchFromOverpass (the gate ways' clause and `bundle_clauses`
    are the bundle's own)."""
    b = "{:.6f},{:.6f},{:.6f},{:.6f}".format(*box)
    outlines = bundle_clauses(box, b)
    return (f"[out:json][timeout:{timeout}];("
            f"way[aeroway=jet_bridge][level]({b});"
            f"node[indoor~\"^(room|area|yes)$\"][name~\"^Baggage (Claim|Reclaim)$\"]({b});"
            f"node[indoor][description=\"Airport security checkpoint\"]({b});"
            f"nwr[aeroway~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"]({b});"
            f"nwr[amenity~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"]({b});"
            f"nwr[room~\"^(security_check|security_checkpoint|baggage_claim|baggage_reclaim)$\"]({b});"
            f"way[indoor]({b});rel[indoor]({b});nwr[level][room]({b});nwr[repeat_on][room]({b});"
            f"way[room][!level][!repeat_on]({b});rel[room][!level][!repeat_on]({b});way[unit]({b});rel[unit]({b});"
            f'way[amenity~"^(restaurant|cafe|fast_food|bar|pub|food_court|ice_cream|biergarten|cinema|toilets)$"]({b});'
            f'rel[amenity~"^(restaurant|cafe|fast_food|bar|pub|food_court|ice_cream|biergarten|cinema|toilets)$"]({b});'
            f"nwr[level][shop]({b});nwr[level][amenity]({b});"
            f"nwr[repeat_on][shop]({b});nwr[repeat_on][amenity]({b});"
            f"way[highway=steps][level]({b});node[highway=elevator][level]({b});nwr[aeroway=gate]({b});"
            f"way[highway=elevator][level]({b});node[indoor=yes][craft=electronics_repair][name][level]({b});"
            # Bundle only: the floored ways each gate node stands on (`gate_way_floors`).
            f"node[aeroway=gate]({b});way(bn)[level];"
            f"way[aeroway=terminal]({b});way[building=train_station]({b});way[building=transportation]({b});"
            f"rel[aeroway=terminal]({b});rel[building=train_station]({b});rel[building=transportation]({b});"
            f"way[shop]({b});rel[shop]({b});"
            f"way[leisure=stadium]({b});way[building=stadium]({b});rel[leisure=stadium]({b});"
            f"way[amenity~\"^(conference_centre|exhibition_centre)$\"]({b});"
            f"nwr[amenity~\"^(parking|car_rental|taxi|bus_station)$\"]({b});nwr[aeroway=passenger_pickup]({b});"
            f"nwr[railway=station]({b});nwr[public_transport=station]({b});{outlines}"
            f");out body geom;")


def is_hall(tags):
    """A roofed stadium, arena or convention centre outline: a venue the app treats like a mall
    (IndoorMapParsing.isHall), its concourses' stands and eateries its tenants. A `leisure=stadium`
    with no `building` (a school's open-air field, Fenway Park) is not one."""
    return (tags.get("building") == "stadium"
            or ("building" in tags and (tags.get("leisure") == "stadium"
                                        or tags.get("amenity") in ("conference_centre", "exhibition_centre"))))


def landside(tags):
    a = tags.get("amenity")
    return (a in ("parking", "car_rental", "taxi", "bus_station") or tags.get("aeroway") == "passenger_pickup"
            or tags.get("railway") == "station" or tags.get("public_transport") == "station")


def airport_service(tags):
    """Only explicit passenger services. A security office or a bag drop isn't one."""
    if tags.get("access") in ("private", "no", "permit"):
        return None
    for key in ("aeroway", "amenity", "room"):
        if tags.get(key) in ("security_check", "security_checkpoint"):
            return "security_check"
        if tags.get(key) in ("baggage_claim", "baggage_reclaim"):
            return "baggage_claim"
    if tags.get("indoor") in ("room", "area", "yes"):
        if tags.get("name") in ("Baggage Claim", "Baggage Reclaim"):
            return "baggage_claim"
        if tags.get("description") == "Airport security checkpoint":
            return "security_check"
    if tags.get("amenity") == "dog_toilet" and tags.get("location") == "indoor" and "level" in tags:
        return "dog_toilet"
    return None


def wanted(kind, tags):
    """The same picks as `query`, for data from OpenStreetMap's own API, and the bundle filter.

    Mirrors IndoorMapParsing: outlines first (a station building stays an outline even unnamed),
    then gates, then what's outside, then what's on a floor.
    """
    if airport_service(tags):
        return True
    if tags.get("aeroway") == "jet_bridge":
        return kind == "way" and "level" in tags
    floored = "level" in tags or "repeat_on" in tags
    place = (tags.get("aeroway") == "terminal" or tags.get("building") in ("train_station", "transportation")
             or tags.get("shop") == "mall" or is_hall(tags))
    if place and kind != "node" and "indoor" not in tags:
        return True
    if tags.get("aeroway") == "gate":
        return True
    if tags.get("shop") == "mall" and kind == "node":
        return False
    if tags.get("amenity") in NOISE_AMENITIES and "indoor" not in tags:
        return False
    # A shop or amenity the public can't use (a tower's staff café): IndoorMapParsing.isPrivatePlace.
    if (tags.get("access") in ("private", "no", "permit") and ("shop" in tags or "amenity" in tags)
            and not landside(tags) and "indoor" not in tags):
        return False
    if landside(tags):
        if tags.get("access") in ("private", "no", "permit"):
            return False
        if tags.get("amenity") == "parking":
            # Unnamed surface lots have nothing to label; garages and named lots do.
            return "name" in tags or tags.get("parking") == "multi-storey"
        return ("name" in tags or floored or tags.get("amenity") in ("taxi", "car_rental")
                or tags.get("aeroway") == "passenger_pickup")
    if kind == "node":
        if tags.get("indoor") == "yes" and tags.get("craft") == "electronics_repair" and tags.get("name"):
            return floored and tags.get("access") not in ("private", "no", "permit")
        return (floored and ("shop" in tags or "amenity" in tags)) or ("level" in tags and tags.get("highway") == "elevator")
    return ("indoor" in tags
            or (floored and ("shop" in tags or "amenity" in tags))
            or (kind == "way" and "level" in tags and tags.get("highway") in ("steps", "elevator")))


def rounded(points):
    return [{"lat": round(p["lat"], 6), "lon": round(p["lon"], 6)} for p in points]


def stored(points):
    """`rounded`, unless rounding would change what a closed outline encloses by more than a fifth: a strip narrower
    than about half a metre came back at half its size. Those keep OpenStreetMap's own seven decimals."""
    if len(points) > 3 and points[0] == points[-1]:
        full, short = abs(twice_area(whole(points, 7))), abs(twice_area(whole(points, 6)))
        if not full * 0.8 <= short <= full * 1.2:
            return [{"lat": round(p["lat"], 7), "lon": round(p["lon"], 7)} for p in points]
    return rounded(points)


def self_contacts(ring, only=None):
    """Where a closed outline touches or crosses itself: pairs of sides that aren't neighbours and meet, and corners
    where it turns straight back. `ring` holds whole-number points, its last the same as its first. Empty for a sound
    outline. `only`: just the pairs with one of these sides."""
    def turn(a, b, c):
        return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])

    count = len(ring) - 1
    found = set()
    for i in range(count) if only is None else only:
        a, b = ring[i], ring[i + 1]
        for j in range(count) if only is not None else range(i + 1, count):
            if i == j:
                continue
            c, d = ring[j], ring[j + 1]
            if (j - i) % count == 1 or (i - j) % count == 1:  # neighbours share a corner: only turning back is a fault
                p, q, r = (a, b, d) if (j - i) % count == 1 else (c, d, b)
                if turn(p, q, r) == 0 and (q[0] - p[0]) * (r[0] - q[0]) + (q[1] - p[1]) * (r[1] - q[1]) < 0:
                    found.add((min(i, j), max(i, j)))
            elif (max(min(a[0], b[0]), min(c[0], d[0])) <= min(max(a[0], b[0]), max(c[0], d[0]))
                    and max(min(a[1], b[1]), min(c[1], d[1])) <= min(max(a[1], b[1]), max(c[1], d[1]))
                    and turn(a, b, c) * turn(a, b, d) <= 0 and turn(c, d, a) * turn(c, d, b) <= 0):
                found.add((min(i, j), max(i, j)))
    return found


def whole(points, places):
    """Points as whole numbers of 10^-7 degrees, first rounded to `places` decimals, repeats in a row dropped."""
    out = []
    for p in points:
        q = round(round(p["lon"], places) * 1e7), round(round(p["lat"], places) * 1e7)
        if not out or q != out[-1]:
            out.append(q)
    return out


def twice_area(ring):
    """Twice what a closed ring of whole-number points encloses, by its direction."""
    x, y = ring[0]
    return sum((a[0] - x) * (b[1] - y) - (b[0] - x) * (a[1] - y) for a, b in zip(ring, ring[1:]))


# How far a repair may move a corner, in units of 10^-7 degrees (about 1 cm).
MEND_REACH = 6


def mended(points):
    """A way's points as the cells store them, repaired where its closed outline touches or crosses itself.

    Rooms and walls traced in detail come back to the same corner (a wall meeting a wall), or cross by a
    centimetre; rounding to 10 cm folds thin walls too. Such a shape has no clear inside, and may fill wrongly or
    not at all. First OSM's own precision is tried, then the corners at fault are moved apart, each by at most
    MEND_REACH. A line drawn out and back becomes the plain line, and an outline traced round twice is taken once. A
    fault that needs more than that, or a repair that would shrink the shape, raises: it is a mapping mistake to look
    at, not to paper over. OpenStreetMap itself is never changed."""
    if len(points) % 2 and points == points[::-1]:
        return rounded(points[:len(points) // 2 + 1])
    if len(points) < 4 or points[0] != points[-1]:
        return rounded(points)
    ring = whole(points, 6)
    if len(ring) > 3 and not self_contacts(ring) and (out := stored(points)) == rounded(points):
        return out
    ring = whole(points, 7)
    if len(ring) < 4:
        return rounded(points)
    lap = (len(ring) - 1) // 2
    if lap > 2 and ring[:lap] == ring[lap:-1]:
        ring = ring[lap:]
    faults, original, count = self_contacts(ring), list(ring), len(ring) - 1
    enclosed = abs(twice_area(ring))
    while faults:
        at_fault = sorted({n % count for pair in faults for i in pair for n in (i, i + 1)})
        # One corner first; where that can't help, a whole side.
        for groups in ([(k,) for k in at_fault], [(i, (i + 1) % count) for i in sorted({i for pair in faults for i in pair})]):
            best = None
            for corners in groups:
                sides = {n % count for k in corners for n in (k - 1, k)}
                kept = {pair for pair in faults if not sides & set(pair)}
                for dx, dy in MEND_STEPS:
                    trial = list(ring)
                    for k in corners:
                        trial[k] = original[k][0] + dx, original[k][1] + dy
                    trial[-1] = trial[0]
                    left = kept | self_contacts(trial, only=sides)
                    score = len(left), dx * dx + dy * dy
                    if best is None or score < best[0]:
                        best = score, trial, left
            if best[0][0] < len(faults):
                break
        else:
            # Two sides that truly cross: the stretch between them was traced the wrong way round.
            turned = [(self_contacts(t), t, u) for t, u in (
                (r[:i + 1] + r[i + 1:j + 1][::-1] + r[j + 1:], o[:i + 1] + o[i + 1:j + 1][::-1] + o[j + 1:])
                for r, o in ((ring, original),) for i, j in sorted(faults))]
            left, trial, turned_original = min(turned, key=lambda t: len(t[0]))
            if len(left) >= len(faults):
                raise ValueError(f"outline can't be repaired by moving its corners {MEND_REACH} cm")
            ring, faults, original = trial, left, turned_original
            continue
        _, ring, faults = best
    if abs(twice_area(ring)) < enclosed * 0.8:
        raise ValueError("outline can't be repaired without flattening it")
    return [{"lat": y / 1e7, "lon": x / 1e7} for x, y in ring]


MEND_STEPS = [(dx, dy) for dx in (-6, -3, -2, -1, 0, 1, 2, 3, 6) for dy in (-6, -3, -2, -1, 0, 1, 2, 3, 6)
              if dx * dx + dy * dy <= MEND_REACH ** 2]


# Misspelt names in OpenStreetMap that would reach a label ("Gate 1 · Terminl 8"), corrected
# here until they're fixed upstream: (type, id) -> name.
NAME_FIXES = {
    ("way", 284907690): "Terminal 8",  # JFK, the west half of Terminal 8's outline
    # Rooms OSM names after the person who works there keep the room's own label only: Lehigh's Health, Science,
    # and Technology Building, and Tarrant County College Southeast (batch 25).
    ("way", 1349060348): "Office L139",
    ("way", 1349060349): "Office L137",
    ("way", 1349060350): "Office L136",
    ("way", 1349060351): "Office L134",
    ("way", 1349060352): "Lab L132",
    ("way", 1349060353): "Office L138",
    ("way", 1349060354): "Office L116",
    ("way", 1349060355): "Office L122",
    ("way", 1349060370): "Office L115",
    ("way", 1349060371): "Office L128",
    ("way", 1349069875): "Research Area",
    ("way", 1349069878): "Research Area",
    ("way", 1349069879): "Research Area",
    ("way", 1349069882): "Research Area",
    ("way", 1349573933): "Research Area",
    ("way", 1349573935): "Research Area",
    ("way", 1349573936): "Research Area",
    ("way", 1430445188): "Office 139",
    ("way", 1430445189): "Office 138",
    ("way", 1430445211): "Office 132",
    ("way", 1430445212): "Office 134",
    ("way", 1430445213): "Office 118",
    ("way", 1430445214): "Office 117",
    ("way", 1430445215): "Office 122",
    ("way", 1430445216): "Office 124",
    ("way", 1430464727): "Office 175",
    ("way", 1430464728): "Office 111",
    ("way", 1430752349): "Office 137",
    ("way", 1430752352): "Office 171",
    ("way", 1431811877): "Office 224",
    ("way", 1431811878): "Office 222",
    ("way", 1431811879): "Office 218",
    ("way", 1431811904): "Office 217",
    ("way", 1431811909): "Office 234",
    ("way", 1431811910): "Office 232",
    ("way", 1431811911): "Office 239",
    ("way", 1431811912): "Office 238",
    ("way", 1431811913): "Research Area 236",
    ("way", 1431811915): "Research Area 270",
    ("way", 1431811916): "Office 272",
    ("way", 1431811918): "Office 273",
    ("way", 1431811919): "Office 274",
    ("way", 1431811921): "Research Area",
    ("way", 1431816683): "Research Area",
    ("way", 1431816684): "Research Area 270",
    ("way", 1433315397): "Office 003",
    ("way", 1433315408): "Office 005",
    ("way", 1433315409): "Office 004",
    ("way", 1433315411): "Office 002",
    ("way", 1444728313): "SE03.1313D",
    ("way", 1444728314): "SE03.1313C",
    ("way", 1444728316): "SE03.1313B",
    # Tarrant again: inside the college, a label doesn't need to say it's the college's.
    ("way", 1442881893): "Gym",
    ("way", 1443532023): "Toro's Food Pantry",
    ("way", 1443532436): "Bookstore",
    ("way", 1443542141): "Learning Commons (First Floor)",
    ("way", 1444275265): "Main Commons Hall",
    ("way", 1444305491): "Learning Commons (Second Floor)",
}

# Floors OSM states wrongly, found by the 2026-11-28 floor audit (a gate on a different floor from
# every gate, shop and room within 40 m, and from 80%+ of its concourse's gates within 150 m).
# Checked against the venue's own OSM mapping only. Applied at fetch time; `apply_level_fixes`
# rewrites the cells already built. The app applies the same table to what it decodes, live Overpass
# answers included (`OverpassIndoorResponse.Element.levelFixes`): keep the two in step.
LEVEL_FIXES = {
    ("node", 2412802669): "1",   # DEN gate C31: on 2; Concourse C's gates and shops around it are on 1
    ("node", 6150664643): "0",   # Coors Field, Famous Dave's by section 149: on 20; its three neighbours there are on 0
    ("node", 13522893199): "1",  # ORD gate L28: on 0; the L concourse's rooms and gates around it are on 1
    # UT Dallas Student Union, tagged 2 before the building was mapped: all four stand in its later floor 1
    # outline (way 1283496033), the three eateries in that floor's room 2.208. The union has two floors.
    ("node", 6823899928): "1",   # Firehouse Subs
    ("node", 6831403373): "1",   # TeaCo
    ("node", 6831403374): "1",   # The Halal Shack
    ("way", 1210809184): "1",    # the corridor by them
    # Life Science Building, Bowling Green: room 513 on 3. Its other room 513 and every 5xx room are on 4.
    ("node", 4003375295): "4",
}


def apply_level_fixes(elements):
    """LEVEL_FIXES on compacted elements, in place; how many changed."""
    changed = 0
    for e in elements:
        fixed = LEVEL_FIXES.get((e.get("type"), e.get("id")))
        tags = e.get("tags") or {}
        if fixed and "level" in tags and tags["level"] != fixed:
            tags["level"] = fixed
            changed += 1
    return changed


# OSM tags whose value came from a source we can't use, left out of our cells for good.
# The Newport garages' floor counts are from changesets 71746067 and 71746334: asked for a source,
# the mapper said they were mainly counted on Google's 3D aerials (the changeset's discussion).
DROPPED_TAGS = {
    ("way", 27110670): ("building:levels",),   # West Garage, Jersey City
    ("way", 331072219): ("building:levels",),  # Newport River Market Garage
    ("way", 403420233): ("building:levels",),  # the unnamed garage by them
    # Hospital parking by The Outlets at Orange: changeset 149932878 set these from UCI's campus maps.
    ("way", 184314146): ("access",),
    ("way", 289663954): ("amenity", "parking"),
    # Cedar Point Center's staircase, whose number read as a room "2" and gave the basement a floor button.
    ("way", 413177047): ("ref",),
}


def drop_tags(elements):
    """DROPPED_TAGS on compacted elements, in place; how many tags went."""
    return sum((e.get("tags") or {}).pop(key, None) is not None
               for e in elements for key in DROPPED_TAGS.get((e.get("type"), e.get("id")), ()))


# The buildings on a mall's property line, where that line is its outline. Without them the app washes the whole site, parking
# included, as one flat floor. OpenStreetMap tags them as plain buildings, so nothing asks for them. In our
# cells they are `shop=vacant` with no floor: the app draws that as a bare floor shape on every level, with
# no name, pin or floor of its own. `shop=mall` would make each one with a few stores a venue of its own.
SITE_BUILDINGS = {
    *(("way", i) for i in (654084445, 780062785, 653282751, 653282242, 653282757)),  # Carlsbad Premium Outlets
    *(("way", i) for i in (156217117, 156217118, 156217120, 156217122, 156217124, 156217125, 156217126,  # The Outlets at Orange
                           156217127, 156217128, 156217129, 156217130, 156217131, 156217133, 156240528, 380036002,
                           593531979, 593531980, 593532543, 1023699148)),
    *(("way", i) for i in (214626837, 214626838, 214626839, 214626840, 257087742, 257087760)),  # Natick Mall
    *(("way", i) for i in (693356303, 693356304, 414038033, 414038326, 414038463, 414038642, 414038757)),  # Platform Culver City
    *(("way", i) for i in (130453294, 130453299, 130453303, 130453304, 130453313)),  # Meadows on the Parkway
    *(("way", i) for i in (82956857, 1039544381, 1443017709, 1443017711)),  # Lake Washington Square
    *(("way", i) for i in (664013092, 664013093, 664013094, 664013095, 664013096, 664013099, 664013100,
                           664013101, 664013102, 664013103, 664013104, 664013105, 666024321, 666024378,
                           666024379, 666024381, 666024385, 666024386, 681544140, 1046043252, 1125075325,
                           1125075326, 1242379137, 1571863024)),  # The Village at Meridian
    *(("way", i) for i in (264439947, 290490907, 290490909, 294719876, 435378756, 435512717, 435809102,
                           436033478, 436037347, 436037348, 436037349, 436040441, 436106829, 436110221,
                           522639546)),  # The Palms at Town & Country
    *(("way", i) for i in (113082110, 113082131, 430128614, 430272734, 539937223, 539937224, 658588896,
                           1171003604, 1171009390)),  # Brambleton Town Center
    *(("way", i) for i in (96467653, 96467655, 96467656, 254303343, 254303344, 254303348, 254303350, 254303352,
                           254304080, 254304082, 254304083, 254304088, 254304097, 254304099, 254304100,
                           254304115, 254304116, 254304118)),  # The Crossroads Carmel
    *(("way", i) for i in (50855114, 236147810, 236147811, 236147812, 236147814, 238905491, 286834331,
                           651565535, 651565537, 672565804, 744388734)),  # Camino Real Marketplace
    *(("way", i) for i in (446147605, 446147606, 446147607, 446147608, 446147609, 446147610, 446147611,
                           446147612, 607823907, 607823912, 611689858)),  # Villa Park Town Center
    *(("way", i) for i in (129081203, 129081204, 129081223, 129081224, 129081225)),  # Milpitas Square
    *(("way", i) for i in (688035322, 688035323, 1021404240, 1027596495, 1027596496, 1027596497, 1027596498,
                           1050958660, 1050958661, 1050961153, 1050961154, 1050961157, 1051759719, 1051759720,
                           1051759723, 1057036169, 1057088998, 1057088999)),  # Danville Town & Country
    *(("way", i) for i in (138516357, 138516376, 138516511, 138516513, 138516516, 138516517, 138516519,
                           367718775, 367718776)),  # The Arbors
    *(("way", i) for i in (138515808, 138515811, 138515814, 138515817, 138515819, 138515823, 138515824,
                           138515831, 138515832, 138515833, 138516355, 138516372, 138516381, 344003539,
                           344003540)),  # The Orchard
    *(("way", i) for i in (138516509, 138516512, 138516514, 138516518, 1179704496, 1179886736, 1179886739,
                           1179886741)),  # Lake Forest Marketplace
    *(("way", i) for i in (558871100, 558871101, 1312602655, 1312602656, 1582411381)),  # Seabrook Commons
    *(("way", i) for i in (315255689, 315255690, 315255691, 315255693, 315255694, 550367728, 550367729,
                           1206321106)),  # City Square Center
    *(("way", i) for i in (31802128, 31808054, 31808516, 921827423)),  # Ruffin Village
    *(("way", i) for i in (279427548, 310337092, 435387718, 435541740, 435732812, 645106605, 645106609,
                           1138500299, 1347162737)),  # Flagler Park Plaza
    *(("way", i) for i in (369610899, 369610901, 868508311, 1155641283, 1233227187, 1236019795, 1236019804,
                           1236146018, 1236146025, 1236156052, 1554819196)),  # Downtown Crown
    ("relation", 17072323),  # LA Fitness, Downtown Crown, with no floor in OpenStreetMap
    *(("way", i) for i in (431020336, 431020388, 1467550631)),  # Royal Plaza
    *(("way", i) for i in (426938165, 1091883655, 1091883656, 1091883657, 1091883658, 1598494962)),  # Pilgrim Shopping Plaza
    *(("way", i) for i in (833536576, 968231211, 968231213)),  # Granite Hill Shoppes
    *(("way", i) for i in (435745188, 435745189)),  # Pinecrest Village Plaza
    *(("way", i) for i in (46903490, 46903491, 46903492, 46903497, 107437117, 107437174)),  # Alhambra Courtyard
    *(("way", i) for i in (47328802, 479263499)),  # Westminster Colony Plaza
    *(("way", i) for i in (461831283, 461831475, 461831731, 473049113)),  # Creekside Village Calabasas
    *(("way", i) for i in (430541367, 430541432, 430541453)),  # Boulevard Shops
    *(("way", i) for i in (421580310, 421580311, 421580511)),  # Shoppes at Questover
    *(("way", i) for i in (362331348,)),  # Stratham Plaza
    *(("way", i) for i in (205774894, 205774895)),  # The Marketplace
    *(("way", i) for i in (133530470, 133530475, 622589926)),  # Magnolia Shopping Center
    *(("way", i) for i in (131525341, 131525342, 623186890, 623189267, 623191540, 623195780, 662532839)),  # Turnpike Shopping Center
}


# Anchors and wings mapped as buildings of their own against the one tagged as the mall: outline -> what shares a wall with
# it. They are joined into that outline, so the mall stays one enclosed floor and its places in them belong to it (#211).
# Hotels, offices, apartments and stations that only adjoin a mall aren't part of it. Left as they were for their sources:
# Mall of America, Washington Square, Briarwood, Pheasant Lane and Staten Island Mall (edits citing the mall's map or directory),
# Galleria Dallas (Nearmap), Deerbrook (Lyft), Hillsdale's west wing (the mall's map) and Westfield Valley Fair (a point's history
# can't be read).
MALL_WINGS = {
    ("way", 86300551): (86300605, 86300591, 86300428),  # Woodbridge Center: Boscov's, JCPenney, Macy's
    ("way", 347678229): (93627313, 347678216),  # Provo Towne Centre: Target, JCPenney
    ("way", 30991218): (547363033, 547363032),  # Glenbrook Square: JCPenney, Macy's
    ("way", 55881881): (274205545, 274205546, 274437309, 100224489, 100224488),  # Promenade Temecula: Macy's twice, JCPenney
    ("way", 865550856): (904932788,),  # Santa Rosa Plaza: Macy's
    ("way", 962423788): (962423796, 962423798, 962423804, 962423794),  # Arbor Place: Macy's, Dillard's, Belk, JCPenney
    ("way", 158364486): (158364489, 158364502, 158364497),  # Southland Center: Best Buy, Macy's, JCPenney
    ("way", 431115604): (431116119, 51097120, 431115760, 533114351),  # Northridge: Dick's, Macy's twice, JCPenney
    ("way", 1303160865): (1303160860, 1303160861, 1303160863, 1303160862),  # Park Meadows: Nordstrom, Macy's, JCPenney, Dillard's
    ("way", 39385925): (448056540, 533177809),  # Tysons Corner Center: Macy's, Nordstrom
    ("relation", 6592191): (443471390, 442823901),  # Del Amo Fashion Center: Nordstrom and a wing
    ("way", 859582633): (1552165576,),  # Westfield Galleria at Roseville: JCPenney
    ("way", 147464693): (147464704,),  # Memorial City Mall: Target
    ("way", 113922122): (113922123, 113922120),  # Jordan Creek: the cinema, Dillard's
    ("way", 350698272): (350698303, 350698265, 350698273),  # Springfield Town Center: Macy's, a wing, Target
    ("way", 142209838): (142209842, 245672586, 245672585, 142209840, 142210869, 142209829),  # Columbia: three wings, Nordstrom, Macy's, JCPenney
    ("way", 1154799336): (1154679769, 147001452),  # Stonestown Galleria
    ("way", 158621310): (103872355, 103872358),  # Hillsdale: Macy's, Nordstrom
    ("relation", 7063133): (737385973,),  # Westfield Plaza Bonita: AMC
    ("way", 27904378): (1098055930, 1098055929),  # Walden Galleria: Macy's, JCPenney
    ("way", 1457021307): (366022879, 366023945, 366022379),  # Flatiron Crossing: Dick's, a wing, Dillard's
    ("way", 168151050): (168150723, 168151048),  # Fairlane Town Center: Macy's, JCPenney
    ("way", 91089166): (447784651, 447784648),  # Tysons Galleria: Neiman Marcus, Saks Fifth Avenue
    ("way", 96764486): (96764489,),  # CF Polo Park
}


WINGS = {i for wings in MALL_WINGS.values() for i in wings}


def join_wings(elements):
    """Each MALL_WINGS outline with its wings joined on, as copies. Raises when a wing is missing or doesn't touch:
    a mall mustn't quietly lose its anchors on a refresh."""
    found = {(e["type"], e["id"]): e for e in elements}
    if not (wanted_here := [key for key in MALL_WINGS if key in found]):
        return elements
    from shapely.geometry import Polygon
    from shapely.ops import unary_union
    from indoor_prune import outline_rings
    out = dict(found)
    for key in wanted_here:
        def polygon(element):
            k = math.cos(math.radians(at[0]))
            shapes = [Polygon([((lon - at[1]) * k * 111_320, (lat - at[0]) * 111_320) for lat, lon in ring]).buffer(0)
                      for ring in outline_rings(element)]
            return unary_union(shapes)
        at = outline_rings(found[key])[0][0]
        missing = [i for i in MALL_WINGS[key] if ("way", i) not in found]
        if missing:
            raise ValueError(f"{key}: wings {missing} are gone from OpenStreetMap")
        whole_mall = unary_union([polygon(found[key])] + [polygon(found[("way", i)]) for i in MALL_WINGS[key]])
        if whole_mall.geom_type != "Polygon":  # walls drawn a hair apart
            whole_mall = whole_mall.buffer(0.8, join_style="mitre").buffer(-0.8, join_style="mitre")
        if whole_mall.geom_type != "Polygon":
            raise ValueError(f"{key}: a wing doesn't touch the mall")
        k = math.cos(math.radians(at[0]))
        ring = [{"lat": round(y / 111_320 + at[0], 7), "lon": round(x / (111_320 * k) + at[1], 7)}
                for x, y in whole_mall.exterior.simplify(0.05).coords]
        mall = {**found[key]}
        if key[0] == "way":
            mall["geometry"] = ring
        else:
            mall["members"] = [{"type": "way", "role": "outer", "geometry": ring}]
        out[key] = mall
    return list(out.values())


def is_site_building(element):
    return (element["type"], element["id"]) in SITE_BUILDINGS


# Named places with a floor that OSM tags with neither `shop` nor `amenity`: gyms, arcades, clinics, repair
# shops and offices the public visits. Everything downstream reads those two keys, so `compact` files the
# place under `amenity`. Company offices stay out.
SERVICE_TAGS = {
    "leisure": {"fitness_centre", "amusement_arcade", "miniature_golf", "bowling_alley", "escape_game", "sauna",
                "dance", "indoor_play", "trampoline_park", "sports_centre", "ice_rink", "adult_gaming_centre"},
    "healthcare": None, "craft": None,
    "office": {"government", "university", "educational_institution", "association", "ngo", "charity", "yes"},
    "tourism": {"information"},
}
# A college's Financial Aid or research lab is an office OSM maps as a room. Kept outside malls only (`in_mall`):
# there it is a financial adviser.
ROOM_OFFICES = {"financial", "research"}
# Desks and screens that answer a visitor. Notice boards, posted maps and signposts aren't places.
INFORMATION_KINDS = {"office", "visitor_centre", "terminal"}


def in_mall(element):
    """Whether any of it is inside a mall's area."""
    return any(s <= p["lat"] <= n and w <= p["lon"] <= e for s, w, n, e in MALLS.values() for p in points(element))


def service_kind(tags):
    """The `amenity` a floored place gets from its leisure, healthcare, craft, office or tourism tag, or None."""
    if (not tags.get("name") or not {"level", "repeat_on"} & tags.keys()
            or {"shop", "amenity", "aeroway", "highway", "railway", "public_transport", "room"} & tags.keys()
            or tags.get("access") in ("private", "no", "permit")
            or (tags.get("craft") == "electronics_repair" and tags.get("indoor") == "yes")):
        return None
    if tags.get("tourism") == "information" and tags.get("information") not in INFORMATION_KINDS:
        return None
    if tags.get("indoor") == "room" and tags.get("office") in ROOM_OFFICES:
        return tags["office"]
    for key, kinds in SERVICE_TAGS.items():
        value = tags.get(key)
        if value and value != "no" and (kinds is None or value in kinds):
            return "clinic" if key == "healthcare" else key if value == "yes" else value
    return None


# Malls whose OSM floors are the signs' own letters: outline -> tag -> level.
SIGNED_LEVELS = {
    ("way", 1051651764): {"LL": "0", "UL": "1"},  # Wolfchase Galleria: two floors, tagged Lower and Upper Level
}


def read_signed_levels(elements):
    """SIGNED_LEVELS for what stands inside each outline, as copies: cells are cut from one shared answer."""
    from indoor_inventory import centre
    from indoor_prune import in_ring, outline_rings
    found = [(outline_rings(e), SIGNED_LEVELS[(e["type"], e["id"])]) for e in elements
             if (e["type"], e["id"]) in SIGNED_LEVELS]
    out = []
    for e in elements:
        level = (e.get("tags") or {}).get("level")
        for rings, floors in found:
            point = level in floors and centre(e)
            if point and any(in_ring(point, ring) for ring in rings):
                e = {**e, "tags": {**e["tags"], "level": floors[level]}}
        out.append(e)
    return out


def is_latin(name):
    """Whether somebody who reads English can read it. Where not, `name:en` comes along for the app."""
    return all("LATIN" in unicodedata.name(c, "") for c in name if c.isalpha())


def is_vacant(tags):
    """A unit nobody is in: `shop=vacant` (its name is the last tenant's) or a room named "Empty".
    "Closed" is a clothes brand. Keep in step with `isVacant` in Waypoint/Models/IndoorMap.swift."""
    return ("shop" in tags or "indoor" in tags) and (
        tags.get("shop") == "vacant" or tags.get("name", "").lower() in ("empty", "vacant", "leerstand"))


def sanitize_levels(elements):
    """Drops what has an unreadable floor. A terminal, station or mall outline loses only the tag:
    its own floor isn't a plan floor, and without the outline its venue has no plan. The elements
    are copied, not changed: overlapping cells are cut from one shared Overpass response."""
    from indoor_inventory import classify
    kept = []
    for element in elements:
        tags = element.get("tags") or {}
        for key in ("level", "repeat_on"):
            if key not in tags:
                continue
            value = clean_level(tags[key])
            if value is None:
                if classify(element) != "footprint" and (element["type"], element["id"]) not in VENUE_OUTLINES:
                    break
                tags = {k: v for k, v in tags.items() if k != key}
                element = {**element, "tags": tags}
            elif value != tags[key]:
                tags = {**tags, key: value}
                element = {**element, "tags": tags}
        else:
            kept.append(element)
    return kept


def compact(element, *, mall_rings=()):
    """Only what the app decodes: type, id, kept tags, geometry or point, outline members."""
    tags = {k: v for k, v in (element.get("tags") or {}).items() if k in KEEP_TAGS}
    raw = element.get("tags") or {}
    # Explicit room=* polygons also occur without indoor=room. Do not turn
    # unrelated unit numbers, open lines or elevators into store polygons.
    if ("level" in tags or "repeat_on" in tags) and tags.get("access") not in ("private", "no", "permit"):
        room = tags.get("room")
        if room in ("toilet", "toilets", "bathroom"):
            tags.setdefault("amenity", "toilets")
        ring = element.get("geometry") or []
        if (room and room not in ("no", "elevator", "stairs") and "highway" not in tags
                and ((len(ring) >= 4 and ring[0] == ring[-1]) or
                     (element["type"] == "relation" and tags.get("type") == "multipolygon"))):
            tags.setdefault("indoor", "room")
    # A department's point is often tagged as its own room too. Only an area drawn as a room already shows.
    service = service_kind({k: v for k, v in raw.items() if k != "room"} if element["type"] == "node" else raw)
    if service in ROOM_OFFICES and in_mall(element):
        service = None
    if service:
        tags["amenity"] = service
    for key in DROPPED_TAGS.get((element["type"], element["id"]), ()):
        tags.pop(key, None)
    if is_site_building(element):
        tags = {"building": tags.get("building", "yes"), "shop": "vacant"}
    if airport_service(raw):
        for key in ("location", "source", "description"):
            if key in raw and (key != "description" or raw[key] == "Airport security checkpoint"):
                tags[key] = raw[key]
    if raw.get("name:en") and not is_latin(raw.get("name", "")):
        tags["name:en"] = raw["name:en"]
    tags.update(VENUE_OUTLINES.get((element["type"], element["id"]), (None, {}))[1])
    fixed = NAME_FIXES.get((element["type"], element["id"]))
    if fixed and "name" in tags:
        tags["name"] = fixed
    level = LEVEL_FIXES.get((element["type"], element["id"]))
    if level and "level" in tags:
        tags["level"] = level
    if is_vacant(tags):
        tags.pop("name", None)
        tags.pop("name:en", None)
    kind = element["type"]
    if not tags or not wanted(kind, tags):
        # Preserve an unassigned store polygon for inventory. Its floor remains
        # unknown. Avoid pulling unrelated street shops into the indoor bundle.
        from indoor_inventory import FOOD, centre
        unit = (tags.get("shop") or tags.get("room") or raw.get("unit")
                or tags.get("amenity") in FOOD or tags.get("amenity") in ("cinema", "toilets"))
        if not (mall_rings and unit and kind != "node"
                and (raw.get("unit") or not {"level", "repeat_on"} & tags.keys())
                and tags.get("access") not in ("private", "no", "permit")):
            return None
        from indoor_prune import in_ring, outline_rings
        rings = outline_rings(element)
        # Anchor stores often share the outer wall. Use the inventory's
        # center test instead of requiring every wall vertex to be inside.
        center = centre(element)
        if not rings or not center or not any(in_ring(center, mall) for mall in mall_rings):
            return None
    if raw.get("unit") and kind != "node":
        tags["unit"] = raw["unit"]
    out = {"type": kind, "id": element["id"], "tags": tags}
    if kind == "node":
        out["lat"], out["lon"] = round(element["lat"], 6), round(element["lon"], 6)
    elif kind == "way":
        if len(element.get("geometry") or []) < 2:
            return None
        try:
            out["geometry"] = mended(element["geometry"])
        except ValueError as error:
            print(f"  way {element['id']}: {error}", file=sys.stderr)
            out["geometry"] = rounded(element["geometry"])
        # Preserve exact gate-to-bridge topology without treating the bridge level as a gate floor.
        if tags.get("aeroway") == "jet_bridge" and element.get("nodes"):
            out["nodes"] = element["nodes"]
    else:
        members = [{"role": m.get("role") or "", "geometry": stored(m["geometry"])}
                   for m in element.get("members") or []
                   if m.get("type") == "way" and m.get("geometry") and None not in m["geometry"]]
        if not members:
            return None
        out["members"] = members
    return out


def points(element):
    if element["type"] == "node":
        return [element]
    if element["type"] == "way":
        return element["geometry"]
    return [p for m in element["members"] for p in m["geometry"]]


def touches(element, box):
    s, w, n, e = box
    pts = points(element)
    return not (max(p["lat"] for p in pts) < s or min(p["lat"] for p in pts) > n
                or max(p["lon"] for p in pts) < w or min(p["lon"] for p in pts) > e)


def overpass(q, timeout=180):
    body = ("data=" + urllib.parse.quote(q, safe="")).encode()
    for attempt in range(5):
        for endpoint in ENDPOINTS:
            try:
                req = urllib.request.Request(endpoint, data=body, headers={"User-Agent": USER_AGENT})
                data = json.loads(urllib.request.urlopen(req, timeout=timeout).read())
                # Any remark means Overpass stopped early (time or memory): the answer is partial.
                if "elements" not in data or "remark" in data:
                    raise ValueError(data.get("remark", "no elements"))
                return data["elements"]
            except Exception as error:
                print(f"  {endpoint.split('/')[2]} failed: {error}", file=sys.stderr)
        pause = min(120, 10 * 2 ** attempt)
        print(f"  all servers busy; waiting {pause}s", file=sys.stderr)
        time.sleep(pause)
    return None


def fetch_osm_api(row, col):
    """The cell straight from api.openstreetmap.org, reshaped into what Overpass would have sent.

    The Overpass servers are run by volunteers and can all be down at once (they were for two
    days in November 2026). OpenStreetMap's own API always answers for a box this small. A
    terminal relation reaching outside the box is completed with /relation/<id>/full.
    """
    import xml.etree.ElementTree as ET
    s, w, n, e = cell_box(row, col)

    def get(path):
        # The API answers 429 when a client asks too fast, and 509/503 when it is busy: wait as
        # long as it says (Retry-After) or back off, rather than write a cell with a part missing.
        req = urllib.request.Request("https://api.openstreetmap.org/api/0.6/" + path, headers={"User-Agent": USER_AGENT})
        for attempt in range(6):
            try:
                return ET.fromstring(urllib.request.urlopen(req, timeout=120).read())
            except urllib.error.HTTPError as error:
                if error.code not in (429, 503, 509) or attempt == 5:
                    raise
                wait = error.headers.get("Retry-After")
                pause = min(300, float(wait) if wait and wait.isdigit() else 15 * 2 ** attempt)
                print(f"  api.openstreetmap.org {error.code}; waiting {pause:.0f}s", file=sys.stderr)
                time.sleep(pause)

    try:
        roots = [get(f"map?bbox={w:.6f},{s:.6f},{e:.6f},{n:.6f}")]
    except Exception as error:
        print(f"  api.openstreetmap.org failed: {error}", file=sys.stderr)
        return None

    def tags(el): return {t.get("k"): t.get("v") for t in el.findall("tag")}

    for rel in roots[0].findall("relation"):
        if wanted("relation", tags(rel)):
            try:
                roots.append(get(f"relation/{rel.get('id')}/full"))
            except Exception as error:
                # The cell is still written, but without the "landside" (complete) flag, so the
                # app tops it up from Overpass instead of trusting it.
                INCOMPLETE.add((row, col))
                print(f"  relation {rel.get('id')} incomplete: {error}", file=sys.stderr)
    nodes, ways, elements, seen = {}, {}, [], set()
    for root in roots:
        for node in root.findall("node"):
            nodes[node.get("id")] = {"lat": float(node.get("lat")), "lon": float(node.get("lon")), "tags": tags(node)}
        for way in root.findall("way"):
            ways[way.get("id")] = (way, [r.get("ref") for r in way.findall("nd")])
    for nid, node in nodes.items():
        if node["tags"] and ("node", nid) not in seen:
            seen.add(("node", nid))
            elements.append({"type": "node", "id": int(nid), "lat": node["lat"], "lon": node["lon"], "tags": node["tags"]})

    def geometry(wid):
        refs = ways[wid][1]
        pts = [nodes[r] for r in refs if r in nodes]
        return [{"lat": p["lat"], "lon": p["lon"]} for p in pts] if len(pts) == len(refs) else None

    for wid, (way, _) in ways.items():
        t, geo = tags(way), geometry(wid)
        if t and geo and ("way", wid) not in seen:
            seen.add(("way", wid))
            elements.append({"type": "way", "id": int(wid), "geometry": geo, "tags": t,
                             "nodes": [int(r) for r in ways[wid][1]]})
    for root in roots:
        for rel in root.findall("relation"):
            if ("relation", rel.get("id")) in seen:
                continue
            seen.add(("relation", rel.get("id")))
            members = [{"type": "way", "role": m.get("role") or "", "geometry": geometry(m.get("ref"))}
                       for m in rel.findall("member") if m.get("type") == "way" and m.get("ref") in ways]
            members = [m for m in members if m["geometry"]]
            if members:
                elements.append({"type": "relation", "id": int(rel.get("id")), "members": members, "tags": tags(rel)})
    return elements


# Walls drawn as one line with loops inside them, joined by a stretch traced both ways: Lehigh's HST building, floor 1.
# Postpass gives back only the outside of such a way, so their corners are read from OpenStreetMap itself.
LOOPED_WALLS = {1430814054, 1431897870, 1432654577, 1432763970}


def restore_loops(elements, read=None):
    """Gives LOOPED_WALLS among Postpass's elements the corners OpenStreetMap has. Raises when it can't be read: a
    cell without the loops mustn't quietly replace one that has them."""
    def ask(way):
        request = urllib.request.Request(f"https://api.openstreetmap.org/api/0.6/way/{way}/full.json", headers={"User-Agent": USER_AGENT})
        return json.loads(urllib.request.urlopen(request, timeout=60).read())["elements"]

    for e in elements:
        if e["type"] == "way" and e["id"] in LOOPED_WALLS:
            found = (read or ask)(e["id"])
            at = {n["id"]: {"lat": n["lat"], "lon": n["lon"]} for n in found if n["type"] == "node"}
            e["geometry"] = [at[n] for w in found if w["type"] == "way" for n in w["nodes"]]
    return elements


POSTPASS = "https://postpass.geofabrik.de/api/interpreter"


def fetch_postpass(box):
    """The same elements from Postpass, Geofabrik's public database of OpenStreetMap: one quick answer
    for a whole venue, for when the Overpass servers are busy. It holds shapes and not node lists, so
    a gate counts as standing on a way when it is one of the way's points."""
    s, w, n, e = box
    outlines = " OR ".join(f"(osm_type = '{letter}' AND osm_id IN ({','.join(ids)}))" for letter, ids in (
        (letter, [str(oid) for kind, oid in [*VENUE_OUTLINES, *SITE_BUILDINGS, *(("way", i) for i in sorted(WINGS))] if kind == word]) for letter, word in (("W", "way"), ("R", "relation"))) if ids)
    parts = [f"SELECT osm_type AS kind, osm_id AS id, tags::text AS tags, ST_AsGeoJSON(geom, 7) AS shape FROM postpass_{table} "
             f"WHERE geom && ST_MakeEnvelope({w},{s},{e},{n},4326) AND ({outlines} OR tags ?| array['indoor','level','repeat_on','aeroway','railway',"
             f"'public_transport','amenity','leisure','room'] OR (osm_type <> 'N' AND tags ?| array['shop','unit']) OR tags->>'building' IN ('train_station','transportation','stadium'))"
             for table in ("point", "line", "polygon")]
    body = urllib.parse.urlencode({"options[geojson]": "false", "data": " UNION ALL ".join(parts)}).encode()
    for attempt in range(4):
        try:
            request = urllib.request.Request(POSTPASS, data=body, headers={"User-Agent": USER_AGENT})
            return restore_loops(postpass_elements(json.loads(urllib.request.urlopen(request, timeout=120).read())["result"]))
        except (OSError, ValueError, KeyError) as error:
            print(f"  postpass failed: {error}", file=sys.stderr)
            time.sleep(10 * (attempt + 1))
    return None


def postpass_elements(rows):
    """Postpass's rows as Overpass would give them."""
    at = lambda p: {"lat": p[1], "lon": p[0]}
    elements, gates = {}, {}
    for row in rows:
        tags, shape = json.loads(row["tags"]), json.loads(row["shape"])
        kind, places = {"N": "node", "W": "way", "R": "relation"}[row["kind"]], shape["coordinates"]
        out = {"type": kind, "id": row["id"], "tags": tags}
        if kind == "node":
            out.update(at(places))
            if tags.get("aeroway") == "gate":
                gates[tuple(places)] = row["id"]
        elif kind == "way":
            line = {"LineString": lambda c: c, "Polygon": lambda c: c[0], "MultiPolygon": lambda c: c[0][0],
                    "MultiLineString": lambda c: [p for part in c for p in part]}.get(shape["type"])
            if line is None:
                continue
            out["geometry"] = [at(p) for p in line(places)]
        else:
            polygons = {"Polygon": [places], "MultiPolygon": places}.get(shape["type"])
            if polygons is None:
                continue
            tags.setdefault("type", "multipolygon")          # its table of polygons leaves this out
            out["members"] = [{"type": "way", "role": "inner" if i else "outer", "geometry": [at(p) for p in ring]}
                              for polygon in polygons for i, ring in enumerate(polygon)]
        elements.setdefault((kind, row["id"]), out)
    for e in elements.values():
        if e["type"] == "way" and gate_way_kind(e["tags"]):
            if on := [gates[p] for p in ((q["lon"], q["lat"]) for q in e["geometry"]) if p in gates]:
                e["nodes"] = on
    return list(elements.values())


# Ways that say which floor a gate node on them is on: an indoor corridor, footway, room or area,
# or the jet bridge leading off the gate. Walls and building outlines don't.
def gate_way_kind(tags):
    if "level" not in tags or tags.get("indoor") == "wall":
        return None
    if tags.get("aeroway") == "jet_bridge":
        return "jet_bridge"
    if (tags.get("highway") == "corridor" or (tags.get("highway") == "footway" and "indoor" in tags)
            or tags.get("indoor") in ("corridor", "area", "room", "yes")):
        return "ways"
    return None


def record_gate_ways(elements):
    """Tags each gate with no floor with the floors of the ways it is a vertex of.

    A gate node is often a vertex of the indoor corridor or footway it opens onto, or of its jet
    bridge (MCO, MIA, SEA, SFO and BOS map them this way), and those ways carry a floor. Only the
    facts are recorded here, as `level:ways` (indoor ways) and `level:jet_bridge`, each a `;` list
    of single-floor ways' floors; `indoor_enrich.py` decides whether they settle the gate's floor.
    Done here because the cells keep no way's node list. A way on two floors says nothing.
    """
    import indoor_inventory as inv
    gates = {e["id"]: e for e in elements if e["type"] == "node" and (e.get("tags") or {}).get("aeroway") == "gate"
             and not inv.floors(e.get("tags") or {})}
    found = collections.defaultdict(lambda: collections.defaultdict(set))
    for e in elements:
        kind = e["type"] == "way" and gate_way_kind(e.get("tags") or {})
        if not kind:
            continue
        f = inv.floors(e["tags"])
        if len(f) != 1:
            continue
        for ref in set(e.get("nodes") or []):
            if ref in gates:
                found[ref][kind].add(f[0])
    for gid, kinds in found.items():
        tags = dict(gates[gid]["tags"])
        for kind, fl in kinds.items():
            tags["level:" + kind] = ";".join(level_text(f) for f in sorted(fl))
        gates[gid]["tags"] = tags


def level_text(value):
    return str(int(value)) if value == int(value) else str(value)


# Terminals no longer in use that OpenStreetMap still maps gate by gate: Lima's, shut in June 2025 when
# the new one opened, would add 26 gates nobody can board at to the directory.
CLOSED = [(-12.0275, -77.1100, -12.0205, -77.1065)]


# Single objects kept out of our cells.
# Way 626938188 (Cal Poly's Parking Structure 131) stays, though it was first drawn from "Cal Poly Planroom datasets"
# (changeset 62766159): a garage's outside shape, its corners adjusted in 2021, with nothing of the dining complex's inside.
LEFT_OUT = {
    ("way", 30731810),  # Danbury Fair's property line: the mall is drawn on its own building (VENUE_OUTLINES, #254)
    ("way", 1457886487),  # a named person's office, Good Shepherd Hyland Center
    ("way", 1283806609),  # parking beside Good Shepherd Hyland Center: an edit cites Lyft
    # Neighbors of batch 28's venues, no part of them. Beside the Wyndham Grand Pittsburgh: edits citing Lyft's
    # imagery and a downtown investment map. By the Shedd Aquarium: Soldier Field has a version nobody can read.
    ("way", 554742423), ("way", 226606698), ("way", 554734924), ("relation", 2947501), ("node", 4149829696),
    ("relation", 16699535),
    ("node", 10612824199),  # Party City, Flagler Park Plaza: the chain shut its stores in 2025
    ("node", 4499014496),   # Buybuy Baby, Flagler Park Plaza: the chain shut its stores by 2024
    ("node", 8672345751),   # Matador, The Village at Meridian: renamed from Google Maps
    ("node", 7962371383),   # Vegan Fusion, Meadows on the Parkway: its own mapper's note doubts it exists
    *(("way", i) for i in range(881174951, 881174960)),  # Villa Park: nine unnamed rooms, each on both floors
}


def is_left_out(element):
    return (element.get("type"), element.get("id")) in LEFT_OUT or is_closed(element)


def is_closed(element):
    """A gate, shop, room or terminal wholly inside a closed terminal."""
    tags = element.get("tags", {})
    if not (tags.get("aeroway") in ("gate", "terminal") or "indoor" in tags or "level" in tags):
        return False
    points = [element] if "lat" in element else element.get("geometry") or [
        p for m in element.get("members", []) for p in m.get("geometry") or []]
    points = [(p["lat"], p["lon"]) for p in points if p]
    return bool(points) and any(all(s <= a <= n and w <= b <= e for a, b in points) for s, w, n, e in CLOSED)


def write(row, col, elements, label):
    box = cell_box(row, col)
    original = len(elements)
    elements = sanitize_levels(read_signed_levels(elements))
    # A union fetch holds the whole mall; a cell fetched alone may not, and then says so.
    elements = join_wings(elements)
    if len(elements) != original:
        print(f"{label} {row},{col}: dropped {original - len(elements)} input features with invalid levels")
    record_gate_ways(elements)
    from indoor_prune import outline_rings
    mall_rings = [ring for e in elements if (e.get("tags", {}).get("shop") == "mall"
                  or VENUE_OUTLINES.get((e["type"], e["id"]), (None, {}))[1].get("shop") == "mall")
                  and e["type"] != "node" for ring in outline_rings(e)]
    kept = [c for c in (compact(e, mall_rings=mall_rings) for e in elements) if c and touches(c, box) and not is_left_out(c)]
    kept.sort(key=lambda c: ({"relation": 0, "way": 1, "node": 2}[c["type"]], c["id"]))
    # "landside": the cell answers the airport query too (parking, stations, pick-up), so the app
    # doesn't ask Overpass for it again when the cell happens to have none.
    header = {"version": 0.6, "generator": "Scripts/fetch_indoor_venues.py"}
    if (row, col) not in INCOMPLETE:
        header["landside"] = True
    data = json.dumps({**header, "elements": kept},
                      separators=(",", ":"), ensure_ascii=False).encode()
    (OUT / f"indoor_{row}_{col}.json").write_bytes(data)
    print(f"{row},{col}: {len(kept)} elements, {len(data) // 1024}KB  ({label})")


def needs(row, col, refresh):
    return refresh or not (OUT / f"indoor_{row}_{col}.json").exists()


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    refresh, osm_api, postpass = "--refresh" in sys.argv, "--osm-api" in sys.argv, "--postpass" in sys.argv
    OUT.mkdir(parents=True, exist_ok=True)
    areas = {**AIRPORTS, **MALLS, **STATIONS, **HALLS}
    done, touched = set(), set()
    for name, box in areas.items():
        if args and name not in args:
            continue
        todo = [rc for rc in cells_in(box) if needs(*rc, refresh)]
        done.update(cells_in(box))
        if not todo:
            continue
        touched.add(name)
        elements = None
        if not osm_api:
            # One request for the union of every cell's box.
            boxes = [cell_box(*rc) for rc in todo]
            union = (min(b[0] for b in boxes), min(b[1] for b in boxes), max(b[2] for b in boxes), max(b[3] for b in boxes))
            print(f"{name}: {len(todo)} cells", file=sys.stderr)
            elements = fetch_postpass(union) if postpass else overpass(query(union, timeout=170))
        for row, col in todo:
            cell_elements = elements if elements is not None else fetch_osm_api(row, col)
            if cell_elements is None:
                print(f"skip {row},{col} ({name})")
                continue
            write(row, col, cell_elements, name)
            if elements is None:
                time.sleep(2)
        time.sleep(3)
    for name, (lat, lon) in VENUES.items():
        if args and name not in args:
            continue
        row, col = cell(lat, lon)
        if (row, col) in done or not needs(row, col, refresh):
            continue
        done.add((row, col))
        touched.add(name)
        elements = None if osm_api else fetch_postpass(cell_box(row, col)) if postpass else overpass(query(cell_box(row, col)), timeout=60)
        if elements is None:
            elements = fetch_osm_api(row, col)
        if elements is None:
            print(f"skip {row},{col} ({name})")
            continue
        write(row, col, elements, name)
        time.sleep(2)
    if touched:
        import indoor_enrich
        indoor_enrich.enrich(touched, overture="--no-overture" not in sys.argv)
        # After enriching (an Overture name can make a floor named), over every venue: a rebuilt
        # cell can hold another venue's elements.
        import indoor_prune
        indoor_prune.prune()
        # The app ships only the core cells; the rest go to R2 (supabase/imports/publish_indoor.py).
        import indoor_bundle_core
        indoor_bundle_core.main()


if __name__ == "__main__":
    main()
