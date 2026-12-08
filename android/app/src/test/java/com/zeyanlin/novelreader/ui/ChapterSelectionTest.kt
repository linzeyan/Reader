package com.zeyanlin.novelreader.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ChapterSelectionTest {
    private val rows = (1..10).map { "c$it" }

    private fun tap(selection: Set<String>, anchor: RangeAnchor?, id: String): Pair<Set<String>, RangeAnchor?> {
        val new = if (id in selection) selection - id else selection + id
        return new to anchorAfter(anchor, selection, new)
    }

    @Test
    fun longPressAfterATickTicksTheRange() {
        val (selection, anchor) = tap(emptySet(), null, "c2")
        assertEquals((2..6).map { "c$it" }.toSet(), extendRange(rows, anchor, selection, "c6").selection)
    }

    @Test
    fun anUntickMakesAnUntickingAnchor() {
        val (_, anchor) = tap(rows.toSet(), null, "c5")
        assertEquals(RangeAnchor("c5", false), anchor)
    }

    @Test
    fun longPressAfterAnUntickUnticksTheRangeBothEndsIncluded() {
        val (selection, anchor) = tap(rows.toSet(), null, "c5")
        assertEquals((6..10).map { "c$it" }.toSet(), extendRange(rows, anchor, selection, "c1").selection)
    }

    @Test
    fun theAnchorMovesToThePressedRowSoPressThenPressChains() {
        val first = extendRange(rows, RangeAnchor("c2", true), setOf("c2"), "c4")
        assertEquals(RangeAnchor("c4", true), first.anchor)
        assertEquals((2..7).map { "c$it" }.toSet(), extendRange(rows, first.anchor, first.selection, "c7").selection)
    }

    @Test
    fun withoutAnAnchorAPressTicksOneRow() {
        assertEquals(RangeResult(setOf("c3"), RangeAnchor("c3", true)), extendRange(rows, null, emptySet(), "c3"))
    }

    @Test
    fun rangeStaysWithinTheFilteredRows() {
        val filtered = listOf("c1", "c5", "c9")
        assertEquals(setOf("c1", "c5", "c9"), extendRange(filtered, RangeAnchor("c1", true), setOf("c1"), "c9").selection)
    }

    @Test
    fun bulkChangesLeaveTheAnchorAlone() {
        val anchor = RangeAnchor("c2", true)
        assertEquals(anchor, anchorAfter(anchor, setOf("c2"), setOf("c2", "c3", "c4")))
    }

    @Test
    fun anAnchorTurnedTheOtherWayByABulkChangeIsGone() {
        assertNull(anchorAfter(RangeAnchor("c2", true), setOf("c2", "c3", "c4"), setOf("c3")))
    }
}
