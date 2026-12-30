package com.zeyanlin.novelreader.ui

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * A scrolling page that turns itself every so often. The reader asked for a page every so many
 * seconds, so the wait must be exactly that, once per page, and must start over wherever the reader
 * took the page themselves: a page they scrolled or tapped to is one they have not read yet.
 */
class PageTurnClockTest {
    private var now = 0L
    private var turns = 0
    private var hasRoom = true

    private fun clock() = PageTurnClock({ now }) {
        turns++
        hasRoom
    }

    private fun PageTurnClock.fireAt(time: Long) = runBlocking { fire(time) }

    @Test
    fun theDefaultIntervalIsInsideTheRangeTheSliderOffers() {
        assertTrue(60 in ReaderSettings.AUTO_TURN_SECONDS)
    }

    @Test
    fun aPageIsHeldForTheIntervalAndThenTurnedOnce() {
        val clock = clock()
        now = 100_000
        clock.setInterval(30)

        clock.fireAt(129_000)
        assertEquals("the page has a second left", 0, turns)

        clock.fireAt(130_000)
        assertEquals(1, turns)
        clock.fireAt(131_000)
        assertEquals("the page just turned to gets a whole interval of its own", 1, turns)
        assertEquals(160_000L, clock.due())
    }

    @Test
    fun switchingOnGivesThePageOnScreenTheWholeInterval() {
        val clock = clock()
        now = 500_000
        clock.setInterval(20)
        assertEquals(520_000L, clock.due())
    }

    @Test
    fun changingTheIntervalCountsTheTimeAlreadySpentOnThePage() {
        val clock = clock()
        now = 0
        clock.setInterval(60)
        now = 40_000
        clock.setInterval(50)
        assertEquals(50_000L, clock.due())
    }

    @Test
    fun aFingerHoldsThePageAndLettingGoStartsItOver() {
        val clock = clock()
        now = 0
        clock.setInterval(10)

        clock.hold(true)
        assertNull(clock.due())
        clock.fireAt(50_000)
        assertEquals("nothing turns under a finger", 0, turns)

        now = 50_000
        clock.hold(false)
        assertEquals(60_000L, clock.due())
    }

    @Test
    fun aPageTurnedByHandStartsTheIntervalOver() {
        val clock = clock()
        now = 0
        clock.setInterval(10)
        now = 8_000
        clock.pageArrived()
        assertEquals(18_000L, clock.due())
    }

    @Test
    fun aPageWithNowhereToTurnSwitchesItselfOffAfterTheLimitNotBefore() {
        val clock = clock()
        var ended = 0
        clock.onRanAground = { ended++ }
        hasRoom = false
        now = 0
        clock.setInterval(10)

        clock.fireAt(10_000)
        assertEquals("a chapter still being fetched is tried again soon", 11_000L, clock.due())
        clock.fireAt(11_000)
        clock.fireAt(13_000)
        assertEquals("a chapter still being fetched is not the end of the book", 0, ended)

        clock.fireAt(15_000)
        assertEquals(1, ended)
        assertFalse(clock.isRunning)
    }

    @Test
    fun textArrivingForgivesTheStall() {
        val clock = clock()
        var ended = 0
        clock.onRanAground = { ended++ }
        hasRoom = false
        now = 0
        clock.setInterval(10)
        clock.fireAt(10_000)
        clock.fireAt(13_000)

        hasRoom = true
        clock.fireAt(14_000)
        assertEquals("the turn landed, so the next page gets its interval", 24_000L, clock.due())

        hasRoom = false
        clock.fireAt(24_000)
        clock.fireAt(27_000)
        assertEquals("the patience starts over, it is not carried forward", 0, ended)
        assertTrue(clock.isRunning)
    }

    /** A drag that begins while the page is sliding cancels that slide. The page is still turning itself as far as the reader is concerned. */
    @Test
    fun aTurnTheReaderTakesOverIsNotTheEndOfTheClock() {
        val clock = PageTurnClock({ now }) { throw CancellationException("a drag took the list") }
        now = 0
        clock.setInterval(10)
        now = 10_000
        clock.fireAt(10_000)
        assertTrue(clock.isRunning)
        assertEquals("where they leave it is a page to give the full time to", 20_000L, clock.due())
    }

    @Test
    fun theComicsOwnIntervalIsInsideTheRangeTheSliderOffers() {
        assertTrue(ReaderSettings(MemoryPrefs(), File("unused")).comicTurnSeconds in ReaderSettings.COMIC_TURN_SECONDS)
    }

    /** A page of a comic can be one panel, taken in at a glance; five seconds of it is waiting. */
    @Test
    fun aComicPageCanBeHeldForAsLittleAsTwoSeconds() {
        assertEquals(2, ReaderSettings.COMIC_TURN_SECONDS.first)
    }

    @Test
    fun noIntervalIsOff() {
        val clock = clock()
        clock.setInterval(null)
        assertFalse(clock.isRunning)
        assertNull(clock.due())
        clock.fireAt(1_000_000)
        assertEquals(0, turns)
    }

    @Test
    fun switchedOffAndOnAgainTheWholeIntervalIsGivenAgain() {
        val clock = clock()
        now = 0
        clock.setInterval(10)
        clock.setInterval(null)
        now = 300_000
        clock.setInterval(10)
        assertEquals("the controls letting go must not turn the page at once", 310_000L, clock.due())
    }

    /** Behind another app nobody reads: no page may turn there, nor the moment the reader is back. */
    @Test
    fun regression_fb20261230e_nothingTurnsWhileTheAppIsOffTheScreen() = runBlocking {
        val onScreen = MutableStateFlow(true)
        val clock = PageTurnClock({ now }) { turns++; true }
        val moving = launch { whileOnScreen(onScreen) { clock.run({ 10 }, { false }) } }
        delay(50)

        onScreen.value = false
        delay(50)
        now = 60_000
        delay(300)
        assertEquals("a page turned with nobody looking", 0, turns)

        onScreen.value = true
        delay(300)
        assertEquals("the page come back to has not had its time", 0, turns)
        now = 70_000
        delay(300)
        assertEquals("and then it goes on by itself", 1, turns)
        moving.cancel()
    }
}
