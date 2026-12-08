package com.zeyanlin.novelreader.ui

import android.content.Intent
import com.zeyanlin.novelreader.ACTION_CONTINUE_READING
import com.zeyanlin.novelreader.continuesReading
import com.zeyanlin.novelreader.data.Book
import com.zeyanlin.novelreader.data.ShelfRow
import com.zeyanlin.novelreader.siterules.SiteRule
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ContinueReadingTest {
    private fun row(id: String, chapterIndex: Int?) = ShelfRow(
        Book("s|$id", "s", id, SiteRule.Kind.NOVEL, id, null, null, null, 0, 0, "c", 0, 0, 0.5, 1, null),
        chapterTitle = chapterIndex?.let { "c" }, chapterIndex = chapterIndex, chapterCount = 1,
    )

    // A book whose chapter the site dropped has nowhere to resume into; the reader still has a book to
    // continue, the one under it, and the shelf is the wrong answer for somebody hundreds of chapters in.
    @Test
    fun skipsABookWhoseChapterWasDropped() {
        assertEquals("b", continuing(listOf(row("a", null), row("b", 3), row("c", 1)))?.book?.siteBookId)
    }

    @Test
    fun nothingToContinueWhenNoBookCanBeOpened() {
        assertNull(continuing(emptyList()))
        assertNull(continuing(listOf(row("a", null))))
    }

    // An intent replayed from recents or a restored activity was honoured when it first arrived;
    // honouring it again would open a book the reader had since closed.
    @Test
    fun aReplayedShortcutDoesNotOpenABookAgain() {
        assertTrue(continuesReading(ACTION_CONTINUE_READING, 0, restored = false))
        assertFalse(continuesReading(ACTION_CONTINUE_READING, 0, restored = true))
        assertFalse(continuesReading(ACTION_CONTINUE_READING, Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY, restored = false))
        assertFalse(continuesReading(Intent.ACTION_MAIN, 0, restored = false))
    }
}
