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
    /// The pull that dismisses. Springs back however it ends: handed to the pager part-way, or
    /// taken by a call, it used to leave the photo hanging halfway down the screen.
    /// With Reduce Motion it is simply back; asked as it lets go, so a change of the setting counts.
    @GestureState(reset: { _, transaction in
        transaction.animation = PhotoLightbox.springBack(reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }) private var pull: CGFloat = 0
    /// Where the photo was let go to be dismissed: it leaves from there.
    @State private var released: CGFloat = 0
    /// The photo on show is zoomed in, so a drag looks around it.
    @State private var isZoomed = false

    nonisolated static func springBack(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.3)
    }

    private var dragOffset: CGFloat { max(pull, released) }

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
                        ZoomablePhoto(url: urlProvider(photo), isZoomed: $isZoomed)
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
                .updating($pull) { value, pull, _ in
                    // Only track downward drags so this never fights the paging gesture.
                    guard value.translation.height > 0,
                          pull > 0 || value.translation.height > abs(value.translation.width) else { return }
                    pull = value.translation.height
                }
                .onEnded { value in
                    let down = value.translation.height
                    guard down > abs(value.translation.width),
                          down > 120 || (down > 30 && value.predictedEndTranslation.height > 400) else { return }
                    released = down
                    dismiss()
                },
            isEnabled: !isZoomed
        )
        .onChange(of: index) { _, _ in isZoomed = false }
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

/// A single photo: pinch or double-tap to zoom, then drag to look around it.
private struct ZoomablePhoto: View {
    let url: URL?
    @Binding var isZoomed: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// As drawn, a little past the limits while the fingers are down.
    @State private var scale: CGFloat = 1
    @State private var offset: CGSize = .zero
    /// Where the pinch or drag under way began.
    @State private var startScale: CGFloat?
    @State private var startOffset: CGSize?
    @State private var fitted: CGSize = .zero
    @GestureState private var isPinching = false
    @State private var isLooking = false

    private static let limits: ClosedRange<CGFloat> = 1...4

    var body: some View {
        GeometryReader { proxy in
            GooglePhotoImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { fitted = $0 }
                        .scaleEffect(scale)
                        .offset(offset)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .contentShape(Rectangle())
                        .gesture(LookAround(isEnabled: isZoomed) { look($0, in: proxy.size) })
                        .simultaneousGesture(
                            MagnifyGesture()
                                .updating($isPinching) { _, pinching, _ in pinching = true }
                                .onChanged { value in
                                    if startScale == nil { startScale = scale }
                                    scale = min(max((startScale ?? 1) * value.magnification, 0.7), 5)
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                                scale = scale > 1 ? 1 : 2.5
                                offset = .zero
                            }
                            isZoomed = scale > 1
                        }
                        // The pinch and the drag end apart (one finger lifts first), and each
                        // counts from where it began until it does.
                        .onChange(of: isPinching) { _, pinching in
                            guard !pinching else { return }
                            startScale = nil
                            if !isLooking { settle(in: proxy.size) }
                        }
                        // Turned on its side: what was the photo's edge can be off the screen.
                        .onChange(of: proxy.size) { _, size in keepInside(size) }
                        .onChange(of: fitted) { _, _ in keepInside(proxy.size) }
                        .onChange(of: isZoomed) { _, zoomed in
                            // Paged away from: the next look at this photo is the whole of it.
                            if !zoomed, startScale == nil, scale != 1 { scale = 1; offset = .zero }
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

    /// Drags the zoomed photo by `translation` from where the drag began; nil once it is over.
    private func look(_ translation: CGPoint?, in size: CGSize) {
        guard let translation else {
            isLooking = false
            startOffset = nil
            if !isPinching { settle(in: size) }
            return
        }
        isLooking = true
        if startOffset == nil { startOffset = offset }
        let start = startOffset ?? .zero
        let room = PhotoZoom.room(fitted: fitted, scale: scale, in: size)
        offset = CGSize(
            width: RubberBand.height(start.width + translation.x, in: -room.width...room.width),
            height: RubberBand.height(start.height + translation.y, in: -room.height...room.height))
    }

    private func keepInside(_ size: CGSize) {
        let room = PhotoZoom.room(fitted: fitted, scale: scale, in: size)
        offset = PhotoZoom.held(offset, within: room)
        startOffset = nil
    }

    /// Fingers up, or taken away: back inside the limits.
    private func settle(in size: CGSize) {
        let settled = min(max(scale, Self.limits.lowerBound), Self.limits.upperBound)
        let room = PhotoZoom.room(fitted: fitted, scale: settled, in: size)
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
            scale = settled
            offset = PhotoZoom.held(offset, within: room)
        }
        isZoomed = settled > 1
    }
}

/// A one-finger drag that the pager waits for: with a SwiftUI drag, however high its priority,
/// a sideways one over a zoomed photo turned the page.
private struct LookAround: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    /// How far it has gone, or nil when it ends.
    let moved: (CGPoint?) -> Void

    func makeUIGestureRecognizer(context: Context) -> LookAroundRecognizer { LookAroundRecognizer() }

    func updateUIGestureRecognizer(_ recognizer: LookAroundRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: LookAroundRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed: moved(recognizer.translation(in: recognizer.view))
        case .ended, .cancelled: moved(nil)
        default: break
        }
    }
}

private final class LookAroundRecognizer: UIPanGestureRecognizer {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        maximumNumberOfTouches = 1
    }

    override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
        other is UIPanGestureRecognizer || super.shouldBeRequiredToFail(by: other)
    }
}

enum PhotoZoom {
    /// How far a zoomed photo can be moved each way before its edge comes inside the screen.
    static func room(fitted: CGSize, scale: CGFloat, in size: CGSize) -> CGSize {
        CGSize(width: max(0, (fitted.width * scale - size.width) / 2),
               height: max(0, (fitted.height * scale - size.height) / 2))
    }

    static func held(_ offset: CGSize, within room: CGSize) -> CGSize {
        CGSize(width: min(max(offset.width, -room.width), room.width),
               height: min(max(offset.height, -room.height), room.height))
    }
}
