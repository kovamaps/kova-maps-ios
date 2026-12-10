package com.kovamaps.android

import com.kovamaps.android.data.model.Place.OpeningHours
import com.kovamaps.android.data.model.Place.OpeningHours.Period
import com.kovamaps.android.data.model.Place.OpeningHours.Period.Point
import org.junit.Assert.assertEquals
import org.junit.Test
import java.time.ZoneId
import java.time.ZonedDateTime

/** The "Open till …" / "Opens …" line. Google days: 0 = Sunday, 1 = Monday. */
class HoursTests {
    // Monday, November 9, 2026.
    private fun monday(hour: Int, minute: Int = 0) = ZonedDateTime.of(2026, 11, 9, hour, minute, 0, 0, ZoneId.of("America/New_York"))
    private fun period(openDay: Int, openHour: Int, closeDay: Int, closeHour: Int, closeMinute: Int = 0, truncated: Boolean? = null) =
        Period(Point(openDay, openHour, 0), Point(closeDay, closeHour, closeMinute, truncated))
    // Newer JDKs put a narrow no-break space before AM/PM.
    private fun line(hours: OpeningHours, now: ZonedDateTime) = hours.statusLine(now)?.first?.replace(' ', ' ')

    @Test fun splitHoursShowTheCurrentPeriodsClose() {
        val hours = OpeningHours(openNow = true, periods = listOf(period(1, 11, 1, 15, 45), period(1, 17, 1, 22)))
        assertEquals("Open till 10 PM", line(hours, monday(17, 4)))
        assertEquals("Open till 3:45 PM", line(hours, monday(12)))
    }

    @Test fun truncatedEndOfTheWeekIsNeverShownAsTheClose() {
        // Google's list starts today (Monday); next Sunday's period is cut off at 23:59.
        val hours = OpeningHours(openNow = true, periods = listOf(
            period(1, 5, 2, 1), period(2, 5, 3, 1), period(0, 5, 0, 23, 59, truncated = true),
        ))
        assertEquals("Open till 1 AM", line(hours, monday(17)))
    }

    @Test fun closeAfterMidnightBelongsToYesterdaysPeriod() {
        val hours = OpeningHours(openNow = true, periods = listOf(period(0, 5, 1, 1), period(1, 5, 2, 1)))
        assertEquals("Open till 1 AM", line(hours, monday(0, 30)))
    }

    @Test fun alwaysOpenInEitherGoogleSpelling() {
        assertEquals("Open 24 hours", line(OpeningHours(openNow = true, periods = listOf(Period(Point(0, 0, 0), null))), monday(17)))
        val daily = (0..6).map { period(it, 0, it, 23, 59) }
        assertEquals("Open 24 hours", line(OpeningHours(openNow = true, periods = daily), monday(17)))
    }

    @Test fun closedShowsTheNextOpeningAndNamesTheDayWhenNotToday() {
        // Listed out of order on purpose: Wednesday first.
        val hours = OpeningHours(openNow = false, periods = listOf(period(3, 9, 3, 17), period(2, 11, 2, 22), period(1, 11, 1, 15)))
        assertEquals("Opens 11 AM", line(hours, monday(9)))
        assertEquals("Opens 11 AM Tue", line(hours, monday(17, 4)))
    }
}
