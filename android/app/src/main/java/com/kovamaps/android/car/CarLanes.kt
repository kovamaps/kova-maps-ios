package com.kovamaps.android.car

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import androidx.car.app.navigation.model.LaneDirection
import com.kovamaps.android.data.lanes.LaneGuidanceService.Indication
import com.kovamaps.android.data.lanes.LaneGuidanceService.Lane

/** Lane guidance in the form the car host takes it: a shape per lane marking, and one picture of the strip. */
object CarLanes {
    fun shape(indication: Indication): Int = when (indication) {
        Indication.LEFT -> LaneDirection.SHAPE_NORMAL_LEFT
        // A merge leans to its side; it is not a turn. The picture below draws it the same way.
        Indication.SLIGHT_LEFT, Indication.MERGE_LEFT -> LaneDirection.SHAPE_SLIGHT_LEFT
        Indication.SHARP_LEFT -> LaneDirection.SHAPE_SHARP_LEFT
        Indication.RIGHT -> LaneDirection.SHAPE_NORMAL_RIGHT
        Indication.SLIGHT_RIGHT, Indication.MERGE_RIGHT -> LaneDirection.SHAPE_SLIGHT_RIGHT
        Indication.SHARP_RIGHT -> LaneDirection.SHAPE_SHARP_RIGHT
        Indication.REVERSE -> LaneDirection.SHAPE_U_TURN_LEFT
        Indication.THROUGH, Indication.NONE -> LaneDirection.SHAPE_STRAIGHT
    }

    /** Which way each marking's arrow leans, in degrees clockwise from straight ahead. */
    private fun lean(indication: Indication): Float = when (indication) {
        Indication.LEFT -> -90f
        Indication.SLIGHT_LEFT, Indication.MERGE_LEFT -> -40f
        Indication.SHARP_LEFT -> -135f
        Indication.RIGHT -> 90f
        Indication.SLIGHT_RIGHT, Indication.MERGE_RIGHT -> 40f
        Indication.SHARP_RIGHT -> 135f
        Indication.REVERSE -> 180f
        Indication.THROUGH, Indication.NONE -> 0f
    }

    /**
     * The strip as one picture, 64 px a lane: each lane an arrow that runs up its stem and bends
     * the way the marking points. Lanes to be in are white; the rest are dim.
     */
    fun image(lanes: List<Lane>, cell: Int = 64): Bitmap {
        val bitmap = Bitmap.createBitmap(cell * lanes.size.coerceAtLeast(1), cell, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; strokeWidth = cell * 0.09f; strokeCap = Paint.Cap.ROUND; strokeJoin = Paint.Join.ROUND }
        val divider = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(90, 255, 255, 255); strokeWidth = 2f }
        lanes.forEachIndexed { index, lane ->
            val left = index * cell.toFloat()
            if (index > 0) canvas.drawLine(left, cell * 0.15f, left, cell * 0.85f, divider)
            // The same two arrows the phone shows, the ones that serve the turn first.
            // Dim arrows first, so a bright one is never drawn over.
            for ((indication, bright) in com.kovamaps.android.ui.navigation.laneArrows(lane).sortedBy { it.second }) {
                stroke.color = if (bright) Color.WHITE else Color.argb(110, 255, 255, 255)
                if (indication == Indication.REVERSE) uTurn(canvas, left + cell / 2f, cell.toFloat(), stroke)
                else arrow(canvas, left + cell / 2f, cell.toFloat(), lean(indication), stroke)
            }
        }
        return bitmap
    }

    /** A hook: up the right of the cell, over, and back down the left to an arrowhead. Not the stem the other arrows share. */
    private fun uTurn(canvas: Canvas, cx: Float, cell: Float, paint: Paint) {
        val right = cx + cell * 0.14f
        val left = cx - cell * 0.14f
        val top = cell * 0.3f
        val path = Path()
        path.moveTo(right, cell * 0.88f)
        path.lineTo(right, top)
        path.arcTo(left, top - cell * 0.14f, right, top + cell * 0.14f, 0f, -180f, false)
        path.lineTo(left, cell * 0.66f)
        path.moveTo(left - cell * 0.1f, cell * 0.54f); path.lineTo(left, cell * 0.66f); path.lineTo(left + cell * 0.1f, cell * 0.54f)
        canvas.drawPath(path, paint)
    }

    private fun arrow(canvas: Canvas, cx: Float, cell: Float, lean: Float, paint: Paint) {
        val bend = cell * 0.55f
        val reach = cell * 0.3f
        val angle = Math.toRadians(lean.toDouble())
        val tipX = cx + (Math.sin(angle) * reach).toFloat()
        val tipY = bend - (Math.cos(angle) * reach).toFloat()
        val path = Path()
        path.moveTo(cx, cell * 0.88f)
        path.lineTo(cx, bend)
        path.lineTo(tipX, tipY)
        // The arrowhead: two short barbs back from the tip.
        for (side in listOf(-1, 1)) {
            val barb = angle + Math.PI + side * Math.toRadians(32.0)
            path.moveTo(tipX, tipY)
            path.lineTo(tipX + (Math.sin(barb) * cell * 0.14f).toFloat(), tipY - (Math.cos(barb) * cell * 0.14f).toFloat())
        }
        canvas.drawPath(path, paint)
    }
}
