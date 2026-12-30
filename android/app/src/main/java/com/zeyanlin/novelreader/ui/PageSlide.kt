package com.zeyanlin.novelreader.ui

import androidx.compose.animation.core.TargetBasedAnimation
import androidx.compose.animation.core.VectorConverter
import androidx.compose.animation.core.spring
import androidx.compose.foundation.gestures.ScrollableState
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.MotionDurationScale
import kotlinx.coroutines.currentCoroutineContext

/**
 * Slides a column to its next page, one [scrollBy] a frame as [autoScroll] does, so that between two frames nobody holds
 * the column. Under `animateScrollBy` it is held throughout, and takes any finger for one that stops it: a tap never arrives.
 */
class PageSlide(private val column: ScrollableState) {
    private var left = 0f
    private var latest = 0
    val isMoving get() = left != 0f

    fun stop() {
        latest++
        left = 0f
    }

    /** Ends the slide where it was going, for the next page to be measured from there. */
    suspend fun land() {
        val rest = left
        stop()
        if (rest != 0f) column.scrollBy(rest)
    }

    /** Given up as soon as a drag or a fling has the column. */
    suspend fun by(distance: Float) {
        stop()
        val mine = latest
        left = distance
        val slide = TargetBasedAnimation(spring(), Float.VectorConverter, 0f, distance)
        val scale = currentCoroutineContext()[MotionDurationScale]?.scaleFactor ?: 1f
        try {
            val began = withFrameNanos { it }
            var played = 0L
            while (played < slide.durationNanos) {
                played = withFrameNanos { if (scale == 0f) slide.durationNanos else ((it - began) / scale).toLong() }
                if (mine != latest || column.isScrollInProgress) break
                left -= column.scrollBy(slide.getValueFromNanos(played) - (distance - left))
            }
        } finally {
            if (mine == latest) stop()
        }
    }
}
