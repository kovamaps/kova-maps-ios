package com.kovamaps.android.ui.map

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import com.kovamaps.android.data.cameras.CameraType
import com.kovamaps.android.data.cameras.TrafficSignal
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.sin

/**
 * The driving map's camera and junction markers, drawn straight onto bitmaps like the Transit
 * map's ([TransitMarkerIcons]).
 *
 * A camera is a small road sign, not a coloured dot: a rounded tile with a camera on it, a
 * corner badge for the kind (speed, red light, average speed, toll, bus lane, stop sign), and the limit it enforces
 * underneath when the data says. A stop sign is a red octagon with STOP on it: the plain red
 * shape read as a red dot at map size. Every shape carries a white edge, so it stands off the
 * dark map as well as the light one.
 */
object CameraMarkerIcons {
    /** A picture and where on it, 0..1, the thing itself is. */
    class Rendered(val bitmap: Bitmap, val anchorX: Float, val anchorY: Float)

    /** Everything a camera's picture depends on, so equal looks share one bitmap. */
    data class Look(val type: CameraType, /** The enforced limit as a bare number, or null. */ val limit: String? = null)

    private const val WHITE = 0xFFFFFFFF.toInt()
    private const val LAMP_RED = 0xFFF23833.toInt()
    private const val LAMP_AMBER = 0xFFFFCC1A.toInt()
    private const val LAMP_GREEN = 0xFF33CC59.toInt()
    private const val HOUSING = 0xFF1A1A1A.toInt()
    const val STOP_RED = 0xFFD91F1F.toInt()

    /**
     * The tile's colour. Red and orange are left out on purpose: those are the warning bar's
     * colours, and a marker that is always red can't tell the driver the warning is live.
     */
    fun tint(type: CameraType): Int = when (type) {
        CameraType.RED_LIGHT -> 0xFF2FA84F.toInt()
        CameraType.AVERAGE_SPEED -> 0xFFA550D8.toInt()
        CameraType.FIXED_RADAR -> 0xFF1E9FCC.toInt()
        CameraType.TOLL_GANTRY, CameraType.TOLL_BOOTH -> 0xFF5856D6.toInt()
        CameraType.TRAFFIC_CAMERA -> 0xFF0A84FF.toInt()
        CameraType.BUS_LANE -> 0xFF00897B.toInt()
        CameraType.STOP_SIGN -> 0xFF546E7A.toInt()
    }

    private fun fill(color: Int) = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
    private fun stroke(color: Int, width: Float) = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color; style = Paint.Style.STROKE; strokeWidth = width; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND
    }
    private fun text(color: Int, size: Float) = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
        this.color = color; textSize = size; typeface = Typeface.DEFAULT_BOLD; textAlign = Paint.Align.CENTER; isFakeBoldText = true
    }
    private fun Canvas.centred(text: String, cx: Float, cy: Float, paint: Paint) = drawText(text, cx, cy - (paint.descent() + paint.ascent()) / 2, paint)

    fun render(look: Look, density: Float): Rendered {
        val d = density
        val tile = 26f * d
        // Room all round for the corner badge, which hangs 4 dp off the tile, and its edge.
        val margin = 6f * d
        val limitPaint = text(0xFF000000.toInt(), 9.5f * d)
        val limitHeight = if (look.limit == null) 0f else 13f * d
        val limitWidth = look.limit?.let { limitPaint.measureText(it) + 8f * d } ?: 0f
        val gap = if (look.limit == null) 0f else 2f * d
        val width = ceil(max(tile + margin * 2, limitWidth + 2 * d)).toInt()
        val height = ceil(tile + margin * 2 + gap + limitHeight).toInt()
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = width / 2f
        val cy = margin + tile / 2
        val color = tint(look.type)

        val rect = RectF(cx - tile / 2, cy - tile / 2, cx + tile / 2, cy + tile / 2)
        // A soft dark edge under the white one: the tile keeps its outline on a white road too.
        canvas.drawRoundRect(RectF(rect).apply { inset(-1.2f * d, -1.2f * d) }, 8f * d, 8f * d, fill(0x40000000))
        canvas.drawRoundRect(rect, 7f * d, 7f * d, fill(color))
        canvas.drawRoundRect(rect, 7f * d, 7f * d, stroke(WHITE, 1.5f * d))

        // What the tile shows: a camera for everything that photographs, a dollar sign for a
        // staffed plaza, a video camera for a live traffic feed.
        when (look.type) {
            CameraType.TOLL_BOOTH -> canvas.centred("$", cx, cy, text(WHITE, 17f * d))
            CameraType.TRAFFIC_CAMERA -> videoCamera(canvas, cx, cy, tile, color)
            else -> camera(canvas, cx, cy, tile, color)
        }

        val bx = rect.right - 2.5f * d
        val by = rect.bottom - 2.5f * d
        when (look.type) {
            CameraType.RED_LIGHT -> lights(canvas, bx, by, lamp = 3.5f * d, gap = 1f * d, padX = 2f * d, padY = 1.5f * d, edge = 1f * d)
            CameraType.FIXED_RADAR -> badge(canvas, bx, by, d) { r -> gauge(canvas, bx, by, r, color, d) }
            CameraType.AVERAGE_SPEED -> badge(canvas, bx, by, d) { r -> timer(canvas, bx, by, r, color, d) }
            CameraType.TOLL_GANTRY -> badge(canvas, bx, by, d) { canvas.centred("$", bx, by, text(color, 10f * d)) }
            CameraType.BUS_LANE -> badge(canvas, bx, by, d) { bus(canvas, bx, by, color, d) }
            // The sign it watches, as the map draws stop signs: a red octagon.
            CameraType.STOP_SIGN -> badge(canvas, bx, by, d) { r -> octagon(canvas, bx, by, r * 0.74f, fill(STOP_RED)) }
            CameraType.TOLL_BOOTH, CameraType.TRAFFIC_CAMERA -> Unit
        }

        look.limit?.let { limit ->
            val top = margin + tile + margin * 0.5f + gap
            val plate = RectF(cx - limitWidth / 2, top, cx + limitWidth / 2, top + limitHeight - 1f * d)
            canvas.drawRoundRect(plate, 3f * d, 3f * d, fill(WHITE))
            canvas.drawRoundRect(plate, 3f * d, 3f * d, stroke(0xFF000000.toInt(), 1f * d))
            canvas.centred(limit, cx, plate.centerY(), limitPaint)
        }
        return Rendered(bitmap, 0.5f, cy / height)
    }

    /** A stills camera: a body with a viewfinder bump and a lens. */
    private fun camera(canvas: Canvas, cx: Float, cy: Float, s: Float, tint: Int) {
        val white = fill(WHITE)
        canvas.drawRoundRect(RectF(cx - 0.30f * s, cy - 0.15f * s, cx + 0.30f * s, cy + 0.23f * s), 0.06f * s, 0.06f * s, white)
        canvas.drawRoundRect(RectF(cx - 0.13f * s, cy - 0.25f * s, cx + 0.13f * s, cy - 0.10f * s), 0.04f * s, 0.04f * s, white)
        canvas.drawCircle(cx, cy + 0.04f * s, 0.12f * s, fill(tint))
        canvas.drawCircle(cx, cy + 0.04f * s, 0.055f * s, white)
    }

    /** A video camera: a body and the flared lens hood to its right. */
    private fun videoCamera(canvas: Canvas, cx: Float, cy: Float, s: Float, tint: Int) {
        val white = fill(WHITE)
        canvas.drawRoundRect(RectF(cx - 0.31f * s, cy - 0.17f * s, cx + 0.11f * s, cy + 0.17f * s), 0.06f * s, 0.06f * s, white)
        canvas.drawPath(Path().apply {
            moveTo(cx + 0.14f * s, cy - 0.03f * s); lineTo(cx + 0.31f * s, cy - 0.16f * s)
            lineTo(cx + 0.31f * s, cy + 0.16f * s); lineTo(cx + 0.14f * s, cy + 0.03f * s); close()
        }, white)
        canvas.drawCircle(cx - 0.19f * s, cy - 0.06f * s, 0.04f * s, fill(tint))
    }

    /** The white disc a kind's own sign sits on, in the tile's bottom corner. */
    private fun badge(canvas: Canvas, cx: Float, cy: Float, d: Float, glyph: (Float) -> Unit) {
        val r = 6.5f * d
        canvas.drawCircle(cx, cy, r + 0.8f * d, fill(0x40000000))
        canvas.drawCircle(cx, cy, r, fill(WHITE))
        glyph(r)
    }

    /** A speedometer: the dial's arc and a needle past the middle. */
    private fun gauge(canvas: Canvas, cx: Float, cy: Float, r: Float, tint: Int, d: Float) {
        val line = stroke(tint, 1.3f * d)
        val dial = r * 0.62f
        canvas.drawArc(RectF(cx - dial, cy - dial + r * 0.12f, cx + dial, cy + dial + r * 0.12f), 180f, 180f, false, line)
        val a = Math.toRadians(-50.0)
        canvas.drawLine(cx, cy + r * 0.12f, cx + (dial * 0.8f * cos(a)).toFloat(), cy + r * 0.12f + (dial * 0.8f * sin(a)).toFloat(), line)
        canvas.drawCircle(cx, cy + r * 0.12f, 0.9f * d, fill(tint))
    }

    /** A stopwatch: the ring, its button and one hand. */
    private fun timer(canvas: Canvas, cx: Float, cy: Float, r: Float, tint: Int, d: Float) {
        val line = stroke(tint, 1.2f * d)
        val ring = r * 0.55f
        val middle = cy + r * 0.1f
        canvas.drawCircle(cx, middle, ring, line)
        canvas.drawLine(cx, middle - ring, cx, middle - ring - r * 0.22f, line)
        canvas.drawLine(cx, middle, cx + ring * 0.5f, middle - ring * 0.5f, line)
    }

    /** A bus seen head-on: the body, its windscreen and two wheels. */
    private fun bus(canvas: Canvas, cx: Float, cy: Float, tint: Int, d: Float) {
        val body = fill(tint)
        canvas.drawCircle(cx - 2.2f * d, cy + 3f * d, 1.1f * d, body)
        canvas.drawCircle(cx + 2.2f * d, cy + 3f * d, 1.1f * d, body)
        canvas.drawRoundRect(RectF(cx - 3.7f * d, cy - 4f * d, cx + 3.7f * d, cy + 2.8f * d), 1.2f * d, 1.2f * d, body)
        canvas.drawRoundRect(RectF(cx - 2.6f * d, cy - 2.9f * d, cx + 2.6f * d, cy - 0.2f * d), 0.5f * d, 0.5f * d, fill(WHITE))
    }

    /** A stop sign's shape, flat on top: the corners start half a side round from north. */
    private fun octagon(canvas: Canvas, cx: Float, cy: Float, radius: Float, paint: Paint) {
        canvas.drawPath(Path().apply {
            for (i in 0 until 8) {
                val a = PI / 8 + i * PI / 4
                val x = cx + (radius * cos(a)).toFloat()
                val y = cy + (radius * sin(a)).toFloat()
                if (i == 0) moveTo(x, y) else lineTo(x, y)
            }
            close()
        }, paint)
    }

    /** Three lamps in a dark housing with a white edge, centred on ([cx], [cy]). */
    private fun lights(canvas: Canvas, cx: Float, cy: Float, lamp: Float, gap: Float, padX: Float, padY: Float, edge: Float) {
        val w = lamp + padX * 2
        val h = lamp * 3 + gap * 2 + padY * 2
        val housing = RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2)
        canvas.drawRoundRect(housing, w / 2, w / 2, fill(HOUSING))
        canvas.drawRoundRect(housing, w / 2, w / 2, stroke(WHITE, edge))
        listOf(LAMP_RED, LAMP_AMBER, LAMP_GREEN).forEachIndexed { i, color ->
            canvas.drawCircle(cx, housing.top + padY + lamp / 2 + i * (lamp + gap), lamp / 2, fill(color))
        }
    }

    /** A small traffic light or stop sign standing at its junction. */
    fun signal(kind: TrafficSignal.Kind, density: Float): Rendered {
        val d = density
        return when (kind) {
            TrafficSignal.Kind.LIGHT -> {
                val bitmap = Bitmap.createBitmap(ceil(17f * d).toInt(), ceil(33f * d).toInt(), Bitmap.Config.ARGB_8888)
                lights(Canvas(bitmap), bitmap.width / 2f, bitmap.height / 2f, lamp = 7f * d, gap = 1.5f * d, padX = 3.5f * d, padY = 3f * d, edge = 1.5f * d)
                Rendered(bitmap, 0.5f, 0.5f)
            }
            TrafficSignal.Kind.STOP -> {
                val size = 24f * d
                val bitmap = Bitmap.createBitmap(ceil(size + 3f * d).toInt(), ceil(size + 3f * d).toInt(), Bitmap.Config.ARGB_8888)
                val canvas = Canvas(bitmap)
                val cx = bitmap.width / 2f
                val cy = bitmap.height / 2f
                // Flat on top, like the sign: the corners start half a side round from north.
                val octagon = Path().apply {
                    for (i in 0 until 8) {
                        val a = PI / 8 + i * PI / 4
                        val x = cx + (size / 2 * cos(a)).toFloat()
                        val y = cy + (size / 2 * sin(a)).toFloat()
                        if (i == 0) moveTo(x, y) else lineTo(x, y)
                    }
                    close()
                }
                canvas.drawPath(octagon, fill(STOP_RED))
                canvas.drawPath(octagon, stroke(WHITE, 1.8f * d))
                canvas.centred("STOP", cx, cy, text(WHITE, 7.5f * d))
                Rendered(bitmap, 0.5f, 0.5f)
            }
        }
    }
}
