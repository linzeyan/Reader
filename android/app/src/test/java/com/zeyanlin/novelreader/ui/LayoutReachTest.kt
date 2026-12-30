package com.zeyanlin.novelreader.ui

import org.junit.Assert.assertEquals
import org.junit.Test

/** The scrolling reader never lets a chapter's text go, so what it lays the text out into has to be: an evening is a hundred chapters. */
class LayoutReachTest {
    @Test
    fun regression_fb20261230f_onlyTheChaptersNearTheReaderKeepTheirLayouts() {
        // Chapter ids are "site|book|chapter", and one may begin with another.
        val ids = (1..20).map { "site.test|7|$it" }
        val layouts = HashMap<String, Int>()
        for (id in ids) {
            layouts["t|$id"] = 0
            for (paragraph in 0..11) layouts["p|$id|$paragraph"] = paragraph
        }
        layouts.keepChapters(setOf(ids[0], ids[11]))
        val kept = setOf(ids[0], ids[11]).flatMap { id -> listOf("t|$id") + (0..11).map { "p|$id|$it" } }.toSet()
        assertEquals(kept, layouts.keys)
    }

    /** A paragraph on the screen without its layout cannot be pressed on or marked, and is not laid out again until it leaves. */
    @Test
    fun aScreenOfOneLineChaptersKeepsAllOfThem() {
        val ids = (1..40).map { "site.test|7|$it" }
        assertEquals(ids.subList(12, 38).toSet(), chaptersInReach(ids, top = ids[19], bottom = ids[30]))
        assertEquals("nothing above the first chapter", ids.subList(0, 9).toSet(), chaptersInReach(ids, ids[0], ids[1]))
        assertEquals("nothing below the last", ids.subList(32, 40).toSet(), chaptersInReach(ids, ids[39], ids[39]))
    }
}
