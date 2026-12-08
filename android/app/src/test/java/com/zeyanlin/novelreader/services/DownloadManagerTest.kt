package com.zeyanlin.novelreader.services

import com.zeyanlin.novelreader.data.Book
import com.zeyanlin.novelreader.data.Chapter
import com.zeyanlin.novelreader.network.WebFetcher
import com.zeyanlin.novelreader.services.DownloadManager.Hold
import com.zeyanlin.novelreader.services.DownloadManager.Status
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * The rules that keep a download queue from eating itself or hammering a walled host. Each is
 * driven through the public surface against a stand-in site, on runBlocking's single thread,
 * which is the main thread's ordering in miniature.
 */
class DownloadManagerTest {
    @get:Rule
    val folder = TemporaryFolder()

    private val queueFile by lazy { File(folder.root, "DownloadQueue.json") }
    private val store by lazy { DownloadQueueStore(queueFile) }

    /** What the stand-in site does with each chapter id: land it unless told otherwise. */
    private val site = mutableMapOf<String, suspend () -> Unit>()

    /** Pages the stand-in site would not give up, per chapter id. */
    private val missing = mutableMapOf<String, Int>()
    private val pages = mutableMapOf<String, Int>()
    private val traced = mutableListOf<String>()
    private val fetched = mutableListOf<String>()
    private val opened = mutableListOf<String>()
    private val closed = mutableListOf<String>()

    private fun CoroutineScope.manager() = DownloadManager(this, RequestPacer(0.0..0.001), store, { host ->
        opened += host
        DownloadManager.Fetcher({ _, _, chapter ->
            fetched += chapter.siteChapterId
            site[chapter.siteChapterId]?.invoke()
            DownloadManager.Fetched(pages[chapter.siteChapterId], missing[chapter.siteChapterId] ?: 0)
        }) { closed += host }
    }, rest = {}, trace = { traced += it })

    private fun fetchedFrom(prefix: String) = fetched.filter { it.startsWith(prefix) }

    private suspend fun DownloadManager.settled() = state.first { !it.isBusy }

    @Test
    fun threeFailuresInARowHoldTheBookAndTheBooksBehindItCarryOn() = runBlocking {
        val a = book("a", "a.com")
        for (id in listOf("a1", "a2", "a3", "a4")) site[id] = { error("unreadable") }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2", "a3", "a4"))
        queue.start(book("b", "b.com"), rule("b.com"), chapters(book("b", "b.com"), "b1", "b2"))
        val state = queue.settled()

        val held = state.job(a.id)!!
        assertEquals(Hold.PAUSED, held.hold)
        assertTrue(held.note!!.startsWith("連續多章下載失敗"))
        // Every chapter the streak passed over is kept, not just the third: none had a fair go.
        assertEquals(listOf("a1", "a2", "a3", "a4"), held.remaining.map { it.siteChapterId })
        assertEquals(0, held.completed)
        assertNull("the next book went ahead", state.job("b|b"))
        assertEquals(listOf("a1", "a2", "a3"), fetchedFrom("a"))
        assertEquals(listOf("b1", "b2"), fetchedFrom("b"))
        // A streak is a judgement about this moment: the next launch gets a fresh attempt.
        assertFalse(persisted().single().paused)
    }

    /**
     * A book is done when every chapter has been tried, not when every chapter has landed. A
     * failed chapter used to leave the queue as it failed, so a download that lost two on a bad
     * connection came to rest looking finished and the gap was found later, offline.
     */
    @Test
    fun chaptersThatFailedStayQueuedWhenTheRestOfTheBookIsDone() = runBlocking {
        val a = book("a", "a.com")
        site["a2"] = { error("unreadable") }
        site["a4"] = { error("unreadable") }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2", "a3", "a4", "a5"))
        val state = queue.settled()

        // Walked past rather than stopping the book: the rest of it still came down.
        assertEquals(listOf("a1", "a2", "a3", "a4", "a5"), fetched)
        assertEquals(Status.PAUSED, state.status)
        val held = state.job(a.id)!!
        assertEquals(Hold.PAUSED, held.hold)
        assertEquals("…holding them, in book order", listOf("a2", "a4"), held.remaining.map { it.siteChapterId })
        assertEquals(3, held.completed)
        assertEquals("有 2 章下載失敗，按繼續再試一次。", state.describe(held))
        assertEquals(2, state.remainingCount)
        // Not the reader's pause: the next launch tries them again by itself.
        assertEquals(listOf(false), persisted().map { it.paused })
        assertEquals(listOf("a2", "a4"), persisted().single().siteChapterIds)

        // Resume is how they are tried again.
        site.clear()
        queue.resumeBook(a.id)
        assertEquals(Status.FINISHED, queue.settled().status)
        assertEquals(listOf("a2", "a4"), fetched.drop(5))
        assertFalse("a finished queue leaves no file to restore", queueFile.exists())
    }

    /** Asking again for a book with chapters set aside gives them another go, in book order. */
    @Test
    fun askingAgainForABookPutsItsFailedChaptersBackInFront() = runBlocking {
        val a = book("a", "a.com")
        site["a1"] = { error("unreadable") }
        val queue = manager()
        val all = chapters(a, "a1", "a2")
        queue.start(a, rule("a.com"), all)
        assertEquals(Hold.PAUSED, queue.settled().job(a.id)!!.hold)

        site.clear()
        queue.start(a, rule("a.com"), all.map { if (it.siteChapterId == "a2") it.copy(downloadedAt = 1) else it })
        assertEquals(Status.FINISHED, queue.settled().status)
        assertEquals(listOf("a1", "a2", "a1"), fetched)
    }

    /**
     * A comic chapter short a page still lands — it is readable — but the gap is said on the
     * book's row while the download runs, not found later offline.
     */
    @Test
    fun aChapterShortOfPagesLandsAndSaysHowManyWereMissing() = runBlocking {
        val a = book("a", "a.com")
        missing["a1"] = 2
        val gate = CompletableDeferred<Unit>()
        site["a2"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2"))
        while (fetched.size < 2) yield()

        val state = queue.state.value
        val job = state.job(a.id)!!
        assertEquals(1, job.completed)
        assertEquals("a1：有 2 頁取不到，其餘已儲存。", state.describe(job))
        gate.complete(Unit)
        assertEquals(Status.FINISHED, queue.settled().status)
    }

    @Test
    fun aWallHoldsItsHostWaitsForTheRestAndGivesUpIfTheCheckDidNotTake() = runBlocking {
        val a = book("a", "a.com")
        val sibling = book("a2", "a.com")
        val b = book("b", "b.com")
        val walls = mutableListOf<DownloadManager.Wall?>()
        site["a1"] = { throw WebFetcher.FetchError.ChallengePresented("https://a.com/check") }
        val queue = manager()
        site["b1"] = { walls += queue.state.value.pendingChallenge }
        site["b2"] = { walls += queue.state.value.pendingChallenge }
        queue.start(a, rule("a.com"), chapters(a, "a1"))
        queue.start(sibling, rule("a.com"), chapters(sibling, "s1"))
        queue.start(b, rule("b.com"), chapters(b, "b1", "b2"))
        val state = queue.settled()

        // The sibling was never tried: it would only have met the same wall.
        assertEquals(listOf("a1", "b1", "b2"), fetched)
        assertEquals(listOf(Hold.WALL, Hold.WALL), state.jobs.map { it.hold })
        // The sheet takes the one web view, so it waited until the other host's book was done.
        assertEquals(listOf(null, null), walls)
        assertEquals("https://a.com/check", state.pendingChallenge!!.url)
        assertTrue(persisted().none { it.paused })

        // Closed without solving: the same wall again pauses the host rather than reopening the sheet.
        queue.retryAfterWall()
        val after = queue.settled()
        assertNull(after.pendingChallenge)
        assertEquals(listOf(Hold.PAUSED, Hold.PAUSED), after.jobs.map { it.hold })
        assertTrue(after.jobs.all { it.note == "驗證沒有通過，這本已暫停。按「繼續」再試一次。" })
    }

    /**
     * A sign-in is the same wall to the queue — nothing it does alone gets the next chapter, and
     * grinding through the book would bury the one message that matters — but the sheet it puts
     * up has to ask for a sign-in, on the site's form.
     */
    @Test
    fun aSignInHoldsItsHostAndPutsUpTheSignInForm() = runBlocking {
        val a = book("a", "a.com")
        site["a1"] = { throw WebFetcher.FetchError.SignInRequired("https://a.com/member/login") }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2"))
        val state = queue.settled()

        assertEquals(listOf("a1"), fetched)
        assertEquals(listOf("a1", "a2"), state.job(a.id)!!.remaining.map { it.siteChapterId })
        assertEquals(Hold.WALL, state.job(a.id)!!.hold)
        assertEquals("https://a.com/member/login", state.pendingChallenge!!.url)
        assertTrue(state.pendingChallenge.signIn)
    }

    @Test
    fun leavingTheAppFinishesTheChapterOnTheWireThenPauses() = runBlocking {
        val a = book("a", "a.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2", "a3"))
        while (fetched.isEmpty()) yield()
        var released = false
        queue.stopAfterCurrentChapter("App 進入背景") { released = true }
        gate.complete(Unit)
        val state = queue.settled()

        assertEquals(listOf("a1"), fetched)
        assertEquals(Status.PAUSED, state.status)
        assertEquals("App 進入背景", state.lastError)
        assertEquals(listOf("a2", "a3"), state.job(a.id)!!.remaining.map { it.siteChapterId })
        assertTrue(released)
        assertTrue(state.canResume)
    }

    @Test
    fun eachDownloadedChapterTracesItsDurationAndAComicsPages() = runBlocking {
        val a = book("a", "a.com")
        pages["a1"] = 160
        site["a1"] = { delay(120) }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2"))
        queue.settled()
        val ok = traced.filter { it.startsWith("dl ok") }
        assertEquals(2, ok.size)
        assertTrue(ok[0], Regex("""dl ok left=1 missing=0 after=\d+\.\d pages=160""").matches(ok[0]))
        assertTrue(ok[0], ok[0].substringAfter("after=").substringBefore(" ").toDouble() >= 0.1)
        assertTrue(ok[1], Regex("""dl ok left=0 missing=0 after=\d+\.\d""").matches(ok[1]))
    }

    /** Back in the app mid-rest or mid-chapter: the queue must not stop on arrival. */
    @Test
    fun comingBackBeforeTheDrainLandedKeepsTheQueueGoing() = runBlocking {
        val a = book("a", "a.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1", "a2"))
        while (fetched.isEmpty()) yield()
        queue.stopAfterCurrentChapter("App 進入背景")
        queue.keepRunning()
        gate.complete(Unit)
        val state = queue.settled()
        assertEquals(Status.FINISHED, state.status)
        assertEquals(listOf("a1", "a2"), fetched)
    }

    @Test
    fun onlyTheReadersOwnPauseIsWrittenDown() = runBlocking {
        val a = book("a", "a.com")
        val b = book("b", "b.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("a.com"), chapters(a, "a1"))
        queue.start(b, rule("b.com"), chapters(b, "b1"))
        queue.pauseBook(b.id)
        assertEquals(listOf(false, true), persisted().map { it.paused })
        queue.cancel()
        assertFalse(queueFile.exists())
    }

    @Test
    fun aRestoredQueueDropsWhatLandedAndWaitsForAnUnmeteredConnection() = runBlocking {
        val a = book("a", "a.com")
        val stored = chapters(a, "a1", "a2", "a3").mapIndexed { i, c -> if (i == 1) c.copy(downloadedAt = 1) else c }
        store.save(
            listOf(
                PersistedDownloadQueue.Entry("gone|1", listOf("x")),
                PersistedDownloadQueue.Entry(a.id, listOf("a1", "a2", "a3")),
            ),
        )
        var connection = Connection.UNKNOWN
        val queue = manager()
        val restorer = DownloadQueueRestorer(
            store, queue,
            book = { if (it == a.id) a else null }, chapters = { stored }, rule = { rule("a.com") },
            policy = { NetworkPolicy.WIFI_ONLY }, connection = { connection },
        )
        restorer.restore()
        // A deleted book and a chapter that has since landed are dropped; nothing goes out yet.
        assertEquals(listOf("a1", "a3"), queue.state.value.jobs.single().remaining.map { it.siteChapterId })
        assertEquals(Status.PAUSED, queue.state.value.status)

        // Cellular under Wi-Fi only: consent did not survive the process, so it stays put and says why.
        connection = Connection.CELLULAR
        restorer.connectionChanged()
        assertEquals(DownloadQueueRestorer.CELLULAR_PAUSED, queue.state.value.lastError)
        assertTrue(fetched.isEmpty())
    }

    @Test
    fun aRestoredQueueOnWifiResumesButKeepsTheReadersPause() = runBlocking {
        val a = book("a", "a.com")
        val c = book("c", "c.com")
        store.save(
            listOf(
                PersistedDownloadQueue.Entry(a.id, listOf("a1"), paused = true),
                PersistedDownloadQueue.Entry(c.id, listOf("c1")),
            ),
        )
        val queue = manager()
        val books = listOf(a, c).associateBy { it.id }
        DownloadQueueRestorer(
            store, queue,
            book = { books[it] }, chapters = { id -> chapters(books.getValue(id), if (id == a.id) "a1" else "c1") },
            rule = { rule("$it.com") }, policy = { NetworkPolicy.WIFI_ONLY }, connection = { Connection.WIFI },
        ).restore()
        val state = queue.settled()
        assertEquals(listOf("c1"), fetched)
        assertEquals(Hold.PAUSED, state.job(a.id)!!.hold)
    }

    /**
     * The report this exists for: comics from one site sat waiting behind every novel queued ahead
     * of them from another. Two sites are two lanes on the wire at once, each with its own fetcher;
     * a second book from a site already running waits its turn behind the first.
     */
    @Test
    fun booksFromDifferentSitesDownloadSideBySide() = runBlocking {
        val a = book("a", "novels.com")
        val c = book("c", "novels.com")
        val b = book("b", "comics.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        site["b1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1"))
        queue.start(c, rule("novels.com"), chapters(c, "c1"))
        queue.start(b, rule("comics.com"), chapters(b, "b1"))
        while (fetched.size < 2) yield()

        val running = queue.state.value
        assertEquals(setOf(a.id, b.id), running.activeBookIds)
        assertFalse("a site still takes its books one at a time", running.isDownloading(c.id))
        assertEquals(listOf("novels.com", "comics.com"), opened)

        gate.complete(Unit)
        assertEquals(Status.FINISHED, queue.settled().status)
        assertEquals(listOf("a1", "c1"), fetchedFrom("a") + fetchedFrom("c"))
        assertEquals(listOf("b1"), fetchedFrom("b"))
        assertEquals("one fetcher per lane, the next book on the site keeping it", listOf("novels.com", "comics.com"), opened)
        assertEquals("…and each given back once its lane is done", opened.toSet(), closed.toSet())
        assertEquals(2, closed.size)
    }

    /** Each lane is a web view, and a low-end phone holds only so many: a fourth site waits for a lane to free up. */
    @Test
    fun aFourthSiteWaitsForALaneToFreeUp() = runBlocking {
        val sites = listOf("a", "b", "c", "d")
        val books = sites.map { book(it, "$it.com") }
        val gate = CompletableDeferred<Unit>()
        for (s in sites.take(3)) site["${s}1"] = { gate.await() }
        val queue = manager()
        for ((s, b) in sites.zip(books)) queue.start(b, rule("$s.com"), chapters(b, "${s}1"))
        while (fetched.size < 3) yield()

        assertEquals(DownloadManager.MAX_LANES, queue.state.value.activeBookIds.size)
        assertFalse(queue.state.value.isDownloading(books[3].id))
        assertEquals(listOf("a.com", "b.com", "c.com"), opened)

        gate.complete(Unit)
        assertEquals(Status.FINISHED, queue.settled().status)
        assertEquals(listOf("d1"), fetchedFrom("d"))
        assertEquals(4, closed.size)
    }

    /** A book added while another site is downloading starts straight away, not behind a queue it has nothing to do with. */
    @Test
    fun aBookFromAnotherSiteStartsWhileTheQueueIsRunning() = runBlocking {
        val a = book("a", "novels.com")
        val b = book("b", "comics.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1"))
        while (fetched.isEmpty()) yield()

        queue.start(b, rule("comics.com"), chapters(b, "b1", "b2"))
        while (fetchedFrom("b").size < 2) yield()

        assertEquals("comics.com finished while novels.com was still on the wire", listOf("a1", "b1", "b2"), fetched)
        assertEquals(setOf(a.id), queue.state.value.activeBookIds)
        gate.complete(Unit)
        assertEquals(Status.FINISHED, queue.settled().status)
    }

    /** Holding one site's book is not holding the other site's: its lane carries on. */
    @Test
    fun pausingOneSitesBookLeavesTheOtherSiteRunning() = runBlocking {
        val a = book("a", "novels.com")
        val b = book("b", "comics.com")
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gate.await() }
        site["b1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1"))
        queue.start(b, rule("comics.com"), chapters(b, "b1"))
        while (fetched.size < 2) yield()

        queue.pauseBook(a.id)

        val state = queue.state.value
        assertTrue(state.isBusy)
        assertEquals(setOf(b.id), state.activeBookIds)
        assertEquals(Hold.PAUSED, state.job(a.id)!!.hold)
        repeat(5) { yield() }
        assertEquals("the paused lane's fetcher is given back", listOf("novels.com"), closed)
        queue.cancel()
    }

    /**
     * A site failing over and over says nothing about another one: three failures in a row across
     * two sites hold neither, because each lane counts only its own.
     */
    @Test
    fun aFailureStreakBelongsToItsOwnSite() = runBlocking {
        val a = book("a", "novels.com")
        val b = book("b", "comics.com")
        site["a1"] = { error("unreadable") }
        site["a2"] = { error("unreadable") }
        // Lands only once the other site has failed too, so three failures come before any success.
        site["a3"] = { while ("b1" !in fetched) yield() }
        site["b1"] = { error("unreadable") }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1", "a2", "a3"))
        queue.start(b, rule("comics.com"), chapters(b, "b1", "b2"))
        val state = queue.settled()

        assertEquals(listOf("a1", "a2", "a3"), fetchedFrom("a"))
        assertEquals(listOf("b1", "b2"), fetchedFrom("b"))
        assertEquals("有 2 章下載失敗，按繼續再試一次。", state.job(a.id)!!.note)
        assertEquals("有 1 章下載失敗，按繼續再試一次。", state.job(b.id)!!.note)
        assertTrue(traced.none { it.startsWith("dl streak") })
    }

    /** Leaving the app stops every lane after its chapter, and lets the caller go only once the last has stopped. */
    @Test
    fun aDrainReleasesTheCallerOnlyWhenEveryLaneHasStopped() = runBlocking {
        val a = book("a", "novels.com")
        val b = book("b", "comics.com")
        val gateA = CompletableDeferred<Unit>()
        val gateB = CompletableDeferred<Unit>()
        site["a1"] = { gateA.await() }
        site["b1"] = { gateB.await() }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1", "a2"))
        queue.start(b, rule("comics.com"), chapters(b, "b1", "b2"))
        while (fetched.size < 2) yield()
        var released = false
        queue.stopAfterCurrentChapter("App 進入背景") { released = true }

        gateA.complete(Unit)
        while (queue.state.value.isDownloading(a.id)) yield()
        assertFalse("the other site's chapter is still on the wire", released)
        assertTrue(queue.state.value.isBusy)

        gateB.complete(Unit)
        val state = queue.settled()
        assertTrue("the last lane stopping is the queue at rest", released)
        assertEquals(listOf("a1", "b1"), fetched.sorted())
        assertEquals("App 進入背景", state.lastError)
        assertTrue(state.canResume)
    }

    // fb20261113a: back in the app a second after leaving it, the queue still stopped by itself
    // minutes later and sat idle until the reader tapped resume. Coming back has to call the
    // wind-down off: every lane going again, the one that had already stopped included.
    @Test
    fun comingBackWhileDrainingRestartsTheLaneThatAlreadyWoundDown() = runBlocking {
        val a = book("a", "novels.com")
        val b = book("b", "comics.com")
        val gateA = CompletableDeferred<Unit>()
        val gate = CompletableDeferred<Unit>()
        site["a1"] = { gateA.await() }
        site["b1"] = { gate.await() }
        val queue = manager()
        queue.start(a, rule("novels.com"), chapters(a, "a1", "a2"))
        queue.start(b, rule("comics.com"), chapters(b, "b1"))
        while (fetched.size < 2) yield()
        var released = false
        queue.stopAfterCurrentChapter("App 進入背景") { released = true }
        gateA.complete(Unit)
        while (queue.state.value.isDownloading(a.id)) yield()
        assertEquals("precondition: one lane already wound down", setOf(b.id), queue.state.value.activeBookIds)

        queue.keepRunning()

        assertTrue("the background hold is handed back once nothing needs it", released)
        assertEquals("the lane that wound down goes again", setOf(a.id, b.id), queue.state.value.activeBookIds)
        gate.complete(Unit)
        val state = queue.settled()
        assertEquals(Status.FINISHED, state.status)
        assertEquals(listOf("a1", "a2"), fetchedFrom("a"))
    }

    private fun persisted() = (store.load() as DownloadQueueStore.Stored.Queue).queue.books

    private fun book(id: String, host: String) = Book(
        Book.makeId(host.substringBefore('.'), id), host.substringBefore('.'), id, SiteRule.Kind.NOVEL, id, null, null, null,
        0, 0, null, null, null, null, null, null,
    )

    private fun chapters(book: Book, vararg ids: String) =
        ids.mapIndexed { i, id -> Chapter(Chapter.makeId(book.id, id), book.id, id, i, id, "https://x/$id", null, null) }

    private fun rule(host: String) = SiteRule(
        id = host.substringBefore('.'), name = host, host = host,
        urls = SiteRule.UrlTemplates("https://$host/{bookId}", "https://$host/{bookId}", "https://$host/{bookId}/{chapterId}"),
        idPatterns = SiteRule.IdPatterns("/(\\w+)", "/\\w+/(\\w+)"),
        book = SiteRule.BookFields(title = SiteRule.Field(meta = "og:title", selector = "h1")),
        catalog = SiteRule.Catalog(container = "body", linkSelector = "a", order = SiteRule.Catalog.Order.ASCENDING),
        chapter = SiteRule.Chapter(titleSelectors = listOf("h1"), contentSelectors = emptyList(), stripSelectors = emptyList()),
    )
}
