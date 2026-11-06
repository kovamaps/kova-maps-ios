# Mapbox feature ideas

Scope: Waypoint MB, especially NYC. These are product proposals, not claims about competitors' current capabilities.

| Idea | User value | Size | Risk |
| --- | --- | --- | --- |
| **Transit tradeoffs (chosen)** | Choose less walking or fewer transfers and see the extra scheduled minutes, rather than optimizing only arrival time. | M | Low: existing route alternatives only; omit unknown walking totals and label estimates. |
| Bridge/tunnel toll budget | Compare time saved against estimated toll costs before committing to a crossing. | M | Medium: toll schedules, vehicle class and discounts need dependable data. |
| Alternate-line watchlist | Watch the usual line and a backup together before leaving home. | M | Medium: direction matching and feed availability; never imply missing alerts mean good service. |
| Bus bunching indicator | Show when two arrivals are clustered and the following gap is long, helping riders choose whether to wait. | M | Medium: predictions fluctuate and must remain explicitly estimates. |
| Parked-car return timer | Save where the car is and set a personal reminder to return before a user-entered parking deadline. | S | Low: user enters the deadline; no claims about legal parking rules. |
| Walk instead? | Compare a direct walk with transit's full door-to-door estimate for short trips, including walking already required by transit. | M | Low–medium: another routing request and consistent departure-time assumptions. |

## Implementation boundary

Transit tradeoffs operates only in the Mapbox app's directions card. It ranks the alternatives already returned; it does not request new routes or promise accessibility. Transfer counts come from ride count. Walking totals use complete per-step segments, including the final walk, rather than the legacy display-leg list (which may omit that walk). Unknown walking totals remain unknown. The provider's original order breaks exact ties. Routing and navigation behavior outside explicit transit preference selection stays unchanged.
