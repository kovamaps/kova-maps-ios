package com.kovamaps.android.ui.map

/**
 * Decides whether a place lookup's reply may still change the sheet.
 *
 * A lookup (place details, or matching a name and a pin to a real record) answers after a
 * network round trip. By then the person may have closed the card, picked another place,
 * opened directions or started a trip, and a late reply must not bring its card back.
 */
class PlaceLookupGuard {
    private var latest = 0

    /** Call when a lookup starts; a newer lookup makes every older one stale. */
    fun begin(): Int = ++latest

    /**
     * True when the reply to lookup [token] is still wanted.
     *
     * @param shownId the id of the place the lookup put on the card while it loaded, or null
     *   when it showed nothing and the sheet was left as [atStart].
     * @param current the sheet now.
     */
    fun accepts(token: Int, shownId: String?, atStart: Sheet, current: Sheet): Boolean {
        if (token != latest) return false
        // The card it opened must still be up, for the same place.
        if (shownId != null) return current is Sheet.PlaceDetail && current.place.id == shownId
        // It opened no card: nothing may have happened to the sheet meanwhile.
        return current == atStart
    }
}
