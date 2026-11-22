package com.kovamaps.android

import com.kovamaps.android.data.transit.TransitBadge
import com.kovamaps.android.data.transit.TransitColors
import com.kovamaps.android.data.transit.TransitDotKind
import com.kovamaps.android.ui.map.TransitMarkerIcons
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The marker pictures themselves, which need Android's `Bitmap`. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TransitMarkerIconTests {
    private val badges = listOf(TransitBadge("A", TransitColors.BUS_BLUE), TransitBadge("C", TransitColors.BUS_BLUE))

    @Test fun roundelsGrowWithTheTextScale() {
        val look = TransitMarkerIcons.Look(TransitDotKind.BULLETS, null, badges, "", darkMap = true)
        val plain = TransitMarkerIcons.render(look, density = 2f)
        val large = TransitMarkerIcons.render(look, density = 2f, textScale = TransitMarkerIcons.MAX_TEXT_SCALE)
        // Two 16-dp roundels, a 1-dp gap and 1.5 dp of padding all round, at 2 px per dp.
        assertEquals(38, plain.bitmap.width)
        assertEquals(72, plain.bitmap.height)
        assertEquals(57, large.bitmap.width)
        assertEquals(108, large.bitmap.height)
        assertEquals(0.5f, large.anchorX)
    }

    @Test fun aStationsBadgesGrowWithTheTextScaleAndItsGlyphStaysTheStop() {
        val look = TransitMarkerIcons.Look(TransitDotKind.SUBWAY_STATION, null, badges, "", darkMap = true)
        val plain = TransitMarkerIcons.render(look, density = 2f)
        val large = TransitMarkerIcons.render(look, density = 2f, textScale = 1.5f)
        assertTrue(large.bitmap.width > plain.bitmap.width)
        assertTrue(large.bitmap.height > plain.bitmap.height)
        // The glyph is the same size and still at the left edge, so it takes a smaller share of a wider picture.
        assertEquals(plain.anchorX * plain.bitmap.width, large.anchorX * large.bitmap.width, 0.01f)
    }
}
