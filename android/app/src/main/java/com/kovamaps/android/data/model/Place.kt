package com.kovamaps.android.data.model

import kotlinx.serialization.Serializable
import java.time.DayOfWeek
import java.time.LocalTime
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

/** Google Places API (New) place record. Field names match the JSON so it decodes directly. */
@Serializable
data class Place(
    val id: String,
    val displayName: LocalizedText? = null,
    val primaryTypeDisplayName: LocalizedText? = null,
    val primaryType: String? = null,
    val types: List<String>? = null,
    val formattedAddress: String? = null,
    val shortFormattedAddress: String? = null,
    val internationalPhoneNumber: String? = null,
    val nationalPhoneNumber: String? = null,
    val websiteUri: String? = null,
    val rating: Double? = null,
    val userRatingCount: Int? = null,
    val businessStatus: String? = null,
    val currentOpeningHours: OpeningHours? = null,
    val location: LatLng? = null,
    val photos: List<Photo>? = null,
    val reviews: List<Review>? = null,
    val editorialSummary: LocalizedText? = null,
    val priceLevel: String? = null,
    val googleMapsUri: String? = null,
    val paymentOptions: PaymentOptions? = null,
    val goodForChildren: Boolean? = null,
    val restroom: Boolean? = null,
    val outdoorSeating: Boolean? = null,
    val servesVegetarianFood: Boolean? = null,
    val takeout: Boolean? = null,
    val delivery: Boolean? = null,
    val dineIn: Boolean? = null,
) {
    val name: String get() = displayName?.text ?: "Unknown place"
    val category: String? get() = primaryTypeDisplayName?.text
    val coordinate: LatLng? get() = location

    val priceIndicator: String?
        get() = when (priceLevel) {
            "PRICE_LEVEL_INEXPENSIVE" -> "$"
            "PRICE_LEVEL_MODERATE" -> "$$"
            "PRICE_LEVEL_EXPENSIVE" -> "$$$"
            "PRICE_LEVEL_VERY_EXPENSIVE" -> "$$$$"
            else -> null
        }

    /** Only facts Google actually asserted, never guesses. */
    val goodToKnow: List<String>
        get() = buildList {
            if (paymentOptions?.acceptsNfc == true) add("Accepts contactless payments")
            if (paymentOptions?.acceptsCreditCards == true) add("Accepts credit cards")
            if (paymentOptions?.acceptsDebitCards == true) add("Accepts debit cards")
            if (goodForChildren == true) add("Good for kids")
            if (outdoorSeating == true) add("Outdoor seating")
            if (servesVegetarianFood == true) add("Serves vegetarian food")
            if (takeout == true) add("Takeout")
            if (delivery == true) add("Delivery")
            if (dineIn == true) add("Dine in")
            if (restroom == true) add("Restroom")
        }

    @Serializable
    data class LocalizedText(val text: String, val languageCode: String? = null)

    @Serializable
    data class PaymentOptions(
        val acceptsCreditCards: Boolean? = null,
        val acceptsDebitCards: Boolean? = null,
        val acceptsCashOnly: Boolean? = null,
        val acceptsNfc: Boolean? = null,
    )

    @Serializable
    data class Photo(
        val name: String,
        val widthPx: Int? = null,
        val heightPx: Int? = null,
        val authorAttributions: List<Review.AuthorAttribution>? = null,
    )

    @Serializable
    data class Review(
        val name: String,
        val relativePublishTimeDescription: String? = null,
        val rating: Double? = null,
        val text: LocalizedText? = null,
        val authorAttribution: AuthorAttribution? = null,
    ) {
        @Serializable
        data class AuthorAttribution(
            val displayName: String? = null,
            val photoUri: String? = null,
            val uri: String? = null,
        )
    }

    @Serializable
    data class OpeningHours(
        val openNow: Boolean? = null,
        val weekdayDescriptions: List<String>? = null,
        val periods: List<Period>? = null,
    ) {
        @Serializable
        data class Period(val open: Point? = null, val close: Point? = null) {
            @Serializable
            data class Point(val day: Int? = null, val hour: Int? = null, val minute: Int? = null)
        }

        /** "Open till 12 AM" / "Opens 5:30 PM", the same at-a-glance line as iOS. */
        fun statusLine(now: ZonedDateTime = ZonedDateTime.now()): Pair<String, Boolean>? {
            val open = openNow ?: return null
            val periods = periods?.takeIf { it.isNotEmpty() }
                ?: return (if (open) "Open" else "Closed") to open
            // Google numbers days 0 = Sunday; java.time numbers Monday = 1 … Sunday = 7.
            val today = now.dayOfWeek.value % 7
            // Google writes "always open" as a single period with no close, or as 23:59 closes.
            if (open && (periods.any { it.open != null && it.close == null } ||
                    periods.all { it.close?.hour == 23 && it.close.minute == 59 })) return "Open 24 hours" to true
            if (open) {
                val yesterday = (today + 6) % 7
                val close = periods.filter { it.open?.day == today || it.open?.day == yesterday }
                    .firstNotNullOfOrNull { it.close }
                val text = formatClock(close?.hour, close?.minute) ?: return "Open" to true
                return "Open till $text" to true
            }
            val nowMinutes = now.hour * 60 + now.minute
            val laterToday = periods.mapNotNull { it.open }
                .filter { it.day == today && ((it.hour ?: 0) * 60 + (it.minute ?: 0)) > nowMinutes }
                .minByOrNull { (it.hour ?: 0) * 60 + (it.minute ?: 0) }
            val next = laterToday ?: periods.firstNotNullOfOrNull { it.open }
            val text = formatClock(next?.hour, next?.minute) ?: return "Closed" to false
            return "Opens $text" to false
        }

        private fun formatClock(hour: Int?, minute: Int?): String? {
            hour ?: return null
            val time = LocalTime.of(hour.coerceIn(0, 23), (minute ?: 0).coerceIn(0, 59))
            val full = time.format(DateTimeFormatter.ofLocalizedTime(FormatStyle.SHORT))
            return if ((minute ?: 0) == 0) full.replace(":00", "") else full
        }
    }

    companion object {
        /** A bare place built from a name and coordinate, for pins Google has no record of. */
        fun bare(name: String, address: String?, coordinate: LatLng) = Place(
            id = "local:${coordinate.latitude},${coordinate.longitude}",
            displayName = LocalizedText(name),
            formattedAddress = address,
            location = coordinate,
        )

        @Suppress("unused")
        private val dayOrder = DayOfWeek.entries
    }
}
