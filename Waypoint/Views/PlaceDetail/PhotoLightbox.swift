import SwiftUI

/// Identifies which photo set (and starting photo) the full-screen viewer should open with.
struct LightboxSelection: Identifiable {
    let id = UUID()
    let photos: [DetailedPlace.Photo]
    let index: Int
}

/// Full-screen photo viewer: swipe between photos, pinch/double-tap to zoom, drag down to dismiss.
struct PhotoLightbox: View {
    let photos: [DetailedPlace.Photo]
    let startIndex: Int
    let urlProvider: (DetailedPlace.Photo) -> URL?

    @Environment(\.dismiss) private var dismiss
    @State private var index: Int
    @State private var dragOffset: CGFloat = 0

    init(photos: [DetailedPlace.Photo], startIndex: Int, urlProvider: @escaping (DetailedPlace.Photo) -> URL?) {
        self.photos = photos
        self.startIndex = startIndex
        self.urlProvider = urlProvider
        _index = State(initialValue: startIndex)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
                .opacity(backgroundOpacity)
                .ignoresSafeArea()

            // The header sits above the pager rather than floating over it. Floated over the
            // paging view, its X did nothing on a phone, most likely because the pager and its
            // zoom gestures underneath won the tap. Side by side, the pager's frame never reaches
            // the header, so a tap there has nothing else to go to.
            VStack(spacing: 0) {
                header
                TabView(selection: $index) {
                    ForEach(Array(photos.enumerated()), id: \.element.id) { i, photo in
                        ZoomablePhoto(url: urlProvider(photo))
                            .tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: photos.count > 1 ? .always : .never))
                .offset(y: dragOffset)
            }
        }
        .overlay(alignment: .bottom) {
            if let author = currentAuthor {
                PhotoAuthorCredit(author: author)
                    .padding(.bottom, photos.count > 1 ? 44 : 16)
                    .opacity(backgroundOpacity)
            }
        }
        .statusBarHidden()
        .gesture(
            DragGesture()
                .onChanged { value in
                    // Only track downward drags so this never fights the paging gesture.
                    guard value.translation.height > 0 else { return }
                    dragOffset = value.translation.height
                }
                .onEnded { value in
                    if value.translation.height > 120 {
                        dismiss()
                    } else {
                        withAnimation(.smooth(duration: 0.3)) { dragOffset = 0 }
                    }
                }
        )
    }

    private var currentAuthor: DetailedPlace.Review.AuthorAttribution? {
        guard photos.indices.contains(index) else { return nil }
        return photos[index].authorAttributions?.first { $0.displayName?.isEmpty == false }
    }

    private var backgroundOpacity: Double {
        max(0.4, 1 - Double(dragOffset) / 400)
    }

    private var header: some View {
        HStack {
            Spacer()
            if photos.count > 1 {
                Text("\(index + 1) of \(photos.count)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Spacer()
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .scaledFont(size: 15, weight: .bold, relativeTo: .subheadline)
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    // A 44pt target around the 32pt circle. The negative padding hands the
                    // layout back its 32pt, so the circle and the "N of M" counter sit where
                    // they always did.
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .padding(-6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("closeLightboxButton")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        // The X's target already reaches 6pt below the circle; this keeps the pager starting a
        // little below that, so the target never sits over the pager's double-tap and pinch.
        .padding(.bottom, 8)
        // Keep the hit shape on the button. A shape on this stack makes the single-photo
        // viewer report the entire strip as Close, with its activation point in empty space.
        .accessibilityElement(children: .contain)
    }
}

/// "Photo: <name>", linked to the author's profile when Google gives one — a Places API
/// requirement for showing a place photo.
private struct PhotoAuthorCredit: View {
    let author: DetailedPlace.Review.AuthorAttribution

    var body: some View {
        let name = author.displayName ?? ""
        Group {
            if let uri = author.uri, let url = RemoteConfig.webURL(uri, purpose: .place) {
                Link(destination: url) { Text("Photo: \(name)").underline() }
            } else {
                Text("Photo: \(name)")
            }
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.85))
        .shadow(radius: 2)
        .accessibilityIdentifier("photoAuthorCredit")
    }
}

/// A single photo that supports pinch-to-zoom and double-tap-to-toggle-zoom.
private struct ZoomablePhoto: View {
    let url: URL?

    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { proxy in
            GooglePhotoImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale * pinch)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .gesture(
                            MagnifyGesture()
                                .updating($pinch) { value, state, _ in state = value.magnification }
                                .onEnded { value in
                                    scale = min(max(scale * value.magnification, 1), 4)
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.smooth(duration: 0.25)) {
                                scale = scale > 1 ? 1 : 2.5
                            }
                        }
                case .failure:
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(width: proxy.size.width, height: proxy.size.height)
                default:
                    ProgressView()
                        .tint(.white)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
        }
    }
}
