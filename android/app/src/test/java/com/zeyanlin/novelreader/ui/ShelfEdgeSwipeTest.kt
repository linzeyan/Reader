package com.zeyanlin.novelreader.ui

import com.zeyanlin.novelreader.siterules.SiteRule.Kind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShelfEdgeSwipeTest {
    // A row answers a swipe from anywhere inside it; only a touch that starts at the screen's edge may
    // switch shelves, so a swipe next to a delete is never the wrong one.
    @Test
    fun onlyATouchAtTheEdgeCanSwitchShelves() {
        assertEquals(ShelfEdge.LEFT, shelfEdgeAt(5f, 1000f, 32f))
        assertEquals(ShelfEdge.RIGHT, shelfEdgeAt(990f, 1000f, 32f))
        assertNull(shelfEdgeAt(33f, 1000f, 32f))
        assertNull(shelfEdgeAt(500f, 1000f, 32f))
        assertNull(shelfEdgeAt(967f, 1000f, 32f))
    }

    // In from the right is the finger moving left, the way the switch in the bar runs.
    @Test
    fun theFingerMustTravelInwardFarEnough() {
        assertTrue(shelfEdgeTravelled(ShelfEdge.RIGHT, -40f, 40f))
        assertFalse(shelfEdgeTravelled(ShelfEdge.RIGHT, -39f, 40f))
        assertFalse(shelfEdgeTravelled(ShelfEdge.RIGHT, 80f, 40f))
        assertTrue(shelfEdgeTravelled(ShelfEdge.LEFT, 40f, 40f))
        assertFalse(shelfEdgeTravelled(ShelfEdge.LEFT, -80f, 40f))
    }

    // No wrap: the switch is a row, and landing on the novels from the feeds would move the highlight
    // against the finger.
    @Test
    fun theShelvesAreARowNotARing() {
        assertEquals(Kind.COMIC, steppedShelf(Kind.NOVEL, forward = true))
        assertEquals(Kind.FEED, steppedShelf(Kind.COMIC, forward = true))
        assertNull(steppedShelf(Kind.FEED, forward = true))
        assertEquals(Kind.COMIC, steppedShelf(Kind.FEED, forward = false))
        assertNull(steppedShelf(Kind.NOVEL, forward = false))
    }
}
