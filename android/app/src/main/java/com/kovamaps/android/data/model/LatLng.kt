package com.kovamaps.android.data.model

import kotlinx.serialization.Serializable

/** Plain coordinate, independent of the Maps SDK so the data layer stays testable on the JVM. */
@Serializable
data class LatLng(val latitude: Double, val longitude: Double)
