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
            .onChange(of: url) {
                // Another photo in this view: nothing of the last one's state carries over.
                retry = GooglePhotoRetry()
                phase = .empty
            }
            .onChange(of: NetworkMonitor.shared.reconnects) { _, reconnects in
                apply(retry.reconnected(reconnects: reconnects, connected: NetworkMonitor.shared.isConnected))
            }
    }

    private func apply(_ effect: GooglePhotoRetry.Effect) {
        switch effect {
        case .none: break
        case .retryNow: attempt += 1
        case .retryAfterDelay:
            let scheduled = attempt
            Task { @MainActor in
                try? await Task.sleep(for: GooglePhotoRetry.delay)
                // Only if nothing else asked again meanwhile (a reconnect, another photo).
                if attempt == scheduled, retry.isWaiting { attempt += 1 }
            }
        }
    }

    private func load() async {
        guard let url else {
            phase = .empty
            return
        }
        // Photos are billed per request, so check the disk cache before spending one.
        if let cached = await GooglePhotoLoader.cached(url) {
            fadesIn = false
            phase = .success(Image(uiImage: cached))
            return
        }
        // A retry after a failure keeps the failed tile up until it has something better;
        // anything else (a new photo in a reused view) starts from the loading tile.
        if case .failure = phase {} else { phase = .empty }
        fadesIn = true
        let startedAt = NetworkMonitor.shared.reconnects
        let outcome = await GooglePhotoLoader.load(url)
        let effect = retry.finished(outcome, cancelled: Task.isCancelled, startedAt: startedAt,
                                    reconnects: NetworkMonitor.shared.reconnects,
                                    connected: NetworkMonitor.shared.isConnected)
        // Scrolled away or the card closed: not a failure. The next appearance asks again
        // (and the load, shared by `GooglePhotoFetcher`, carries on for it).
        guard !Task.isCancelled else { return }
        switch outcome {
        case .image(let ready): phase = .success(Image(uiImage: ready))
        default: phase = .failure
        }
        apply(effect)
    }
}

/// When a failed photo is asked for again: the pure half of `GooglePhotoImage`.
///
/// Only a load that cost nothing is retried on its own (`GooglePhotoLoader.Outcome.retryable`);
/// one that may have been billed, Google's refusal or the spend gate's would cost a request for
/// nothing, or be refused again without one.
struct GooglePhotoRetry: Equatable {
    enum Effect: Equatable { case none, retryNow, retryAfterDelay }

    /// Retries while the phone looked online all along (a Wi-Fi to cellular hand-over, a
    /// dropped download): a reconnect would never come to set them off.
    static let delayedRetryCap = 2
    static let delay: Duration = .seconds(3)

    /// `NetworkMonitor.reconnects` when the failed load started; nil while nothing waits.
    private(set) var waitingSince: Int?
    private(set) var delayedRetries = 0

    var isWaiting: Bool { waitingSince != nil }

    /// A load ended. A reconnect since it started counts, even one before its failure was known.
    mutating func finished(_ outcome: GooglePhotoLoader.Outcome, cancelled: Bool, startedAt: Int,
                           reconnects: Int, connected: Bool) -> Effect {
        guard !cancelled else { return .none }
        guard case .retryable = outcome else {
            waitingSince = nil
            return .none
        }
        if connected, reconnects > startedAt {
            waitingSince = nil
            return .retryNow
        }
        waitingSince = startedAt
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
