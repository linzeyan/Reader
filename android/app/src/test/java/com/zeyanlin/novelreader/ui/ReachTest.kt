package com.zeyanlin.novelreader.ui

import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ReachTest {
    private var pulledAtTop by mutableStateOf(false)

    /**
     * fb20261228a: 「章節過短 不滿一頁 就無法點擊 滑動翻頁 … 之前好像有最後一章 也是這樣」. A last chapter shorter than
     * the screen does not scroll, so pulling it down or tapping back is all the reader can do, and neither
     * reached the code that loads the chapter before.
     */
    @Test
    fun regression_fb20261228a_everyPullOnAChapterThatCannotScrollAsksForTheOneBefore() = runBlocking {
        val seen = mutableListOf<Reach>()
        val reading = launch(Dispatchers.Unconfined) { LazyListState().reach { pulledAtTop }.collect { seen += it } }
        suspend fun set(pulled: Boolean) {
            pulledAtTop = pulled
            Snapshot.sendApplyNotifications()
            yield()
        }
        assertFalse("nobody has headed back yet", seen.last().headingBack)

        set(true)
        assertTrue("a pull that moves nothing still has to be heard", seen.last().headingBack)

        // The chapter before did not load, which clears the pull: the next one has to be heard as well.
        set(false)
        val heard = seen.size
        set(true)
        assertEquals(heard + 1, seen.size)
        assertTrue(seen.last().headingBack)
        reading.cancel()
    }
}
