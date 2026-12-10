package com.kovamaps.android.ui.map

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import com.kovamaps.android.data.transit.TransitBadge
import com.kovamaps.android.data.transit.TransitColors
import com.kovamaps.android.data.transit.TransitDot
import com.kovamaps.android.data.transit.TransitDotKind
import kotlin.math.ceil
import kotlin.math.max

/**
 * Draws the Transit map's markers straight onto bitmaps.
 *
 * A map can hold eighty of these at once (40 roundel stacks, 18 stations, 20 bus stops) and
 * they change as it pans. `MarkerComposable` builds a whole Compose view per marker to take
 * one picture of it; a few canvas calls cost a fraction of that. Names are white with a dark
 * edge on the dark map and the reverse on the light one, so they read over streets and parks.
 */
object TransitMarkerIcons {
    /** A picture and where on it, 0..1 across, the stop itself is (the height's middle is always it). */
    class Rendered(val bitmap: Bitmap, val anchorX: Float)

    /** Everything the picture depends on, so equal looks share one bitmap. */
    data class Look(
        val kind: TransitDotKind,
        val name: String?,
        val badges: List<TransitBadge>,
        val mode: String,
        val darkMap: Boolean,
    )

    fun look(dot: TransitDot, darkMap: Boolean): Look {
        val name = dot.name.takeIf { dot.showsName && it.isNotBlank() }
        // Only the name changes with the map underneath; a picture without one is shared by both.
        return Look(dot.kind, name, dot.badges, dot.mode, darkMap || name == null)
    }

    private const val MAX_NAME_LENGTH = 30

    /**
     * Marker text grows with the system font size up to this and no further: at 1.5 a station's
     * name is 18 sp and a roundel 24 dp across, beyond which a street of them hides the map.
     */
    const val MAX_TEXT_SCALE = 1.5f

    /** The system font scale as it is applied to markers: never below 1, never above [MAX_TEXT_SCALE]. */
    fun textScale(fontScale: Float): Float = if (fontScale.isNaN()) 1f else fontScale.coerceIn(1f, MAX_TEXT_SCALE)

    /**
     * @param textScale from [textScale]. Names, roundels and route tags (text with the shape
     *   around it) grow by it; the stop's own glyph keeps its size.
     */
    fun render(look: Look, density: Float, textScale: Float = 1f): Rendered {
        val t = density * textScale
        return when (look.kind) {
            TransitDotKind.BULLETS -> bullets(look, t)
            TransitDotKind.SUBWAY_STATION -> row(look, density, t, glyph = 9f, glyphHeight = 6f, nameSize = 12f, badgeSize = 17f, badgeGap = 2f)
            TransitDotKind.REGIONAL_STATION -> row(look, density, t, glyph = 18f, glyphHeight = 18f, nameSize = 12f, badgeSize = 0f, badgeGap = 0f)
            TransitDotKind.BUS_STOP -> row(look, density, t, glyph = 14f, glyphHeight = 14f, nameSize = 11f, badgeSize = 14f, badgeGap = 3f)
        }
    }

    /** The line roundels for one spot, stacked the way a shared corridor is signed. */
    private fun bullets(look: Look, d: Float): Rendered {
        val size = 16f * d
        val gap = 1f * d
        val pad = 1.5f * d
        val count = max(look.badges.size, 1)
        val width = ceil(size + pad * 2).toInt()
        val height = ceil(count * size + (count - 1) * gap + pad * 2).toInt()
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val edge = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0x66000000; style = Paint.Style.STROKE; strokeWidth = 1f * d }
        look.badges.forEachIndexed { i, badge ->
            val cy = pad + size / 2 + i * (size + gap)
            roundel(canvas, width / 2f, cy, size, badge, textSize = 10f * d)
            canvas.drawCircle(width / 2f, cy, size / 2, edge)
        }
        return Rendered(bitmap, 0.5f)
    }

    /**
     * Glyph, then the name, then the badges, on one line. The glyph is the stop; the rest hangs
     * off it. [d] is the density; [t] is the density times the text scale, for text and badges.
     */
    private fun row(look: Look, d: Float, t: Float, glyph: Float, glyphHeight: Float, nameSize: Float, badgeSize: Float, badgeGap: Float): Rendered {
        val pad = 2.5f * d
        val spacing = 3f * d
        val glyphW = glyph * d
        val glyphH = glyphHeight * d
        val name = look.name?.let { if (it.length > MAX_NAME_LENGTH) it.take(MAX_NAME_LENGTH - 1).trimEnd() + "…" else it }
        val namePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
            typeface = Typeface.DEFAULT_BOLD
            textSize = nameSize * t
        }
        val nameWidth = name?.let { namePaint.measureText(it) } ?: 0f
        val badgePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { typeface = Typeface.DEFAULT_BOLD; textSize = (if (look.kind == TransitDotKind.BUS_STOP) 8.5f else 9.5f) * t }
        val isBus = look.kind == TransitDotKind.BUS_STOP
        // A roundel is a circle; a bus route tag is as wide as its text.
        val badgeWidths = if (badgeSize == 0f) emptyList() else look.badges.map { if (isBus) badgePaint.measureText(it.text) + 6f * d else badgeSize * t }
        val badgesWidth = badgeWidths.sum() + max(badgeWidths.size - 1, 0) * badgeGap * d

        var width = pad + glyphW
        if (name != null) width += spacing + nameWidth
        if (badgeWidths.isNotEmpty()) width += spacing + badgesWidth
        width += pad
        val contentHeight = maxOf(glyphH, badgeSize * t, if (name != null) namePaint.fontSpacing else 0f)
        val height = contentHeight + pad * 2
        val bitmap = Bitmap.createBitmap(ceil(width).toInt(), ceil(height).toInt(), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cy = bitmap.height / 2f

        val glyphCx = pad + glyphW / 2
        when (look.kind) {
            TransitDotKind.SUBWAY_STATION -> platform(canvas, glyphCx, cy, glyphW, glyphH, d)
            TransitDotKind.REGIONAL_STATION -> tile(canvas, glyphCx, cy, glyphW, 5f * d, TransitColors.STATION_INDIGO, look.mode, d, ring = true)
            else -> tile(canvas, glyphCx, cy, glyphW, 4f * d, TransitColors.BUS_BLUE, "bus", d, ring = false)
        }
        var x = pad + glyphW
        if (name != null) {
            x += spacing
            val baseline = cy - (namePaint.descent() + namePaint.ascent()) / 2
            namePaint.style = Paint.Style.STROKE
            namePaint.strokeWidth = 2.5f * d
            namePaint.strokeJoin = Paint.Join.ROUND
            namePaint.color = if (look.darkMap) 0xE6000000.toInt() else 0xF2FFFFFF.toInt()
            canvas.drawText(name, x, baseline, namePaint)
            namePaint.style = Paint.Style.FILL
            namePaint.color = if (look.darkMap) 0xFFFFFFFF.toInt() else 0xFF1C2230.toInt()
            canvas.drawText(name, x, baseline, namePaint)
            x += nameWidth
        }
        if (badgeWidths.isNotEmpty()) {
            x += spacing
            look.badges.forEachIndexed { i, badge ->
                val w = badgeWidths[i]
                if (isBus) tag(canvas, x, cy, w, badgeSize * t, badge, badgePaint, d)
                else roundel(canvas, x + w / 2, cy, w, badge, badgePaint.textSize)
                x += w + badgeGap * d
            }
        }
        return Rendered(bitmap, glyphCx / bitmap.width)
    }

    /** The white platform capsule a subway station is marked with. */
    private fun platform(canvas: Canvas, cx: Float, cy: Float, w: Float, h: Float, d: Float) {
        val rect = RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = 0xFFFFFFFF.toInt() }
        canvas.drawRoundRect(rect, h / 2, h / 2, paint)
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 0.8f * d
        paint.color = 0x99000000.toInt()
        canvas.drawRoundRect(rect, h / 2, h / 2, paint)
    }

    private fun roundel(canvas: Canvas, cx: Float, cy: Float, size: Float, badge: TransitBadge, textSize: Float) {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = badge.color }
        canvas.drawCircle(cx, cy, size / 2, paint)
        paint.color = if (badge.darkText) 0xFF000000.toInt() else 0xFFFFFFFF.toInt()
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.textAlign = Paint.Align.CENTER
        // "SI", "FS" and "GS" are two letters in a circle made for one.
        paint.textSize = if (badge.text.length > 1) textSize * 0.82f else textSize
        canvas.drawText(badge.text, cx, cy - (paint.descent() + paint.ascent()) / 2, paint)
    }

    /** A bus route in its small blue lozenge. */
    private fun tag(canvas: Canvas, left: Float, cy: Float, w: Float, h: Float, badge: TransitBadge, text: Paint, d: Float) {
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = (badge.color and 0x00FFFFFF) or 0xD9000000.toInt() }
        canvas.drawRoundRect(RectF(left, cy - h / 2, left + w, cy + h / 2), 4f * d, 4f * d, paint)
        text.color = 0xFFFFFFFF.toInt()
        text.textAlign = Paint.Align.CENTER
        canvas.drawText(badge.text, left + w / 2, cy - (text.descent() + text.ascent()) / 2, text)
    }

    /** The coloured square with the kind of service on it: bus, train, tram or ferry. */
    private fun tile(canvas: Canvas, cx: Float, cy: Float, size: Float, radius: Float, color: Int, mode: String, d: Float, ring: Boolean) {
        val rect = RectF(cx - size / 2, cy - size / 2, cx + size / 2, cy + size / 2)
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
        canvas.drawRoundRect(rect, radius, radius, fill)
        if (ring) {
            val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = 0xCCFFFFFF.toInt(); style = Paint.Style.STROKE; strokeWidth = 0.8f * d }
            canvas.drawRoundRect(rect, radius, radius, stroke)
        }
        val white = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = 0xFFFFFFFF.toInt() }
        val s = size
        fun box(l: Float, t: Float, r: Float, b: Float, round: Float, paint: Paint) =
            canvas.drawRoundRect(RectF(cx + l * s, cy + t * s, cx + r * s, cy + b * s), round * s, round * s, paint)
        when (mode) {
            "ferry" -> {
                // A cabin on a hull, the hull narrowing to the keel.
                box(-0.14f, -0.26f, 0.14f, -0.06f, 0.03f, white)
                val hull = Path().apply {
                    moveTo(cx - 0.32f * s, cy - 0.04f * s)
                    lineTo(cx + 0.32f * s, cy - 0.04f * s)
                    lineTo(cx + 0.20f * s, cy + 0.24f * s)
                    lineTo(cx - 0.20f * s, cy + 0.24f * s)
                    close()
                }
                canvas.drawPath(hull, white)
            }
            "bus" -> {
                box(-0.27f, -0.30f, 0.27f, 0.20f, 0.08f, white)
                box(-0.19f, -0.22f, 0.19f, 0.00f, 0.03f, fill)
                box(-0.23f, 0.18f, -0.11f, 0.31f, 0.03f, white)
                box(0.11f, 0.18f, 0.23f, 0.31f, 0.03f, white)
            }
            else -> {
                // A train seen head-on: rounded front, windscreen, two lamps, and the rails it stands on.
                box(-0.23f, -0.32f, 0.23f, 0.18f, 0.12f, white)
                box(-0.15f, -0.22f, 0.15f, -0.04f, 0.04f, fill)
                canvas.drawCircle(cx - 0.11f * s, cy + 0.07f * s, 0.04f * s, fill)
                canvas.drawCircle(cx + 0.11f * s, cy + 0.07f * s, 0.04f * s, fill)
                val rail = Paint(white).apply { style = Paint.Style.STROKE; strokeWidth = 0.07f * s; strokeCap = Paint.Cap.ROUND }
                canvas.drawLine(cx - 0.12f * s, cy + 0.21f * s, cx - 0.22f * s, cy + 0.33f * s, rail)
                canvas.drawLine(cx + 0.12f * s, cy + 0.21f * s, cx + 0.22f * s, cy + 0.33f * s, rail)
                if (mode == "tram") {
                    // The overhead wire a streetcar runs under.
                    canvas.drawLine(cx - 0.20f * s, cy - 0.40f * s, cx + 0.20f * s, cy - 0.40f * s, rail)
                }
            }
        }
    }
}
