import Foundation

/// Downloads chapters in the background, one at a time per site, politely.
///
/// Four constraints shape this:
/// 1. The fetcher owns a single WKWebView, and takes its loads one at a time
///    (`WebFetcher.serialised`). Two sites' downloads can still overlap, because a
///    comic's pages come down over `ImageFetcher`, not the web view.
/// 2. These hosts sit behind Cloudflare. Hammering a challenged host is exactly
///    what gets an IP blocked, so fetches go through the shared `RequestPacer`
///    and a challenged host is *stepped away from* rather than retried.
/// 3. A paused queue must keep its remaining work, because the user resolving a
///    challenge and tapping resume is the normal path, not an error path.
/// 4. That work has to outlive the process. An 800-chapter book takes far longer
///    than iOS leaves a backgrounded app alive, so a queue that only existed in
///    memory was a download the user watched start and never saw again.
///
/// Hence the queue file, and hence *when* it is written: whenever the queue gains
/// work, and whenever it comes to rest. Deliberately not once per chapter. The
/// chapters `DownloadStore` has already written are the truth for what is
/// finished, so the file only has to be a *superset* of what is left — a stale
/// one costs nothing, because the restore drops what has since arrived. Writing
/// per chapter would put a synchronous file write inside the fetch loop to record
/// something the restore recomputes anyway.
///
/// Several books queue in the order they were asked for, each with a state of its own.
/// Each site has a lane, and a lane works on the first of its site's books that is free
/// to go. A book the reader paused, or one stuck behind a wall, keeps its place and is
/// stepped over: one book that cannot move must not hold up every book behind it.
///
/// A lane per site rather than one for the whole queue: a comic from one site used to
/// wait out every novel queued ahead of it from another, though the two share nothing
/// but the web view's turns. Within a site it is still one book at a time — a second
/// lane on the same host would double the rate the host sees, which is what constraint
/// 2 is about — and pacing, rests and the failure streak all belong to the lane.
///
/// Walls follow from the same web view. The verification sheet hands it to the reader,
/// so while the sheet is up nothing else can be fetched; it is therefore put up only
/// once nothing else in the queue can go. Until then, every book on the challenged
/// host waits — the next one would only meet the same wall — and the rest carry on.
@MainActor
@Observable
final class DownloadManager {
    enum Status: Equatable {
        case idle
        case running
        /// Nothing being fetched, with books still queued: stopped from outside, or
        /// every book left is held.
        case paused
        case finished
    }

    /// One book's share of the queue.
    struct Job: Identifiable {
        enum Hold: Equatable {
            /// Waits for a tap: the reader paused it, or the queue gave up on it for now.
            case paused
            /// Waits for the verification sheet, which comes once nothing else can go.
            case wall
        }

        var book: Book
        var rule: SiteRule
        /// Not yet fetched, in order.
        var remaining: [Chapter]
        /// Chapters this run tried and could not fetch, set aside so the rest of the
        /// book goes on. They return to the head of `remaining`, with the book held,
        /// once the rest has been tried or a streak stops it: a chapter that failed is
        /// still one the reader asked for, and dropping it left the queue looking
        /// finished with chapters missing. Resume is how the reader tries them again.
        var failed: [Chapter] = []
        var completed = 0
        var total: Int
        var hold: Hold?
        /// What the reader needs to know about this book: pages a chapter came down
        /// without, the wall it is waiting on, why the queue gave up on it.
        var note: String?
        /// Set when the reader closed a verification sheet for this book's host. A
        /// wall again straight after means the check did not take.
        var retryingWall = false

        var id: String { book.id }
        var fraction: Double { total > 0 ? Double(completed) / Double(total) : 0 }

        init(book: Book, rule: SiteRule, chapters: [Chapter], hold: Hold? = nil) {
            self.book = book
            self.rule = rule
            remaining = chapters
            total = chapters.count
            self.hold = hold
        }
    }

    private(set) var status: Status = .idle
    /// Every queued book, in the order they were asked for. A finished book leaves.
    private(set) var jobs: [Job] = []
    /// Each site's lane, by host: the book it is on and the loop fetching it.
    private var lanes: [String: Lane] = [:]
    /// Why the whole queue stopped, when something other than a book stopped it — the
    /// app leaving the screen, a metered connection. A book's own reasons are its `note`.
    private(set) var lastError: String?
    /// Counts chapters as they come off the queue, for screens that redraw their
    /// chapter list when one lands.
    private(set) var landed = 0
    /// Set when a host escalated to an interactive challenge, or turned a
    /// signed-out reader away. The root view presents the fetcher's web view so
    /// the user can deal with it.
    ///
    /// The whole request rather than its URL, because the two cases need different
    /// words on the sheet and only the moment they are caught knows which one this
    /// is — by the time the root view sees it, an address is just an address.
    var pendingChallenge: ChallengeRequest?
    /// The wall held books are waiting on, kept back until nothing else can go.
    private var wall: ChallengeRequest?

    private let service: BookService
    private let downloads: DownloadStore
    /// How a comic chapter's pages come down. The addresses still come out of the web
    /// view like everything else; only the bytes take the other road.
    private let images: ImageFetcher
    /// Shared with the reader's read-ahead, so the two together still look like
    /// one person turning pages rather than two processes taking turns.
    private let pacer: RequestPacer
    private let queueStore: DownloadQueueStore
    /// The diagnostics trace.
    ///
    /// Held because downloading is the one thing this app does that nobody is watching:
    /// it runs with the phone in a pocket, and once the moment has passed there is no
    /// other way to answer whether a queue started, what stopped it, or how much of it
    /// was left.
    private let trace: TraceLog

    /// One site's share of the run.
    private struct Lane {
        var bookId: String
        var task: Task<Void, Never>?
        /// Which lane this is. A cancelled lane's loop still runs to its `defer`, and
        /// without this it would wind up the lane that *replaced* it — or, being the
        /// last, release a background hold taken out for a run that is still going.
        let token: Int
        /// Chapters that have failed since the last one that landed.
        ///
        /// Reset by every success, every fresh lane and every change of book, so it
        /// counts a *streak* rather than a total: three bad chapters spread through an
        /// 800-chapter book is a site with three bad chapters, and the queue is right to
        /// walk past them. Per lane, because one site failing says nothing of another.
        var failureStreak = 0
        /// Chapters left before the lane takes a longer rest. See `restIsDue`.
        var chaptersUntilRest = DownloadManager.sampleRestBlock()
    }

    /// Set while the queue is meant to stop after the chapters on the wire.
    private(set) var isDraining = false
    private var drainReason: String?
    /// The background assertion being held open until the queue comes to rest.
    private var onStopped: (() -> Void)?
    /// The last lane's token. See `Lane.token`.
    private var laneToken = 0

    init(
        service: BookService,
        downloads: DownloadStore,
        images: ImageFetcher,
        pacer: RequestPacer,
        queueStore: DownloadQueueStore,
        trace: TraceLog = .makeShared()
    ) {
        self.service = service
        self.downloads = downloads
        self.images = images
        self.pacer = pacer
        self.queueStore = queueStore
        self.trace = trace
    }

    /// How many chapters may fail one after another before the queue stops instead of
    /// eating itself. See the `catch` in `run` for what this is protecting.
    ///
    /// Three rather than one: a chapter that will not parse is a real and ordinary
    /// thing on these sites, and stopping the whole book for the first one would put
    /// the reader back to tapping resume every few chapters. Three in a row is no
    /// longer a claim about chapters.
    static let failureLimit = 3

    var isBusy: Bool { status == .running }
    /// Whether the queue is stopped with a book free to go — what a resume would start.
    var canResume: Bool { status == .paused && jobs.contains { $0.hold == nil } }
    /// How many chapters the queue still owes, every book's.
    var remainingCount: Int { jobs.reduce(0) { $0 + $1.remaining.count + $1.failed.count } }

    /// The book at the front: the first one being fetched, or the first in line.
    var current: Job? { jobs.first { isDownloading($0.id) } ?? jobs.first }

    func job(for bookId: String) -> Job? {
        jobs.first { $0.id == bookId }
    }

    /// Whether a lane is on this book — what a row draws as "downloading" rather than
    /// "queued".
    func isDownloading(_ bookId: String) -> Bool {
        lanes.values.contains { $0.bookId == bookId }
    }

    /// The books the lanes are on.
    var activeBookIds: Set<String> { Set(lanes.values.map(\.bookId)) }

    private func laneIndex(_ host: String) -> Int? { lanes[host].flatMap { index(of: $0.bookId) } }
    private func laneJob(_ host: String) -> Job? { laneIndex(host).map { jobs[$0] } }

    private func index(of bookId: String) -> Int? {
        jobs.firstIndex { $0.id == bookId }
    }

    // MARK: - Control

    /// Queues every chapter that is not already on disk, and sets the queue going.
    ///
    /// Behind whatever is already queued, never in place of it: a paused book is
    /// still the reader's download. Asking again for a book already queued adds the
    /// new chapters to its share and lifts whatever held it — the tap is the reader
    /// asking for this book now.
    func start(book: Book, rule: SiteRule, chapters: [Chapter]) {
        let pending = chapters.filter { !$0.isDownloaded }
        // Both numbers, because "nothing happened" has two different causes here and the
        // reader reports them identically: a tap that queued nothing because every chapter
        // was already on disk, and a tap that queued work which then stopped somewhere.
        trace.note("dl start n=\(pending.count) of=\(chapters.count) books=\(jobs.count)")
        if let i = index(of: book.id) {
            if isDownloading(book.id), status == .running {
                // Appended only: the head is the chapter on the wire, and taking it
                // out from under its fetch would end the run without a word.
                // Not the ones set aside: they are still this book's, and come back
                // when the rest is done.
                let before = jobs[i].remaining.count
                let failedIds = Set(jobs[i].failed.map(\.id))
                jobs[i].remaining = Self.merge(
                    pending.filter { !failedIds.contains($0.id) }, into: jobs[i].remaining
                )
                jobs[i].total += jobs[i].remaining.count - before
            } else {
                // Against the catalog it was tapped with, so chapters that have landed
                // since drop out, and a book with nothing left leaves the queue.
                let landedIds = Set(chapters.filter(\.isDownloaded).map(\.id))
                jobs[i].remaining = Self.merge(
                    pending,
                    into: (jobs[i].failed + jobs[i].remaining).filter { !landedIds.contains($0.id) }
                )
                jobs[i].failed = []
                jobs[i].total = jobs[i].completed + jobs[i].remaining.count
                jobs[i].hold = nil
                jobs[i].note = nil
                jobs[i].retryingWall = false
                if jobs[i].remaining.isEmpty { jobs.remove(at: i) }
            }
        } else if !pending.isEmpty {
            jobs.append(Job(book: book, rule: rule, chapters: pending))
        }
        if status == .running {
            // A book from a site with no lane yet starts now, beside the others.
            startLanes()
        } else {
            lastError = nil
            run()
        }
    }

    /// Installs a queue read back from disk, paused.
    ///
    /// Paused rather than running, and that is the whole contract with the caller:
    /// the network policy has to be cleared again before a single request goes out,
    /// because permission to spend cellular data did not survive the process it was
    /// given to. See `DownloadQueueRestorer`.
    ///
    /// Only ever called at launch, on an idle queue — which is why it does not
    /// tear down a running one first, and must not start doing so: `cancel()`
    /// would erase the very file this was read from.
    func restore(_ restored: [Job]) {
        guard status == .idle, jobs.isEmpty else { return }
        jobs = restored.filter { !$0.remaining.isEmpty }
        guard !jobs.isEmpty else { return }
        status = .paused
        // Not written back. What is on disk is already a superset of this — the
        // restore only ever drops entries — and the next time the queue comes to
        // rest it writes the pruned version anyway.
    }

    /// Stops the whole queue, every book keeping its place and its chapters.
    ///
    /// - Parameter reason: shown where download failures are shown. Set when
    ///   something other than the user stopped the queue — a switch to cellular
    ///   under a Wi-Fi-only policy — because a queue that stops by itself with no
    ///   explanation reads as a bug.
    func pause(reason: String? = nil) {
        // `auto` separates the two callers that matter: a reason means something other
        // than the user stopped this — backgrounding, a metered connection, a window
        // expiring — which is the case nobody can see happen.
        trace.note("dl pause left=\(remainingCount) auto=\(reason == nil ? 0 : 1)")
        stopLanes()
        if !jobs.isEmpty { status = .paused }
        if let reason { lastError = reason }
        clearDrain()
        persistQueue()
    }

    /// Holds one book where it is; the books behind it go first.
    func pause(bookId: String) {
        guard let i = index(of: bookId) else { return }
        trace.note("dl pause book left=\(jobs[i].remaining.count)")
        jobs[i].hold = .paused
        jobs[i].note = nil
        if let host = lane(on: bookId), status == .running {
            // Only this book's lane: the other sites' downloads have nothing to do with it.
            stopLane(host)
            startLanes()
            settleIfNoLanes()
        } else {
            persistQueue()
        }
    }

    /// Lets a held book go again, at its own place in the queue. Sets the queue
    /// going if it was stopped, because that is what the tap is for.
    func resume(bookId: String) {
        guard let i = index(of: bookId) else { return }
        trace.note("dl resume book left=\(jobs[i].remaining.count)")
        jobs[i].hold = nil
        jobs[i].note = nil
        jobs[i].retryingWall = false
        if status == .running {
            startLanes()
        } else {
            lastError = nil
            run()
        }
    }

    /// Stops the queue after the chapters already on the wire, rather than
    /// abandoning it.
    ///
    /// This exists for backgrounding. iOS grants roughly thirty seconds after the
    /// app leaves the screen: enough for one fetch in flight, nowhere near enough
    /// for a queue. Cancelling outright would throw away a request that is
    /// seconds from done and make the next run repeat it — slower for the user,
    /// and one more hit on a host that is already suspicious of us.
    ///
    /// - Parameter onStopped: called once the queue is at rest, so the caller can
    ///   release what it is holding open. Called immediately when nothing is
    ///   running, because an assertion held for a queue that already stopped is
    ///   time taken from the user for nothing.
    func stopAfterCurrentChapter(reason: String?, onStopped: @escaping () -> Void) {
        trace.note("dl drain running=\(status == .running ? 1 : 0) left=\(remainingCount)")
        guard status == .running else {
            onStopped()
            return
        }
        // A second request supersedes the first; the first caller's hold is
        // released now rather than leaked until the system reclaims it.
        notifyStopped()
        isDraining = true
        drainReason = reason
        self.onStopped = onStopped
    }

    /// Sets a stopped queue going again, at the first book free to go.
    func resume() {
        // Before the guard: a resume that refuses is exactly the shape of "I pressed it
        // and nothing happened", and after the guard it would leave no line at all.
        trace.note("dl resume can=\(canResume ? 1 : 0) left=\(remainingCount)")
        // Back before the wind-down finished: the queue is still running, so there is
        // nothing to start — but left alone the drain would stop it after the chapters on
        // the wire, with the app on screen and "paused in the background" under it.
        // Calling it off hands the background time back, and the lanes that already wound
        // down open again.
        if isDraining {
            trace.note("dl drain off left=\(remainingCount)")
            clearDrain()
            startLanes()
            return
        }
        guard canResume else { return }
        lastError = nil
        run()
    }

    /// The reader closed the verification sheet: the books it held go again, the
    /// one that hit the wall first.
    ///
    /// Closing the sheet is the user saying the challenge is dealt with. Dismissed
    /// without solving, the retry meets the wall again — and that second wall is the
    /// queue's cue to give up on the host for now rather than put the sheet straight
    /// back. See `hitWall`.
    func retryAfterWall() {
        trace.note("dl wall retry")
        pendingChallenge = nil
        wall = nil
        for i in jobs.indices where jobs[i].hold == .wall {
            jobs[i].hold = nil
            jobs[i].note = nil
            jobs[i].retryingWall = true
        }
        if status == .running {
            startLanes()
        } else {
            lastError = nil
            run()
        }
    }

    /// Empties the whole queue, every book in it.
    func cancel() {
        // Only when there was something to lose. A line per call would put a "cancel"
        // in every test teardown and every launch with nothing queued.
        if remainingCount > 0 { trace.note("dl cancel left=\(remainingCount)") }
        stopLanes()
        jobs = []
        pendingChallenge = nil
        wall = nil
        status = .idle
        pacer.reset()
        clearDrain()
        persistQueue()
    }

    /// Takes one book out of the queue. When it was the one downloading, the next
    /// book free to go carries on in its place.
    func cancel(bookId: String) {
        guard let i = index(of: bookId) else { return }
        trace.note("dl cancel book left=\(jobs[i].remaining.count)")
        let host = lane(on: bookId)
        jobs.remove(at: i)
        if !jobs.contains(where: { $0.hold == .wall }) { wall = nil }
        if let host, status == .running {
            stopLane(host)
            startLanes()
            settleIfNoLanes()
        } else if jobs.isEmpty {
            stopLanes()
            status = .idle
            persistQueue()
        } else {
            persistQueue()
        }
    }

    /// The host of the lane on `bookId`, if one is.
    private func lane(on bookId: String) -> String? {
        lanes.first { $0.value.bookId == bookId }?.key
    }

    private func stopLane(_ host: String) {
        lanes[host]?.task?.cancel()
        lanes[host] = nil
    }

    private func stopLanes() {
        for host in lanes.keys { stopLane(host) }
    }

    /// A queue whose last lane was just taken away comes to rest — and a drain waiting
    /// on it is over.
    private func settleIfNoLanes() {
        guard lanes.isEmpty, status == .running else { return }
        settle(reason: isDraining ? drainReason : nil)
        clearDrain()
    }

    /// `extra`'s chapters appended to `queued`, minus any already there.
    private static func merge(_ extra: [Chapter], into queued: [Chapter]) -> [Chapter] {
        let ids = Set(queued.map(\.id))
        return queued + extra.filter { !ids.contains($0.id) }
    }

    // MARK: - Queue

    /// Sets a stopped queue going: a lane for every site with a book free to go.
    private func run() {
        // A drain request belongs to the run it was made for. Carried into the
        // next one it would stop that run after a single chapter, with nothing
        // on screen to explain why.
        clearDrain()
        startLanes()
        if lanes.isEmpty { settle() }
    }

    /// Opens a lane for every site that has a book free to go and none running. A new
    /// lane starts with a clean failure streak: resuming is the user saying they have
    /// dealt with whatever stopped it — cleared a challenge, changed network — and the
    /// lane has to be allowed to find that out for itself.
    private func startLanes() {
        // Not while the sheet is up: it has the web view, and a fetch would navigate
        // it out from under the reader. Closing the sheet runs the queue again. Nor
        // while draining: the app is leaving, and a new site is not a chapter on the
        // wire.
        guard pendingChallenge == nil, !isDraining else {
            persistQueue()
            return
        }
        for job in jobs where job.hold == nil && lanes[job.rule.host] == nil {
            let host = job.rule.host
            laneToken += 1
            let token = laneToken
            lanes[host] = Lane(bookId: job.id, token: token)
            // A kept-back wall's page will not survive another site's fetches.
            wall?.reload = true
            trace.note("dl next n=\(job.remaining.count) books=\(jobs.count) lanes=\(lanes.count)")
            lanes[host]?.task = Task { [weak self] in await self?.runLane(host, token: token) }
        }
        if !lanes.isEmpty { status = .running }
        persistQueue()
    }

    /// One site's loop: its books one chapter at a time, until none of them is free to
    /// go.
    private func runLane(_ host: String, token: Int) async {
        // Wound up on every exit — normal end, cancellation, every book held, drain —
        // but only by the lane it belongs to: see `Lane.token`.
        defer { laneEnded(host, token: token) }
        // The book read afresh each chapter: it changes under this loop when one
        // finishes, is paused, or hits a wall.
        while !Task.isCancelled, lanes[host]?.token == token,
              let job = laneJob(host), let chapter = job.remaining.first {
            do {
                let started = ContinuousClock.now
                let (pages, missing) = try await download(chapter, of: job.book, from: job.rule)
                guard lanes[host]?.token == token else { return }
                noteChapterSucceeded(on: host)
                guard completeIfStillQueued(chapter, on: host) else { return }
                wallCleared(on: host)
                // Said out loud, because this is the one thing a chapter on the
                // device can now be that it could not be before: there, readable,
                // and short a page. Silence would make the gap a surprise found
                // offline, which is the whole reason the all-or-nothing rule was
                // there in the first place.
                if missing > 0 {
                    setNote(
                        String(localized: "downloads.chapter.missingPages \(chapter.title) \(missing)"),
                        on: job.id
                    )
                }
                // After the removal, so the count is what is genuinely left. One line
                // per chapter is the rate of the queue itself — paced, seconds apart —
                // not a hot loop, and it is the only record of how far a window got.
                //
                // `after` and a comic's `pages` because the page load has its own `web load`
                // line and the images have none: the 2026-11-13 trace had a comic at one
                // chapter every two to four minutes with the web view parked the whole
                // time, and nothing to say whether that was 160 pages or a stalled CDN.
                let seconds = (ContinuousClock.now - started).components
                let after = Double(seconds.seconds) + Double(seconds.attoseconds) / 1e18
                trace.note(
                    "dl ok left=\(remainingCount) missing=\(missing)"
                        + String(format: " after=%.1f", after)
                        + (pages.map { " pages=\($0)" } ?? "")
                )
            } catch is CancellationError {
                return
            } catch WebFetcher.FetchError.challengePresented(let url) {
                guard lanes[host]?.token == token else { return }
                // The chapter stays at the head of its book, so the retry after
                // the sheet is the chapter that hit the wall.
                hitWall(
                    ChallengeRequest(url: url, doing: .download(job.book.shownName)),
                    because: WebFetcher.FetchError.challengePresented(url), on: host
                )
            } catch WebFetcher.FetchError.signInRequired(let url) {
                guard lanes[host]?.token == token else { return }
                // The same hold for the same reason: nothing the queue can do by
                // itself will get this host's next chapter, and grinding through
                // the rest of the book collecting identical failures would only
                // bury the one message that matters.
                hitWall(
                    ChallengeRequest(
                        url: url, reason: .signIn, doing: .download(job.book.shownName)
                    ),
                    because: WebFetcher.FetchError.signInRequired(url), on: host
                )
            } catch {
                guard lanes[host]?.token == token else { return }
                // A single unreadable chapter must not strand the rest of the
                // book, so it is set aside and reported, and the queue walks on.
                //
                // But walking on is only right while the failure is *about the
                // chapter*. When it is not — a Cloudflare clearance that did not
                // take, a host that has started refusing us, a web view that has
                // stopped navigating — every chapter fails, and walking past each
                // one in turn reaches the end of the book having fetched nothing.
                //
                // So a streak holds the book instead, with the reason on its row,
                // and the books behind it carry on. The chapters the streak set
                // aside go back in front of the one that hit the limit: none of
                // them was given a fair attempt.
                if case BookService.ServiceError.refused = error {
                    trace.note("dl refused left=\(job.remaining.count + job.failed.count)")
                    holdActive(note: error.localizedDescription, on: host)
                } else if noteChapterFailed(on: host) {
                    trace.note(
                        "dl streak left=\(job.remaining.count + job.failed.count) "
                            + "err=\(WebFetcher.traceName(of: error))"
                    )
                    holdActive(
                        note: String(
                            localized: "downloads.paused.repeatedFailures \(error.localizedDescription)"
                        ),
                        on: host
                    )
                } else {
                    guard setAsideIfStillQueued(chapter, on: host) else { return }
                    setNote(error.localizedDescription, on: job.id)
                    // The kind, because "the chapter page timed out" and "every image
                    // was refused" are different reports and nothing else here tells them
                    // apart.
                    trace.note("dl fail left=\(remainingCount) err=\(WebFetcher.traceName(of: error))")
                }
            }
            // Checked after every outcome: a chapter that failed is still a
            // chapter this lane is done with.
            if isDraining { return }
            // The site's next book in the same loop, which keeps the lane's rest
            // countdown going across the hand-over.
            guard pickNext(on: host) else { break }
            await pacer.pace(host: host)
            if restIsDue(on: host) {
                try? await Task.sleep(for: .seconds(Double.random(in: 15...45)))
                // A drain asked for during the rest must not wait through one
                // more fetch: backgrounding grants seconds, and the rest may
                // already have spent most of them.
                if isDraining { return }
            }
        }
    }

    /// Takes a lane down once its loop is over, and brings the queue to rest when it was
    /// the last one. Nothing when the lane was already taken down or replaced from
    /// outside — that caller has done the bookkeeping.
    private func laneEnded(_ host: String, token: Int) {
        guard lanes[host]?.token == token else { return }
        if let i = laneIndex(host) { retireIfTried(i) }
        lanes[host] = nil
        guard lanes.isEmpty else {
            persistQueue()
            return
        }
        // The count here is the queue the app will come back to.
        if isDraining { trace.note("dl drained left=\(remainingCount)") }
        settleIfNoLanes()
    }

    /// Settles which book a lane is on: the current one while it has work and nothing
    /// holds it, otherwise its site's first book free to go. Returns false when none is.
    private func pickNext(on host: String) -> Bool {
        if let i = laneIndex(host) { retireIfTried(i) }
        if let job = laneJob(host), job.hold == nil { return true }
        guard let next = jobs.first(where: { $0.hold == nil && $0.rule.host == host }) else {
            return false
        }
        lanes[host]?.bookId = next.id
        // A streak of the last book's failures says nothing about this one.
        lanes[host]?.failureStreak = 0
        // Another book means another page in the web view, so the one that put up the
        // wall will not be there by the time the sheet is.
        wall?.reload = true
        trace.note("dl next n=\(next.remaining.count) books=\(jobs.count) lanes=\(lanes.count)")
        persistQueue()
        return true
    }

    /// Holds every book on the host that put up a wall, and keeps the wall for later.
    ///
    /// Every book on the host, not just this one: the next would only meet the same
    /// wall, and each attempt is one more request at a host already suspicious of us.
    ///
    /// A wall straight after the reader closed the sheet means the check did not
    /// take — dismissed unsolved, or a clearance the host would not honour. Putting the
    /// sheet straight back would make the reader fight the same wall again before any
    /// other book could move, so the host's books are paused with the reason instead,
    /// and a tap on resume tries them again.
    private func hitWall(
        _ request: ChallengeRequest, because error: WebFetcher.FetchError, on host: String
    ) {
        guard let job = laneJob(host) else { return }
        let gaveUp = job.retryingWall
        // The wall's kind, not its address: a queue parked on a sign-in and one parked on
        // a verification look the same from outside and need opposite things from the user.
        trace.note(
            "dl held signIn=\(request.reason == .signIn ? 1 : 0) gaveUp=\(gaveUp ? 1 : 0) "
                + "left=\(job.remaining.count)"
        )
        for i in jobs.indices where jobs[i].rule.host == host && jobs[i].hold != .paused {
            if gaveUp {
                jobs[i].hold = .paused
                jobs[i].note = String(localized: "downloads.wall.gaveUp")
                jobs[i].retryingWall = false
            } else {
                jobs[i].hold = .wall
                jobs[i].note = error.localizedDescription
            }
        }
        if !gaveUp {
            wall = request
            // Kept back while other sites' lanes go on, and their pages take the web view
            // from the one that put the wall up — see `ChallengeRequest.reload`.
            if lanes.count > 1 { wall?.reload = true }
        }
        persistQueue()
    }

    /// A chapter from `host` landed, so whatever check its books were retrying after
    /// has taken.
    private func wallCleared(on host: String) {
        for i in jobs.indices where jobs[i].rule.host == host && jobs[i].retryingWall {
            jobs[i].retryingWall = false
        }
    }

    private func holdActive(note: String, on host: String) {
        guard let i = laneIndex(host) else { return }
        restoreFailed(i)
        jobs[i].hold = .paused
        jobs[i].note = note
        persistQueue()
    }

    /// The chapters set aside, back in front of what is left — they came first in the
    /// book, and a resume should try them first.
    private func restoreFailed(_ i: Int) {
        jobs[i].remaining = jobs[i].failed + jobs[i].remaining
        jobs[i].failed = []
    }

    /// A book every chapter of which has been tried leaves the queue — unless some
    /// failed. Then it stays, held, holding those chapters and saying how many: the
    /// queue coming to rest with them silently gone is what made a download look
    /// complete with chapters missing.
    private func retireIfTried(_ i: Int) {
        guard jobs[i].remaining.isEmpty else { return }
        guard !jobs[i].failed.isEmpty else {
            jobs.remove(at: i)
            return
        }
        let count = jobs[i].failed.count
        trace.note("dl kept failed=\(count)")
        restoreFailed(i)
        jobs[i].hold = .paused
        jobs[i].note = String(localized: "downloads.paused.failedChapters \(count)")
    }

    private func setNote(_ note: String, on bookId: String) {
        guard let i = index(of: bookId) else { return }
        jobs[i].note = note
    }

    /// Brings the queue to rest: finished when no book is left, paused otherwise.
    ///
    /// This is also where a kept-back wall is finally put to the reader — once no
    /// lane is left running, the sheet can have the web view without taking it from
    /// anything.
    private func settle(reason: String? = nil) {
        stopLanes()
        pacer.reset()
        guard !jobs.isEmpty else {
            finish()
            return
        }
        status = .paused
        if let reason { lastError = reason }
        if pendingChallenge == nil, let wall,
           !jobs.contains(where: { $0.hold == nil }),
           jobs.contains(where: { $0.hold == .wall }) {
            pendingChallenge = wall
        }
        trace.note("dl rest books=\(jobs.count) held=\(jobs.filter { $0.hold != nil }.count)")
        persistQueue()
    }

    /// Fetches one chapter and puts it on the device.
    ///
    /// The only thing about downloading that a comic changes. Everything around this —
    /// the queue, pausing, stopping dead on a challenge, the failure streak, the rest
    /// blocks, the background drain — is about chapters rather than about what is in
    /// them, and none of it needed to know.
    ///
    /// Both paths end in a store call that writes the files first and sets
    /// `downloadedAt` second, so the flag never claims a chapter that is not there.
    ///
    /// - Returns: how many pages the chapter has — nil for a novel, which has no unit
    ///   smaller than the chapter — and how many of them the site would not give up.
    private func download(
        _ chapter: Chapter, of book: Book, from rule: SiteRule
    ) async throws -> (pages: Int?, missing: Int) {
        switch book.kind {
        case .novel:
            let paragraphs = try await service.chapterParagraphs(rule: rule, chapter: chapter)
            try downloads.save(
                paragraphs: paragraphs, book: book, siteChapterId: chapter.siteChapterId
            )
            return (nil, 0)
        case .comic:
            guard let page = URL(string: chapter.url) else { throw BookService.ServiceError.badURL }
            // The addresses first, through the web view, because only a real engine
            // runs the packed scripts these lists hide in — and that read is what a
            // challenge or a sign-in wall interrupts, which is why it stays on the same
            // path the novels take and reaches the same `catch` above.
            let urls = try await service.chapterImageURLs(rule: rule, chapter: chapter)
            let bytes = try await images.chapterImages(
                at: urls, chapterPage: page, cookies: await ImageFetcher.siteCookies()
            )
            try downloads.save(pages: bytes, book: book, siteChapterId: chapter.siteChapterId)
            return (bytes.count, bytes.lazy.filter { $0 == nil }.count)
        case .feed:
            // A subscription has nothing to download: an article is written to the device
            // by the refresh that discovered it, so every one of them is already here.
            // No screen offers this, which is why it throws rather than quietly
            // succeeding — a queue that reported progress against a book it never wrote
            // a byte for would be a download the reader cannot tell from a real one.
            throw QueueError.nothingToDownload
        }
    }

    enum QueueError: LocalizedError {
        case nothingToDownload

        var errorDescription: String? {
            switch self {
            case .nothingToDownload: return String(localized: "downloads.error.feed")
            }
        }
    }

    /// A completed run leaves nothing behind.
    ///
    /// Keeping the last book around left a full bar and a "cancel" button sitting
    /// on the book screen after the download had finished — and it stayed there
    /// through deleting the downloads, offering to cancel a run that had been over
    /// for minutes. The chapter list already shows what is on disk; the progress
    /// row exists only while there is progress.
    private func finish() {
        trace.note("dl done")
        status = .finished
        wall = nil
        pacer.reset()
        persistQueue()
    }

    /// Mirrors the queue to disk, or removes the file when there is no queue left
    /// to mirror.
    ///
    /// Called where the queue gains work and at every point it comes to rest —
    /// never per chapter; see the type comment for why that is enough. An
    /// 800-chapter queue is a few kilobytes of short strings, so doing it on the
    /// main actor costs less than the layout pass that follows the status change.
    ///
    /// Only the reader's own pause is written down. A wall or a failure streak is a
    /// judgement about this moment, and the next launch deserves a fresh attempt.
    private func persistQueue() {
        let books = jobs.filter { !$0.remaining.isEmpty || !$0.failed.isEmpty }.map {
            PersistedDownloadQueue.Entry(
                bookId: $0.id, siteChapterIds: ($0.failed + $0.remaining).map(\.siteChapterId),
                paused: $0.hold == .paused && $0.note == nil
            )
        }
        if books.isEmpty { queueStore.clear() } else { queueStore.save(books) }
    }

    private func clearDrain() {
        isDraining = false
        drainReason = nil
        notifyStopped()
    }

    private func notifyStopped() {
        guard let onStopped else { return }
        self.onStopped = nil
        onStopped()
    }

    /// A chapter landed, so whatever was going wrong is no longer going wrong.
    ///
    /// Not private, like `noteChapterFailed` and for the same reason: the two together
    /// are the rule, and half a rule is not something a test can pin.
    func noteChapterSucceeded(on host: String) {
        lanes[host]?.failureStreak = 0
    }

    /// Records a chapter `host`'s lane could not fetch.
    ///
    /// - Returns: true when the caller must hold the book and leave its chapters alone,
    ///   because the failures have stopped being about individual chapters.
    ///
    /// Not private: what matters is what this answers on the *third* call in a row, and
    /// there is no way to reach that through the public surface without three real
    /// fetches against a real host — which is to say, no way to pin the behaviour that
    /// keeps a download queue from eating itself.
    func noteChapterFailed(on host: String) -> Bool {
        guard lanes[host] != nil else { return false }
        lanes[host]?.failureStreak += 1
        return (lanes[host]?.failureStreak ?? 0) >= Self.failureLimit
    }

    /// Whether `host`'s lane has earned its longer pause, counting down the block and
    /// sampling the next one when it has.
    ///
    /// The pacer's one-to-three-second gaps keep requests from *bursting*, but a
    /// run still asks for pages far faster than anyone reads them, and the hosts'
    /// WAF answers that with a verification wall at around the twenty-chapter
    /// mark. So the run breathes: a dozen-odd chapters, then long enough away for
    /// the sustained rate to stop looking like a crawler. Both numbers are drawn
    /// fresh each time because a rest every Nth chapter on the dot is itself a
    /// fingerprint. The threshold sits under the cadence the wall was observed
    /// at; whether that is enough slack is empirical, and this is the first lever
    /// to adjust if the wall still comes.
    private func restIsDue(on host: String) -> Bool {
        guard var lane = lanes[host] else { return false }
        lane.chaptersUntilRest -= 1
        let due = lane.chaptersUntilRest <= 0
        if due { lane.chaptersUntilRest = Self.sampleRestBlock() }
        lanes[host] = lane
        return due
    }

    nonisolated private static func sampleRestBlock() -> Int {
        Int.random(in: 10...15)
    }

    /// Takes `chapter` off the head of the book `host`'s lane is fetching. Returns false
    /// when it is no longer there, and the caller must then stop.
    ///
    /// A fetch takes seconds, and `cancel()` empties the queue the moment the
    /// user taps — so by the time a fetch returns, the chapter it was for may be
    /// gone. The unguarded `removeFirst()` this replaces trapped on the empty
    /// array and took the whole app down, which is what "download all, then
    /// cancel" did every time.
    func completeIfStillQueued(_ chapter: Chapter, on host: String) -> Bool {
        guard let i = laneIndex(host), jobs[i].remaining.first?.id == chapter.id else { return false }
        jobs[i].remaining.removeFirst()
        jobs[i].completed += 1
        landed += 1
        return true
    }

    /// Moves a chapter that failed off the head of its book into `failed`, under the
    /// same guard as `completeIfStillQueued` and for the same reason. Not progress:
    /// nothing landed.
    ///
    /// Not private, for the reason `noteChapterFailed` is not: the streak's whole
    /// sequence can only be pinned by calling these in the order the loop does.
    func setAsideIfStillQueued(_ chapter: Chapter, on host: String) -> Bool {
        guard let i = laneIndex(host), jobs[i].remaining.first?.id == chapter.id else { return false }
        jobs[i].failed.append(jobs[i].remaining.removeFirst())
        return true
    }
}
