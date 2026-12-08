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

    private struct Request: Equatable {
        let url: URL?
        let generation: Int
    }

    @State private var generation = AccountSession.generation
    @State private var displayedRequest: Request?
    @State private var phase: GooglePhotoImagePhase = .empty
    @State private var fadesIn = false

    var body: some View {
        let request = Request(url: url, generation: generation)
        let visiblePhase: GooglePhotoImagePhase = displayedRequest == request ? phase : .empty
        let isLoaded = if case .success = visiblePhase { true } else { false }
        content(visiblePhase)
            .animation(fadesIn ? .easeOut(duration: 0.22) : nil, value: isLoaded)
            .onAppear { generation = AccountSession.generation }
            .onReceive(NotificationCenter.default.publisher(for: UserDataScope.didChange)) { _ in
                generation = AccountSession.generation
            }
            .task(id: request) {
                guard let url = request.url else { return }
                let cached = await GooglePhotoLoader.cached(url, since: request.generation)
                guard !Task.isCancelled, AccountSession.generation == request.generation else { return }
                displayedRequest = request
                if let cached {
                    fadesIn = false
                    phase = .success(Image(uiImage: cached))
                    return
                }
                fadesIn = true
                phase = .empty
                // A list cover is bought only once its row has stayed on screen a moment: a fling
                // through a long list or directory cancels this task before then, and buys nothing.
                if url.scheme == PlacePhoto.scheme {
                    try? await Task.sleep(for: GooglePhotoLoader.onScreenDelay)
                    if Task.isCancelled { return }
                }
                let ready = await GooglePhotoLoader.image(at: url)
                guard !Task.isCancelled, AccountSession.generation == request.generation else { return }
                phase = ready.map { .success(Image(uiImage: $0)) } ?? .failure
            }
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
