import SwiftUI

/// Drop-in replacement for `AsyncImage` when loading a Google Places photo URL. Those URLs are
/// on the same iOS-bundle-restricted API key as every other Google call here, and `AsyncImage`
/// has no way to attach the `X-Goog-Api-Key` and `X-Ios-Bundle-Identifier` headers they need —
/// so this fetches the image data manually with both set, then renders it as `AsyncImage` would.
enum GooglePhotoImagePhase {
    case empty
    case success(Image)
    case failure
}

struct GooglePhotoImage<Content: View>: View {
    let url: URL?
    @ViewBuilder let content: (GooglePhotoImagePhase) -> Content

    private var isLoaded: Bool {
        if case .success = phase { return true }
        return false
    }

    @State private var phase: GooglePhotoImagePhase = .empty
    /// Only a photo that had to come off the network fades in. Cross-fading a cache hit would
    /// put a 200ms veil over something that was already ready to draw, which reads as the app
    /// being slower than it is.
    @State private var fadesIn = false
    /// Bumped to ask again (`GooglePhotoRetry`), instead of staying grey for the life of the card.
    @State private var attempt = 0
    @State private var retry = GooglePhotoRetry()

    private struct LoadKey: Equatable {
        let url: URL?
        let attempt: Int
    }

    var body: some View {
        content(phase)
            .animation(fadesIn ? .easeOut(duration: 0.22) : nil, value: isLoaded)
            .task(id: LoadKey(url: url, attempt: attempt)) { await load() }
            .onChange(of: url) { _, url in
                // Another photo in this view: nothing of the last one's state carries over, and
                // whatever the last one still has on its way (a load, a timer) no longer lands.
                // (The new load may have got there first: then this changes nothing.)
                if retry.show(url) { phase = .empty }
            }
            .onChange(of: NetworkMonitor.shared.reconnects) { _, reconnects in
                apply(retry.reconnected(reconnects: reconnects, connected: NetworkMonitor.shared.isConnected),
                      for: retry.ticket)
            }
    }

    private func apply(_ effect: GooglePhotoRetry.Effect, for ticket: GooglePhotoRetry.Ticket) {
        switch effect {
        case .none: break
        case .retryNow: attempt += 1
        case .retryAfterDelay, .retryLater:
            let timer = retry.timer
            let wait: Duration = if case .retryLater(let seconds) = effect { .seconds(seconds) } else { GooglePhotoRetry.delay }
            Task { @MainActor in
                try? await Task.sleep(for: wait)
                // Only the timer last set for this photo: one set before a reconnect's retry
                // failed again would otherwise go off early, on the new failure's clock.
                if retry.isCurrent(ticket), retry.timerFires(timer) { attempt += 1 }
            }
        }
    }

    private func load() async {
        // SwiftUI may start this before `onChange(of: url)` runs: the photo is taken on here too.
        if retry.show(url) { phase = .empty }
        let ticket = retry.ticket
        guard let url else { return }
        // Every write after an await checks the photo is still this one and still wanted.
        func stillMine() -> Bool { !Task.isCancelled && retry.isCurrent(ticket) }
        // Photos are billed per request, so check the disk cache before spending one.
        if let cached = await GooglePhotoLoader.cached(url) {
            guard stillMine() else { return }
            fadesIn = false
            phase = .success(Image(uiImage: cached))
            return
        }
        guard stillMine() else { return }
        // A retry after a failure keeps the failed tile up until it has something better;
        // anything else (a new photo in a reused view) starts from the loading tile.
        if case .failure = phase {} else { phase = .empty }
        fadesIn = true
        let startedAt = NetworkMonitor.shared.reconnects
        let outcome = await GooglePhotoLoader.load(url)
        // Scrolled away, the card closed, another photo: not a failure, and not this view's to
        // show. The load, shared by `GooglePhotoFetcher`, carries on for whoever asks next.
        guard stillMine() else { return }
        let effect = retry.finished(outcome, for: ticket, startedAt: startedAt,
                                    reconnects: NetworkMonitor.shared.reconnects,
                                    connected: NetworkMonitor.shared.isConnected)
        switch outcome {
        case .image(let ready): phase = .success(Image(uiImage: ready))
        default: phase = .failure
        }
        apply(effect, for: ticket)
    }
}

/// When a failed photo is asked for again: the pure half of `GooglePhotoImage`.
///
/// Only a load that cost nothing is retried on its own (`GooglePhotoLoader.Outcome.retryable`,
/// and `.retryOnReconnect` once the phone is back);
/// one that may have been billed, Google's refusal or the spend gate's would cost a request for
/// nothing, or be refused again without one. Everything is scoped to the photo shown: a load or
/// timer started for an earlier URL carries an old `Ticket` and changes nothing.
struct GooglePhotoRetry: Equatable {
    enum Effect: Equatable {
        case none, retryNow, retryAfterDelay
        /// After the fetcher's rest has ended (`seconds`, its time left and a margin): for a
        /// photo waiting on a reconnect that never comes (the path never dropped). At most
        /// `lateRetryCap` times a photo.
        case retryLater(seconds: TimeInterval)
    }

    /// Which photo, and which showing of it, a load or timer belongs to.
    struct Ticket: Equatable {
        let url: URL?
        let generation: Int
    }

    /// Delayed retries for one photo after free failures while the phone still looked online
    /// (a Wi-Fi to cellular hand-over, a dropped download), when no reconnect will come to set
    /// one off. Past it, the photo waits for a reconnect.
    static let delayedRetryCap = 2
    static let delay: Duration = .seconds(3)
    /// Late retries for one photo (`Effect.retryLater`): each is free until the rest ends, and a
    /// rest that ends costs at most one probe for every photo at once.
    static let lateRetryCap = 3
    /// Added to the fetcher's time left, so the retry lands after the rest, not on its edge.
    static let lateMargin: TimeInterval = 5

    private(set) var ticket = Ticket(url: nil, generation: 0)
    /// `NetworkMonitor.reconnects` when the failed load started; nil while nothing waits.
    private(set) var waitingSince: Int? {
        // Any change of what is waited on outdates a timer already set.
        didSet { timer += 1 }
    }
    private(set) var delayedRetries = 0
    /// `retryLater`s used for this photo (`lateRetryCap`).
    private(set) var lateRetries = 0
    /// The delayed retry that may go off: bumped by every later failure, reconnect or retry.
    private(set) var timer = 0

    var isWaiting: Bool { waitingSince != nil }

    func isCurrent(_ other: Ticket) -> Bool { other == ticket }

    /// Whether the timer set as `id` is still the one to go off.
    func timerFires(_ id: Int) -> Bool { id == timer && isWaiting }

    /// A new photo: earlier tickets go stale and the retry state starts over. The photo already
    /// shown changes nothing. True when it was a new one.
    @discardableResult
    mutating func show(_ url: URL?) -> Bool {
        guard url != ticket.url || ticket.generation == 0 else { return false }
        self = GooglePhotoRetry(ticket: Ticket(url: url, generation: ticket.generation + 1))
        return true
    }

    private init(ticket: Ticket) { self.ticket = ticket }
    init() {}

    /// A load ended. A reconnect since it started counts, even one before its failure was known.
    /// A load for an earlier photo, or one cancelled, changes nothing.
    mutating func finished(_ outcome: GooglePhotoLoader.Outcome, for loaded: Ticket, cancelled: Bool = false,
                           startedAt: Int, reconnects: Int, connected: Bool) -> Effect {
        guard !cancelled, isCurrent(loaded) else { return .none }
        let restLeft: TimeInterval?
        switch outcome {
        case .retryable: restLeft = nil
        // The image host isn't answering: a quick timer would only fail again. A reconnect may
        // fix it, or the rest ending.
        case .retryOnReconnect(let after): restLeft = after
        default:
            waitingSince = nil
            return .none
        }
        if connected, reconnects > startedAt {
            waitingSince = nil
            return .retryNow
        }
        waitingSince = startedAt
        if let restLeft {
            guard connected, lateRetries < Self.lateRetryCap else { return .none }
            lateRetries += 1
            return .retryLater(seconds: max(restLeft, 0) + Self.lateMargin)
        }
        if connected, delayedRetries < Self.delayedRetryCap {
            delayedRetries += 1
            return .retryAfterDelay
        }
        return .none
    }

    /// The phone came back online.
    mutating func reconnected(reconnects: Int, connected: Bool) -> Effect {
        guard let since = waitingSince, connected, reconnects > since else { return .none }
        waitingSince = nil
        return .retryNow
    }
}

extension GooglePhotoImage {
    /// Matches `AsyncImage(url:content:placeholder:)`'s simpler two-closure form.
    init<SuccessContent: View, PlaceholderContent: View>(
        url: URL?,
        @ViewBuilder content: @escaping (Image) -> SuccessContent,
        @ViewBuilder placeholder: @escaping () -> PlaceholderContent
    ) where Content == _ConditionalContent<SuccessContent, PlaceholderContent> {
        self.url = url
        self.content = { phase in
            if case .success(let image) = phase {
                ViewBuilder.buildEither(first: content(image))
            } else {
                ViewBuilder.buildEither(second: placeholder())
            }
        }
    }
}
