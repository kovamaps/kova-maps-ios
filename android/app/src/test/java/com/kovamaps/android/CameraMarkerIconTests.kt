package com.kovamaps.android

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import com.kovamaps.android.data.cameras.CameraType
import com.kovamaps.android.data.cameras.TrafficSignal
import com.kovamaps.android.ui.map.CameraMarkerIcons
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import kotlin.math.abs

/**
 * The camera tiles and junction markers themselves. Drawn for real (Robolectric's native
 * graphics), so the pixels can be checked; with KOVA_RENDER_DIR set, every marker is also
 * written to `markers.png` on the dark map's colour, to be looked at without driving to one.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class CameraMarkerIconTests {
    private val density = 3f
    /** The dark map's land colour. */
    private val darkMap = Color.rgb(29, 36, 51)

    private fun near(a: Int, b: Int, tolerance: Int = 40) =
        abs(Color.red(a) - Color.red(b)) <= tolerance && abs(Color.green(a) - Color.green(b)) <= tolerance && abs(Color.blue(a) - Color.blue(b)) <= tolerance

    private fun Bitmap.count(matching: (Int) -> Boolean): Int {
        var n = 0
        for (y in 0 until height) for (x in 0 until width) if (matching(getPixel(x, y))) n++
        return n
    }

    @Test fun everyCameraKindIsATintedTileWithAWhiteEdge() {
        for (type in CameraType.entries) {
            val icon = CameraMarkerIcons.render(CameraMarkerIcons.Look(type), density)
            // 26 dp of tile and 6 dp of room all round for the corner badge.
            assertEquals(type.name, 114, icon.bitmap.width)
            assertEquals(type.name, 114, icon.bitmap.height)
            assertEquals(0.5f, icon.anchorX)
            assertEquals(0.5f, icon.anchorY, 0.001f)
            val tint = CameraMarkerIcons.tint(type)
            // Just inside the tile's top-left corner: its own colour, not a dot's.
            assertTrue(type.name, near(icon.bitmap.getPixel(18 + 14, 18 + 8), tint))
            // The edge is white, so the tile stands off the dark map.
            assertTrue(type.name, near(icon.bitmap.getPixel(57, 18), Color.WHITE))
            // And a glyph is drawn on it in white.
            assertTrue(type.name, icon.bitmap.count { Color.alpha(it) == 255 && near(it, Color.WHITE, 8) } > 300)
            // Outside the tile nothing is painted: no backing disc.
            assertEquals(type.name, 0, Color.alpha(icon.bitmap.getPixel(2, 2)))
            // Red and orange are the warning's colours, never a resting marker's.
            assertTrue(type.name, Color.red(tint) < 200)
        }
    }

    @Test fun eachKindHasItsOwnCornerBadge() {
        fun corner(type: CameraType): List<Int> {
            val bitmap = CameraMarkerIcons.render(CameraMarkerIcons.Look(type), density).bitmap
            // The 13-dp square the badge sits in, at the tile's bottom-right corner.
            return (0 until 39).flatMap { y -> (0 until 39).map { x -> bitmap.getPixel(69 + x, 69 + y) } }
        }
        val plain = corner(CameraType.TOLL_BOOTH)
        val badged = listOf(CameraType.FIXED_RADAR, CameraType.AVERAGE_SPEED, CameraType.TOLL_GANTRY, CameraType.RED_LIGHT, CameraType.BUS_LANE, CameraType.STOP_SIGN).map { it to corner(it) }
        for ((type, pixels) in badged) assertNotEquals(type.name, plain, pixels)
        assertEquals("no two badges alike", badged.size, badged.map { it.second }.toSet().size)
        // A badge hangs off the tile's bottom edge. A traffic camera and a plaza carry none: the
        // tile's own picture says it, and nothing is painted below the tile.
        fun belowTile(type: CameraType) = Color.alpha(CameraMarkerIcons.render(CameraMarkerIcons.Look(type), density).bitmap.getPixel(88, 104))
        for ((type, _) in badged) assertEquals(type.name, 255, belowTile(type))
        for (type in listOf(CameraType.TRAFFIC_CAMERA, CameraType.TOLL_BOOTH)) assertEquals(type.name, 0, belowTile(type))
        // The red-light badge is a small traffic light: all three lamps are there.
        val lights = corner(CameraType.RED_LIGHT)
        for (lamp in listOf(Color.rgb(242, 56, 51), Color.rgb(255, 204, 26), Color.rgb(51, 204, 89))) assertTrue(lights.any { near(it, lamp, 12) })
        // The stop-sign camera's badge is the sign itself, in the map's stop-sign red; the bus-lane one is in its tile's colour.
        assertTrue(corner(CameraType.STOP_SIGN).count { near(it, CameraMarkerIcons.STOP_RED, 12) } > 150)
        assertTrue(corner(CameraType.BUS_LANE).count { near(it, CameraMarkerIcons.tint(CameraType.BUS_LANE), 12) } > 150)
        assertEquals("every kind its own colour but the two tolls", CameraType.entries.size - 1, CameraType.entries.map { CameraMarkerIcons.tint(it) }.toSet().size)
    }

    @Test fun theEnforcedLimitHangsUnderTheTileAndTheTileStaysThePoint() {
        val plain = CameraMarkerIcons.render(CameraMarkerIcons.Look(CameraType.FIXED_RADAR), density)
        val limited = CameraMarkerIcons.render(CameraMarkerIcons.Look(CameraType.FIXED_RADAR, "25"), density)
        assertTrue(limited.bitmap.height > plain.bitmap.height)
        // The anchor is still the middle of the tile, so the marker does not jump when a limit is known.
        assertEquals(plain.anchorY * plain.bitmap.height, limited.anchorY * limited.bitmap.height, 0.01f)
        // A white plate with black figures, below the tile.
        val below = Bitmap.createBitmap(limited.bitmap, 0, plain.bitmap.height - 6, limited.bitmap.width, limited.bitmap.height - plain.bitmap.height + 6)
        assertTrue(below.count { Color.alpha(it) == 255 && near(it, Color.WHITE, 8) } > 200)
        assertTrue(below.count { Color.alpha(it) == 255 && near(it, Color.BLACK, 30) } > 60)
        assertEquals(CameraMarkerIcons.Look(CameraType.FIXED_RADAR, "25"), CameraMarkerIcons.Look(CameraType.FIXED_RADAR, "25"))
    }

    @Test fun aStopSignIsARedOctagonWithStopOnIt() {
        val icon = CameraMarkerIcons.signal(TrafficSignal.Kind.STOP, density)
        val b = icon.bitmap
        assertEquals(81, b.width)
        assertEquals(81, b.height)
        val red = b.count { Color.alpha(it) == 255 && near(it, CameraMarkerIcons.STOP_RED, 12) }
        val white = b.count { Color.alpha(it) == 255 && near(it, Color.WHITE, 8) }
        assertTrue("mostly red", red > 1_800)
        // The white edge alone is about 500 px at this size; the letters are the rest.
        assertTrue("an edge and four letters in white", white > 650)
        // An octagon, not a disc or a square: the corners of its box are cut off, the middles of its sides are not.
        assertEquals(0, Color.alpha(b.getPixel(6, 6)))
        assertEquals(0, Color.alpha(b.getPixel(b.width - 7, b.height - 7)))
        assertTrue(Color.alpha(b.getPixel(b.width / 2, 5)) > 0)
        assertTrue(Color.alpha(b.getPixel(5, b.height / 2)) > 0)
        // STOP runs across the middle: white in the centre band, red above and below it.
        val band = Bitmap.createBitmap(b, 14, b.height / 2 - 9, b.width - 28, 18)
        assertTrue(band.count { near(it, Color.WHITE, 8) } > 120)
        assertTrue(near(b.getPixel(b.width / 2, b.height / 2 - 22), CameraMarkerIcons.STOP_RED, 12))
        assertTrue(near(b.getPixel(b.width / 2, b.height / 2 + 22), CameraMarkerIcons.STOP_RED, 12))
    }

    @Test fun aTrafficLightHasThreeLampsInADarkHousing() {
        val b = CameraMarkerIcons.signal(TrafficSignal.Kind.LIGHT, density).bitmap
        assertTrue(b.height > b.width)
        val x = b.width / 2
        assertTrue(near(b.getPixel(x, b.height / 2 - 26), Color.rgb(242, 56, 51), 12))
        assertTrue(near(b.getPixel(x, b.height / 2), Color.rgb(255, 204, 26), 12))
        assertTrue(near(b.getPixel(x, b.height / 2 + 26), Color.rgb(51, 204, 89), 12))
    }

    @Test fun everyMarkerDrawsOnTheDarkMap() {
        val icons = CameraType.entries.map { CameraMarkerIcons.render(CameraMarkerIcons.Look(it, "25".takeIf { _ -> it == CameraType.FIXED_RADAR || it == CameraType.AVERAGE_SPEED }), density).bitmap } +
            TrafficSignal.Kind.entries.map { CameraMarkerIcons.signal(it, density).bitmap }
        val sheet = Bitmap.createBitmap(icons.sumOf { it.width + 30 } + 30, icons.maxOf { it.height } + 60, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(sheet)
        canvas.drawColor(darkMap)
        var x = 30f
        for (icon in icons) { canvas.drawBitmap(icon, x, 30f, null); x += icon.width + 30 }
        // Every marker leaves bright pixels on the dark map: none of them is a dark shape lost in it.
        x = 30f
        for (icon in icons) {
            val on = Bitmap.createBitmap(sheet, x.toInt(), 30, icon.width, icon.height)
            assertTrue(on.count { Color.red(it) + Color.green(it) + Color.blue(it) > 600 } > 150)
            x += icon.width + 30
        }
        System.getenv("KOVA_RENDER_DIR")?.let { dir ->
            File(dir, "markers.png").outputStream().use { sheet.compress(Bitmap.CompressFormat.PNG, 100, it) }
        }
    }
}
