package com.zeyanlin.novelreader.services

import com.zeyanlin.novelreader.data.Book
import com.zeyanlin.novelreader.data.Chapter
import com.zeyanlin.novelreader.describe
import com.zeyanlin.novelreader.network.WebFetcher
import com.zeyanlin.novelreader.siterules.SiteRule
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job as Task
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import java.util.Locale
import kotlin.random.Random

/**
 * Downloads chapters one at a time per site, politely — the iOS `DownloadManager`, ported rule for rule.
 *
 * Hosts sit behind Cloudflare, so requests are paced and a challenged host is stepped away from
 * rather than retried. A paused queue keeps its work, and the work outlives the process through
 * [DownloadQueueStore] — written when the queue gains work and when it comes to rest, never per
 * chapter: the chapters already stored are the truth for what is finished, so the file only has
 * to be a superset of what is left.
 *
 * Books queue in the order they were asked for. Each site has a lane, with a fetcher of its own,
 * that works on the first of its site's books free to go; a held book keeps its place and is
 * stepped over. A wall holds every book on its host (the next would only meet it again) and is
 * put to the reader only once nothing else can go.
 *
 * Everything runs on [scope]'s dispatcher — the main thread in the app — which is what lets
 * the state be read and changed without locks, as iOS's `@MainActor` does.
 */
class DownloadManager(
    private val scope: CoroutineScope,
    private val pacer: RequestPacer,
    private val queueStore: DownloadQueueStore,
    private val openLane: (host: String) -> Fetcher,
    /** The longer pause between blocks of chapters; see [restIsDue]. */
    private val rest: suspend () -> Unit = { delay(Random.nextLong(15_000, 45_001)) },
    /**
     * The iOS trace, as one line per event: downloading runs with nobody watching, and once the
     * moment has passed this is the only way to tell whether a queue started, what stopped it,
     * and how much was left.
     */
    private val trace: (String) -> Unit = {},
) {
    data class Fetched(val pages: Int?, val missing: Int)

    class Fetcher(val download: suspend (Book, SiteRule, Chapter) -> Fetched, val close: () -> Unit = {})

    enum class Status {
        IDLE,
        RUNNING,

        /** Nothing being fetched with books still queued: stopped from outside, or every book held. */
        PAUSED,
        FINISHED,
    }

    enum class Hold {
        /** Waits for a tap: the reader paused it, or the queue gave up on it for now. */
        PAUSED,

        /** Waits for the verification sheet, which comes once nothing else can go. */
        WALL,
    }

    /** One book's share of the queue. */
    data class Job(
        val book: Book,
        val rule: SiteRule,
        /** Not yet fetched, in order. */
        val remaining: List<Chapter>,
        val failed: List<Chapter> = emptyList(),
        val completed: Int = 0,
        val total: Int = remaining.size,
        val hold: Hold? = null,
        /** What the reader needs to know about this book: the wall, why the queue gave up on it. */
        val note: String? = null,
        /** Set when the reader closed a verification sheet; a wall again straight after means it did not take. */
        val retryingWall: Boolean = false,
    ) {
        val id: String get() = book.id
        val fraction: Float get() = if (total > 0) completed.toFloat() / total else 0f
    }

    /** A verification a held host is waiting on. [signIn]: the site wants the reader signed in, and [url] is its form. */
    data class Wall(val url: String, val bookName: String, val signIn: Boolean = false)

    data class State(
        val status: Status = Status.IDLE,
        /** Every queued book, in the order asked for. A finished book leaves. */
        val jobs: List<Job> = emptyList(),
        val activeBookIds: Set<String> = emptySet(),
        /** Why the whole queue stopped, when something other than a book stopped it. */
        val lastError: String? = null,
        /** Counts chapters as they land, for screens that redraw their chapter list when one does. */
        val landed: Int = 0,
        /** The wall put to the reader. Closing its sheet calls [retryAfterWall]. */
        val pendingChallenge: Wall? = null,
    ) {
        val isBusy: Boolean get() = status == Status.RUNNING

        /** Whether the queue is stopped with a book free to go — what a resume would start. */
        val canResume: Boolean get() = status == Status.PAUSED && jobs.any { it.hold == null }
        val remainingCount: Int get() = jobs.sumOf { it.remaining.size + it.failed.size }

        fun job(bookId: String): Job? = jobs.firstOrNull { it.id == bookId }

        fun isDownloading(bookId: String): Boolean = bookId in activeBookIds

        /** The line under a book's progress bar, or null when the bar says it all. */
        fun describe(job: Job): String? = when {
            job.hold == Hold.PAUSED -> job.note ?: "已暫停"
            job.hold == Hold.WALL -> "需要驗證。先下載其他書，完成後會請你驗證。"
            isDownloading(job.id) && isBusy -> job.note
            isBusy -> "等待中"
            else -> lastError ?: "已暫停"
        }
    }

    private val mutableState = MutableStateFlow(State())
    val state: StateFlow<State> = mutableState
    private var s: State
        get() = mutableState.value
        set(value) {
            mutableState.value = value
        }

    private class Lane(var bookId: String, val token: Int, val fetcher: Fetcher) {
        var task: Task? = null
        var failureStreak = 0
        var chaptersUntilRest = sampleRestBlock()
    }

    private val lanes = LinkedHashMap<String, Lane>()
    private var laneToken = 0

    /** The wall held books are waiting on, kept back until nothing else can go. */
    private var wall: Wall? = null
    private var draining = false
    private var drainReason: String? = null
    private var onStopped: (() -> Unit)? = null

    private fun index(bookId: String) = s.jobs.indexOfFirst { it.id == bookId }.takeIf { it >= 0 }

    private fun laneIndex(host: String) = lanes[host]?.let { index(it.bookId) }

    private fun laneJob(host: String) = laneIndex(host)?.let { s.jobs[it] }

    private fun laneHost(bookId: String) = lanes.entries.firstOrNull { it.value.bookId == bookId }?.key

    private fun isCurrent(host: String, token: Int) = lanes[host]?.token == token

    private fun publishLanes() {
        s = s.copy(activeBookIds = lanes.values.map { it.bookId }.toSet())
    }

    private fun jobs(change: (MutableList<Job>) -> Unit) {
        s = s.copy(jobs = s.jobs.toMutableList().also(change))
    }

    private fun job(i: Int, change: (Job) -> Job) = jobs { it[i] = change(it[i]) }

    // Control

    /**
     * Queues every chapter not already on the device, behind whatever is queued. Asking again
     * for a queued book adds the new chapters to its share and lifts whatever held it.
     */
    fun start(book: Book, rule: SiteRule, chapters: List<Chapter>) {
        val pending = chapters.filter { it.downloadedAt == null }
        trace("dl start n=${pending.size} of=${chapters.size} books=${s.jobs.size}")
        val i = index(book.id)
        if (i != null) {
            if (s.isDownloading(book.id) && s.isBusy) {
                // Appended only: the head is the chapter on the wire.
                job(i) {
                    val failedIds = it.failed.map { c -> c.id }.toSet()
                    val merged = merge(pending.filter { c -> c.id !in failedIds }, it.remaining)
                    it.copy(remaining = merged, total = it.total + merged.size - it.remaining.size)
                }
            } else {
                // Against the catalog it was tapped with, so chapters landed since drop out.
                val landed = chapters.filter { it.downloadedAt != null }.map { it.id }.toSet()
                job(i) {
                    val merged = merge(pending, (it.failed + it.remaining).filter { c -> c.id !in landed })
                    it.copy(
                        remaining = merged, failed = emptyList(), total = it.completed + merged.size,
                        hold = null, note = null, retryingWall = false,
                    )
                }
                if (s.jobs[i].remaining.isEmpty()) jobs { it.removeAt(i) }
            }
        } else if (pending.isNotEmpty()) {
            jobs { it += Job(book, rule, pending) }
        }
        if (s.isBusy) {
            startLanes()
        } else {
            s = s.copy(lastError = null)
            run()
        }
    }

    /**
     * Installs a queue read back from disk, paused: the network policy has to be cleared again
     * before a request goes out, because consent to spend data did not survive its process.
     */
    fun restore(restored: List<Job>) {
        if (s.status != Status.IDLE || s.jobs.isNotEmpty()) return
        val jobs = restored.filter { it.remaining.isNotEmpty() }
        if (jobs.isEmpty()) return
        s = s.copy(jobs = jobs, status = Status.PAUSED)
    }

    /** Stops the whole queue, every book keeping its place. [reason] is said where failures are. */
    fun pause(reason: String? = null) {
        trace("dl pause left=${s.remainingCount} auto=${if (reason == null) 0 else 1}")
        stopLanes()
        if (s.jobs.isNotEmpty()) s = s.copy(status = Status.PAUSED)
        if (reason != null) s = s.copy(lastError = reason)
        clearDrain()
        persistQueue()
    }

    /** Holds one book where it is; the books behind it go first. */
    fun pauseBook(bookId: String) {
        val i = index(bookId) ?: return
        trace("dl pause book left=${s.jobs[i].remaining.size}")
        job(i) { it.copy(hold = Hold.PAUSED, note = null) }
        val host = laneHost(bookId)
        if (host != null && s.isBusy) {
            stopLane(host)
            startLanes()
            settleIfNoLanes()
        } else {
            persistQueue()
        }
    }

    /** Lets a held book go again, at its own place, and sets a stopped queue going. */
    fun resumeBook(bookId: String) {
        val i = index(bookId) ?: return
        trace("dl resume book left=${s.jobs[i].remaining.size}")
        job(i) { it.copy(hold = null, note = null, retryingWall = false) }
        if (s.isBusy) {
            startLanes()
        } else {
            s = s.copy(lastError = null)
            run()
        }
    }

    /** Sets a stopped queue going again, at the first book free to go. */
    fun resume() {
        trace("dl resume can=${if (s.canResume) 1 else 0} left=${s.remainingCount}")
        if (!s.canResume) return
        s = s.copy(lastError = null)
        run()
    }

    /**
     * Stops after the chapters already on the wire rather than throwing them away — for leaving
     * the app. [onStopped] runs once the queue is at rest; at once when nothing is running.
     */
    fun stopAfterCurrentChapter(reason: String?, onStopped: () -> Unit = {}) {
        trace("dl drain running=${if (s.isBusy) 1 else 0} left=${s.remainingCount}")
        if (!s.isBusy) {
            onStopped()
            return
        }
        notifyStopped()
        draining = true
        drainReason = reason
        this.onStopped = onStopped
    }

    /**
     * Withdraws a drain not yet carried out: the reader came back before the queue came to rest
     * — a chapter still on the wire, or a rest between blocks, which a drain waits out.
     */
    fun keepRunning() {
        if (!draining) return
        trace("dl drain withdrawn left=${s.remainingCount}")
        clearDrain()
        startLanes()
    }

    /**
     * The reader closed the verification sheet: the books it held go again. Dismissed
     * unsolved, the retry meets the wall again and [hitWall] gives up on the host for now.
     */
    fun retryAfterWall() {
        trace("dl wall retry")
        s = s.copy(pendingChallenge = null)
        wall = null
        jobs { list -> list.replaceAll { if (it.hold == Hold.WALL) it.copy(hold = null, note = null, retryingWall = true) else it } }
        if (s.isBusy) {
            startLanes()
        } else {
            s = s.copy(lastError = null)
            run()
        }
    }

    /** Empties the whole queue. */
    fun cancel() {
        if (s.remainingCount > 0) trace("dl cancel left=${s.remainingCount}")
        stopLanes()
        s = s.copy(jobs = emptyList(), pendingChallenge = null, status = Status.IDLE)
        wall = null
        pacer.reset()
        clearDrain()
        persistQueue()
    }

    /** Takes one book out; when it was the one downloading, its site's next free book carries on. */
    fun cancelBook(bookId: String) {
        val i = index(bookId) ?: return
        trace("dl cancel book left=${s.jobs[i].remaining.size}")
        val host = laneHost(bookId)
        jobs { it.removeAt(i) }
        if (s.jobs.none { it.hold == Hold.WALL }) wall = null
        when {
            host != null && s.isBusy -> {
                stopLane(host)
                startLanes()
                settleIfNoLanes()
            }
            s.jobs.isEmpty() -> {
                stopLanes()
                s = s.copy(status = Status.IDLE)
                persistQueue()
            }
            else -> persistQueue()
        }
    }

    private fun stopLane(host: String) {
        lanes.remove(host)?.task?.cancel()
        publishLanes()
    }

    private fun stopLanes() {
        for (host in lanes.keys.toList()) stopLane(host)
    }

    private fun settleIfNoLanes() {
        if (lanes.isNotEmpty() || !s.isBusy) return
        settle(if (draining) drainReason else null)
        clearDrain()
    }

    // The queue

    private fun run() {
        // A drain belongs to the run it was met in.
        clearDrain()
        startLanes()
        if (lanes.isEmpty()) settle()
    }

    /** A lane for every site with a book free to go and none running, each starting with a clean streak. */
    private fun startLanes(except: String? = null) {
        // Not while the sheet is up: it has the shared web view, whose cookies every lane rides on.
        if (s.pendingChallenge != null || draining) {
            persistQueue()
            return
        }
        for (job in s.jobs) {
            if (lanes.size >= MAX_LANES) break
            val host = job.rule.host
            if (job.hold != null || host in lanes || host == except) continue
            val token = ++laneToken
            val lane = Lane(job.id, token, openLane(host))
            lanes[host] = lane
            trace("dl next n=${job.remaining.size} books=${s.jobs.size} lanes=${lanes.size}")
            lane.task = scope.launch {
                try {
                    runLane(host, token)
                } finally {
                    laneEnded(host, token)
                }
            }.also { it.invokeOnCompletion { lane.fetcher.close() } }
        }
        publishLanes()
        if (lanes.isNotEmpty()) s = s.copy(status = Status.RUNNING)
        persistQueue()
    }

    private suspend fun runLane(host: String, token: Int) {
        while (true) {
            // Read afresh each chapter: the book changes under this loop when one finishes,
            // is paused, or hits a wall.
            val lane = lanes[host]?.takeIf { it.token == token } ?: return
            val job = laneJob(host) ?: return
            val chapter = job.remaining.firstOrNull() ?: return
            try {
                val started = System.nanoTime()
                val (pages, missing) = lane.fetcher.download(job.book, job.rule, chapter)
                if (!isCurrent(host, token)) return
                noteChapterSucceeded(host)
                if (!completeIfStillQueued(chapter, host)) return
                wallCleared(host)
                // Said out loud: a chapter on the device can now be there, readable, and short a
                // page, and found offline that gap would be a surprise.
                if (missing > 0) setNote("${chapter.title}：有 $missing 頁取不到，其餘已儲存。", job.id)
                val after = String.format(Locale.ROOT, "%.1f", (System.nanoTime() - started) / 1e9)
                trace("dl ok left=${s.remainingCount} missing=$missing after=$after" + (pages?.let { " pages=$it" } ?: ""))
            } catch (e: CancellationException) {
                throw e
            } catch (e: WebFetcher.FetchError.NeedsTheUser) {
                if (!isCurrent(host, token)) return
                // The chapter stays at the head, so the retry after the sheet is the one that hit it.
                // A sign-in holds the host too: nothing the queue does alone gets its next chapter.
                hitWall(Wall(e.url, job.book.shownName, signIn = e is WebFetcher.FetchError.SignInRequired), e, host)
            } catch (e: Exception) {
                if (!isCurrent(host, token)) return
                // One unreadable chapter is set aside and reported, but a streak is no longer
                // about chapters — a clearance that did not take fails every one. So the book is
                // held, every chapter set aside back in front, and the books behind it carry on.
                if (e is BookService.ServiceError.Refused) {
                    trace("dl refused left=${job.remaining.size + job.failed.size}")
                    holdActive(describe(e), host)
                } else if (noteChapterFailed(host)) {
                    trace("dl streak left=${job.remaining.size + job.failed.size}")
                    holdActive("連續多章下載失敗，已暫停：${describe(e)}", host)
                } else {
                    if (!setAsideIfStillQueued(chapter, host)) return
                    setNote(describe(e), job.id)
                    trace("dl fail left=${s.remainingCount} ${e.javaClass.simpleName}")
                }
            }
            if (draining) return
            // The site's next book in the same loop, which keeps the lane's rest countdown going.
            if (!pickNext(host)) return
            pacer.pace(host)
            if (restIsDue(host)) {
                trace("dl rest")
                rest()
                if (draining) return
            }
        }
    }

    /** Takes a lane down once its loop is over; nothing when it was already taken down or replaced from outside. */
    private fun laneEnded(host: String, token: Int) {
        if (!isCurrent(host, token)) return
        laneIndex(host)?.let(::retireIfTried)
        lanes.remove(host)
        publishLanes()
        if (!draining) startLanes(except = host)
        if (lanes.isNotEmpty()) {
            persistQueue()
            return
        }
        if (draining) trace("dl drained left=${s.remainingCount}")
        settleIfNoLanes()
    }

    /** Settles which book a lane is on; false when none of its site's books is free to go. */
    private fun pickNext(host: String): Boolean {
        laneIndex(host)?.let(::retireIfTried)
        laneJob(host)?.let { if (it.hold == null) return true }
        val next = s.jobs.firstOrNull { it.hold == null && it.rule.host == host } ?: return false
        lanes[host]?.apply {
            bookId = next.id
            // A streak of the last book's failures says nothing about this one.
            failureStreak = 0
        }
        publishLanes()
        trace("dl next n=${next.remaining.size} books=${s.jobs.size} lanes=${lanes.size}")
        persistQueue()
        return true
    }

    /**
     * Holds every book on the walled host and keeps the wall for later. A wall straight after
     * the reader closed the sheet means the check did not take, so the host's books are paused
     * with the reason instead of the sheet coming straight back.
     */
    private fun hitWall(request: Wall, error: Exception, host: String) {
        val job = laneJob(host) ?: return
        val gaveUp = job.retryingWall
        trace("dl held signIn=${if (request.signIn) 1 else 0} gaveUp=${if (gaveUp) 1 else 0} left=${job.remaining.size}")
        jobs { list ->
            list.replaceAll {
                when {
                    it.rule.host != host || it.hold == Hold.PAUSED -> it
                    gaveUp -> it.copy(hold = Hold.PAUSED, note = "驗證沒有通過，這本已暫停。按「繼續」再試一次。", retryingWall = false)
                    else -> it.copy(hold = Hold.WALL, note = describe(error))
                }
            }
        }
        if (!gaveUp) wall = request
        persistQueue()
    }

    /** A chapter from [host] landed, so whatever check its books were retrying after has taken. */
    private fun wallCleared(host: String) {
        jobs { list -> list.replaceAll { if (it.rule.host == host && it.retryingWall) it.copy(retryingWall = false) else it } }
    }

    private fun holdActive(note: String, host: String) {
        val i = laneIndex(host) ?: return
        job(i) { it.copy(remaining = it.failed + it.remaining, failed = emptyList(), hold = Hold.PAUSED, note = note) }
        persistQueue()
    }

    /**
     * A book every chapter of which has been tried leaves the queue — unless some failed: then it
     * stays, held, with those chapters back in front and how many said, for resume to try again.
     */
    private fun retireIfTried(i: Int) {
        val job = s.jobs[i]
        if (job.remaining.isNotEmpty()) return
        if (job.failed.isEmpty()) {
            jobs { it.removeAt(i) }
            return
        }
        trace("dl kept failed=${job.failed.size}")
        job(i) {
            it.copy(remaining = it.failed, failed = emptyList(), hold = Hold.PAUSED, note = "有 ${it.failed.size} 章下載失敗，按繼續再試一次。")
        }
    }

    private fun setNote(note: String, bookId: String) {
        val i = index(bookId) ?: return
        job(i) { it.copy(note = note) }
    }

    /** Brings the queue to rest; this is also where a kept-back wall is finally put to the reader. */
    private fun settle(reason: String? = null) {
        stopLanes()
        pacer.reset()
        if (s.jobs.isEmpty()) {
            finish()
            return
        }
        s = s.copy(status = Status.PAUSED, lastError = reason ?: s.lastError)
        val wall = wall
        if (s.pendingChallenge == null && wall != null && s.jobs.none { it.hold == null } && s.jobs.any { it.hold == Hold.WALL }) {
            s = s.copy(pendingChallenge = wall)
        }
        trace("dl rest books=${s.jobs.size} held=${s.jobs.count { it.hold != null }}")
        persistQueue()
    }

    /** A completed run leaves nothing behind: the progress row exists only while there is progress. */
    private fun finish() {
        trace("dl done")
        s = s.copy(status = Status.FINISHED)
        wall = null
        pacer.reset()
        persistQueue()
    }

    /**
     * Mirrors the queue to disk, or removes the file when nothing is left. Only the reader's own
     * pause is written down: a wall or a streak is a judgement about this moment.
     */
    private fun persistQueue() {
        val books = s.jobs.filter { it.remaining.isNotEmpty() || it.failed.isNotEmpty() }.map {
            PersistedDownloadQueue.Entry(it.id, (it.failed + it.remaining).map { c -> c.siteChapterId }, it.hold == Hold.PAUSED && it.note == null)
        }
        if (books.isEmpty()) queueStore.clear() else queueStore.save(books)
    }

    private fun clearDrain() {
        draining = false
        drainReason = null
        notifyStopped()
    }

    private fun notifyStopped() {
        val callback = onStopped ?: return
        onStopped = null
        callback()
    }

    private fun noteChapterSucceeded(host: String) {
        lanes[host]?.failureStreak = 0
    }

    /** True on the [FAILURE_LIMIT]th failure in a row on [host]: the failures have stopped being about chapters. */
    private fun noteChapterFailed(host: String): Boolean {
        val lane = lanes[host] ?: return false
        return ++lane.failureStreak >= FAILURE_LIMIT
    }

    /**
     * Whether [host]'s lane has earned its longer pause. The pacer keeps requests from bursting,
     * but the hosts' WAF still walls a run at around the twentieth chapter; a dozen-odd and a
     * rest keeps the sustained rate from looking like a crawler. Drawn fresh each time, since
     * a rest every Nth chapter on the dot is itself a fingerprint.
     */
    private fun restIsDue(host: String): Boolean {
        val lane = lanes[host] ?: return false
        if (--lane.chaptersUntilRest > 0) return false
        lane.chaptersUntilRest = sampleRestBlock()
        return true
    }

    /**
     * Takes [chapter] off the head of the book [host]'s lane is on; false when it is no longer
     * there — a cancel can empty the queue while its fetch is still out.
     */
    private fun completeIfStillQueued(chapter: Chapter, host: String): Boolean {
        val i = laneIndex(host) ?: return false
        if (s.jobs[i].remaining.firstOrNull()?.id != chapter.id) return false
        job(i) { it.copy(remaining = it.remaining.drop(1), completed = it.completed + 1) }
        s = s.copy(landed = s.landed + 1)
        return true
    }

    private fun setAsideIfStillQueued(chapter: Chapter, host: String): Boolean {
        val i = laneIndex(host) ?: return false
        if (s.jobs[i].remaining.firstOrNull()?.id != chapter.id) return false
        job(i) { it.copy(remaining = it.remaining.drop(1), failed = it.failed + it.remaining.first()) }
        return true
    }

    companion object {
        /** Three, not one: a chapter that will not parse is ordinary on these sites. */
        const val FAILURE_LIMIT = 3

        const val MAX_LANES = 3

        private fun sampleRestBlock() = Random.nextInt(10, 16)

        private fun merge(extra: List<Chapter>, queued: List<Chapter>): List<Chapter> {
            val ids = queued.map { it.id }.toSet()
            return queued + extra.filter { it.id !in ids }
        }
    }
}
