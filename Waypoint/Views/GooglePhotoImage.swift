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
    /// Bumped when the phone comes back online after a load failed for want of a connection,
    /// so the photo is asked for again instead of staying grey for the life of the card.
    @State private var attempt = 0
    @State private var failedOffline = false

    private struct LoadKey: Equatable {
        let url: URL?
        let attempt: Int
    }

    var body: some View {
        content(phase)
            .animation(fadesIn ? .easeOut(duration: 0.22) : nil, value: isLoaded)
            .task(id: LoadKey(url: url, attempt: attempt)) { await load() }
            .onChange(of: url) { failedOffline = false }
            .onChange(of: NetworkMonitor.shared.isConnected) { _, connected in
                guard GooglePhotoRetry.retries(connected: connected, failedOffline: failedOffline) else { return }
                failedOffline = false
                attempt += 1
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
        let outcome = await GooglePhotoLoader.load(url)
        // Scrolled away or the card closed: not a failure. The next appearance asks again
        // (and the download, shared by `GooglePhotoLoader`, carries on for it).
        guard !Task.isCancelled else { return }
        if case .image(let ready) = outcome {
            phase = .success(Image(uiImage: ready))
        } else {
            failedOffline = GooglePhotoRetry.waitsForConnection(after: outcome)
            phase = .failure
        }
    }
}

/// When a failed photo is asked for again.
enum GooglePhotoRetry {
    /// Only a load that never got an answer is retried: nothing was billed for it. Google
    /// refusing, or the day's photo budget being spent, would cost another request for nothing.
    nonisolated static func waitsForConnection(after outcome: GooglePhotoLoader.Outcome) -> Bool {
        if case .networkFailure = outcome { return true }
        return false
    }

    /// The phone came back online (or reported a change) over a photo that failed offline.
    nonisolated static func retries(connected: Bool, failedOffline: Bool) -> Bool { connected && failedOffline }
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
