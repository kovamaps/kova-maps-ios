package com.kovamaps.android.ui.common

import java.time.LocalTime
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

/** Distance, duration and clock formatting shared by the sheets, the HUD and the assistant. */
object Format {
    fun usesMetric(locale: Locale = Locale.getDefault()): Boolean = when (com.kovamaps.android.data.store.SettingsRepository.units) {
        com.kovamaps.android.data.store.Units.METRIC -> true
        com.kovamaps.android.data.store.Units.IMPERIAL -> false
        com.kovamaps.android.data.store.Units.AUTO -> locale.country !in setOf("US", "LR", "MM")
    }

    /** Feet or metres up close, then miles or kilometres to one decimal, Apple's own rounding. */
    fun distance(meters: Double, metric: Boolean = usesMetric()): String {
        if (metric) {
            return if (meters < 1_000) "${Math.round(meters)} m" else String.format(Locale.getDefault(), "%.1f km", meters / 1_000)
        }
        val feet = meters * 3.28084
        return if (feet < 1_000) "${Math.round(feet / 10) * 10} ft" else String.format(Locale.getDefault(), "%.1f mi", meters / 1_609.344)
    }

    /** Short form for the HUD: "350 ft", "0.3 mi", "2 mi". */
    fun shortDistance(meters: Double, metric: Boolean = usesMetric()): String {
        if (metric) {
            return when {
                meters < 1_000 -> "${(Math.round(meters / 10) * 10).coerceAtLeast(10)} m"
                meters < 10_000 -> String.format(Locale.getDefault(), "%.1f km", meters / 1_000)
                else -> "${Math.round(meters / 1_000)} km"
            }
        }
        val feet = meters * 3.28084
        return when {
            feet < 1_000 -> "${(Math.round(feet / 10) * 10).coerceAtLeast(10)} ft"
            meters < 16_093 -> String.format(Locale.getDefault(), "%.1f mi", meters / 1_609.344)
            else -> "${Math.round(meters / 1_609.344)} mi"
        }
    }

    fun duration(seconds: Long): String {
        val minutes = Math.max(1L, Math.round(seconds / 60.0))
        if (minutes < 60) return "$minutes min"
        val h = minutes / 60
        val m = minutes % 60
        return if (m == 0L) "$h hr" else "$h hr $m min"
    }

    fun eta(secondsFromNow: Long): String =
        LocalTime.now().plusSeconds(secondsFromNow).format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))

    fun rating(value: Double): String = String.format(Locale.getDefault(), "%.1f", value)

    fun count(value: Int): String = when {
        value >= 1_000_000 -> String.format(Locale.getDefault(), "%.1fM", value / 1_000_000.0)
        value >= 1_000 -> String.format(Locale.getDefault(), "%.1fK", value / 1_000.0)
        else -> value.toString()
    }
}
