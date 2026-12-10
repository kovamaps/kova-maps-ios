package com.kovamaps.android.data.geo

import com.kovamaps.android.data.model.LatLng

/** Where each regional data source applies. Boxes, as on iOS, so they take in strips of the neighbours, which answer empty. */
object ServiceRegion {
    /** Rough bounding box covering the five boroughs. */
    fun isWithinNYC(c: LatLng) = c.latitude in 40.47..40.93 && c.longitude in -74.28..-73.68

    fun isWithinFlorida(c: LatLng) = c.latitude in 24.40..31.01 && c.longitude in -87.65..-79.90

    /** The lower 48, Alaska, Hawaii and Puerto Rico, as four boxes. */
    fun isWithinUnitedStates(c: LatLng): Boolean {
        val lat = c.latitude
        val lon = c.longitude
        return (lat in 24.40..49.40 && lon in -125.00..-66.90) ||
            (lat in 51.00..71.50 && lon in -180.00..-129.90) ||
            (lat in 18.90..22.30 && lon in -160.30..-154.80) ||
            (lat in 17.80..18.60 && lon in -67.30..-65.20)
    }

    /**
     * Anywhere our own database has posted limits: Florida's and New York's own records, and the
     * main roads of every state from the federal highway inventory, so the whole country asks.
     */
    fun hasKovaSpeedLimits(c: LatLng) = isWithinUnitedStates(c)
}
