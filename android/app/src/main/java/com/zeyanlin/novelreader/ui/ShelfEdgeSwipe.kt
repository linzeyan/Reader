package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.unit.dp
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlin.math.abs

internal enum class ShelfEdge { LEFT, RIGHT }

internal val SHELF_ORDER = listOf(SiteRule.Kind.NOVEL, SiteRule.Kind.COMIC, SiteRule.Kind.FEED)

internal fun shelfEdgeAt(x: Float, width: Float, edge: Float): ShelfEdge? = when {
    x <= edge -> ShelfEdge.LEFT
    x >= width - edge -> ShelfEdge.RIGHT
    else -> null
}

internal fun shelfEdgeTravelled(edge: ShelfEdge, dx: Float, distance: Float) =
    if (edge == ShelfEdge.RIGHT) dx <= -distance else dx >= distance

internal fun steppedShelf(current: SiteRule.Kind, forward: Boolean): SiteRule.Kind? {
    val at = SHELF_ORDER.indexOf(current)
    return SHELF_ORDER.getOrNull(at + if (forward) 1 else -1)?.takeIf { at >= 0 }
}

private val EDGE = 32.dp
private val DISTANCE = 40.dp
private val EXCLUDED_HEIGHT = 200.dp

@Composable
internal fun Modifier.shelfEdgeSwipe(onSwipe: (forward: Boolean) -> Unit): Modifier {
    val current by rememberUpdatedState(onSwipe)
    val density = LocalDensity.current
    val slop = LocalViewConfiguration.current.touchSlop
    val edgePx = with(density) { EDGE.toPx() }
    val distancePx = with(density) { DISTANCE.toPx() }
    return pointerInput(Unit) {
        awaitEachGesture {
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            val edge = shelfEdgeAt(down.position.x, size.width.toFloat(), edgePx) ?: return@awaitEachGesture
            var claimed = false
            var taken = false
            while (true) {
                val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id }
                if (change == null || !change.pressed) break
                val dx = change.position.x - down.position.x
                val dy = change.position.y - down.position.y
                if (!claimed) {
                    if (maxOf(abs(dx), abs(dy)) < slop) continue
                    if (abs(dy) >= abs(dx) || !shelfEdgeTravelled(edge, dx, 0f)) break
                    claimed = true
                }
                change.consume()
                if (!taken && shelfEdgeTravelled(edge, dx, distancePx)) {
                    taken = true
                    current(edge == ShelfEdge.RIGHT)
                }
            }
        }
    }
}

@Composable
internal fun BoxScope.ShelfEdgeExclusions() {
    for (side in listOf(Alignment.CenterStart, Alignment.CenterEnd)) {
        Box(Modifier.align(side).size(32.dp, EXCLUDED_HEIGHT).systemGestureExclusion())
    }
}

@Composable
internal fun rememberShelfStepHaptic(): () -> Unit {
    val haptic = LocalHapticFeedback.current
    return { haptic.performHapticFeedback(HapticFeedbackType.TextHandleMove) }
}
