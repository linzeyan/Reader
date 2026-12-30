package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.MutatePriority
import androidx.compose.foundation.gestures.ScrollableState
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.runtime.BroadcastFrameClock
import androidx.compose.ui.MotionDurationScale
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext

private const val PAGE = 2_000f

/**
 * fb20261230g: on Android a tap on a page still sliding stopped it where it was, in comics and in the scrolling reader.
 * Tapped every half second, 200 taps made 100 turns, none of them whole. Each tap is a page the reader asked for.
 */
class PageSlideTest {
    private var offset = 0f
    private var end = Float.MAX_VALUE
    private val column = ScrollableState { delta ->
        val before = offset
        offset = (offset + delta).coerceIn(0f, end)
        offset - before
    }
    private val slide = PageSlide(column)
    private val clock = BroadcastFrameClock()
    private var now = 0L

    private fun reading(context: CoroutineContext = EmptyCoroutineContext, walk: suspend CoroutineScope.() -> Unit) = runBlocking(clock + context) {
        walk()
        coroutineContext.cancelChildren()
    }

    private suspend fun frames(count: Int) = repeat(count) {
        yield()
        now += 16_000_000
        clock.sendFrame(now)
        yield()
    }

    /** What a tap does in both readers: the page is measured from where the last one was going. */
    private fun CoroutineScope.tap(forward: Boolean = true) = launch {
        slide.land()
        slide.by(if (forward) PAGE else -PAGE)
    }

    /** Between two frames is when a finger is heard, and a column that says it is scrolling then keeps the finger to itself. */
    @Test
    fun regression_fb20261230g_aTapOnASlidingPageIsStillATap() = reading {
        tap()
        frames(6)
        assertTrue("the page is on its way, at $offset", offset > 0f && offset < PAGE)
        assertFalse("the column took the tap for a finger stopping it", column.isScrollInProgress)
    }

    @Test
    fun regression_fb20261230g_everyTapIsAPageHoweverSoonItComes() = reading {
        for (apart in listOf(30, 12, 5, 1)) {
            offset = 0f
            repeat(40) {
                tap()
                frames(apart)
            }
            frames(60)
            assertEquals("40 taps, $apart frames apart", 40 * PAGE, offset, 1f)
        }
    }

    @Test
    fun regression_fb20261230g_aTapBackIsAPageBackFromWhereTheLastOneWasGoing() = reading {
        offset = 5 * PAGE
        tap()
        frames(4)
        tap(forward = false)
        frames(60)
        assertEquals(5 * PAGE, offset, 1f)
    }

    @Test
    fun atTheEndThePagesStopAndTheWayBackStartsThere() = reading {
        end = 2.5f * PAGE
        repeat(5) {
            tap()
            frames(5)
        }
        frames(60)
        assertEquals(end, offset, 0f)
        tap()
        frames(5)
        tap(forward = false)
        frames(60)
        assertEquals(end - PAGE, offset, 1f)
    }

    /** A chapter let go above the reader takes its height off every place below it, the one being slid to included. */
    @Test
    fun aChapterLetGoAboveTakesTheDestinationWithIt() = reading {
        offset = 3 * PAGE
        tap()
        frames(4)
        offset -= PAGE
        frames(60)
        assertEquals(3 * PAGE, offset, 1f)
    }

    @Test
    fun aFingerThatDragsHasThePage() = reading {
        tap()
        frames(4)
        val finger = launch {
            column.scroll(MutatePriority.UserInput) {
                scrollBy(-30f)
                awaitCancellation()
            }
        }
        yield()
        val held = offset
        frames(60)
        assertEquals("the page went on under the finger", held, offset, 0f)
        assertFalse(slide.isMoving)

        finger.cancel()
        frames(2)
        tap()
        frames(60)
        assertEquals("and the next page is from where they left it", held + PAGE, offset, 1f)
    }

    /** A flick can be over before the next frame: what it left running is the reader's, not the slide's to stop. */
    @Test
    fun aFlickIsNotStopped() = reading {
        tap()
        frames(4)
        launch { column.scroll { awaitCancellation() } }
        yield()
        val left = offset
        frames(10)
        assertEquals(left, offset, 0f)
        assertTrue("the slide took the column back", column.isScrollInProgress)
    }

    @Test
    fun aJumpIsNotSlidAwayFrom() = reading {
        tap()
        frames(4)
        slide.stop()
        offset = 0f
        frames(60)
        assertEquals(0f, offset, 0f)
        assertFalse(slide.isMoving)
    }

    /** The pages that turn themselves wait for one the reader turned. */
    @Test
    fun itSaysWhenItIsMoving() = reading {
        assertFalse(slide.isMoving)
        tap()
        frames(4)
        assertTrue(slide.isMoving)
        frames(60)
        assertFalse(slide.isMoving)
    }

    @Test
    fun withAnimationsOffThePageIsThereAtOnce() = reading(
        object : MotionDurationScale {
            override val scaleFactor = 0f
        },
    ) {
        tap()
        frames(3)
        assertEquals(PAGE, offset, 0f)
    }

    @Test
    fun onePageIsExactlyOnePage() = reading {
        column.scrollBy(7f)
        tap()
        frames(60)
        assertEquals(7f + PAGE, offset, 0f)
    }
}
