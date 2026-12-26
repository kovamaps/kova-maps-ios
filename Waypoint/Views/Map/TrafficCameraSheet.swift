import SwiftUI

/// Which still of a traffic camera to load now. None while the sheet isn't on screen: the image
/// view loads any address it is given, polling or not.
struct TrafficCameraFrames {
    private(set) var isShowing: Bool
    /// Changing it makes a new URL, so neither URLSession nor AsyncImage hands back the old frame.
    private var stamp: Int

    init(isShowing: Bool, at now: Date) {
        self.isShowing = isShowing
        stamp = Self.stamp(now)
    }

    /// Coming back asks for a new picture at once: the one left up is from before the phone was
    /// locked. Both change together, so the old address is never asked for again on the way.
    mutating func show(_ isShowing: Bool, at now: Date) {
        guard isShowing != self.isShowing else { return }
        self.isShowing = isShowing
        if isShowing { stamp = Self.stamp(now) }
    }

    mutating func next(at now: Date) {
        if isShowing { stamp = Self.stamp(now) }
    }

    func url(for picture: URL?) -> URL? {
        guard isShowing, let picture,
              var parts = URLComponents(url: picture, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "t", value: String(stamp))]
        return parts.url
    }

    private static func stamp(_ now: Date) -> Int { Int(now.timeIntervalSince1970 * 1_000) }
}

/// A traffic camera's live picture. NYC DOT refreshes each still every few seconds, so the
/// sheet reloads it on the same beat while it's open.
struct TrafficCameraSheet: View {
    let camera: SpeedCamera
    @State private var frames = TrafficCameraFrames(isShowing: PhoneScreen.showsApp, at: Date())
    @State private var lastImage: Image?
    @Environment(\.dismiss) private var dismiss

    private static let refreshSeconds: Double = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(camera.type.title, systemImage: camera.type.symbol)
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
            }
            if let name = camera.name {
                Text(name).font(.subheadline).foregroundStyle(.secondary)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.quaternary)
                if let url = frames.url(for: camera.liveImageURL) {
                    AsyncImage(url: url, transaction: Transaction(animation: nil)) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFit()
                                .onAppear { lastImage = image }
                        case .failure:
                            // Keep the last good frame through a dropped refresh.
                            if let lastImage { lastImage.resizable().scaledToFit() } else { unavailable }
                        default:
                            waiting
                        }
                    }
                } else if camera.liveImageURL != nil {
                    waiting
                }
            }
            .aspectRatio(4 / 3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityLabel("Live picture from \(camera.name ?? "the traffic camera")")
            Text("Live from NYC DOT · updates every few seconds")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(20)
        // Not behind the lock screen, where a trip keeps the app running.
        .tracksForeground(Binding { frames.isShowing } set: { frames.show($0, at: Date()) })
        .task(id: frames.isShowing) {
            guard frames.isShowing else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.refreshSeconds)) } catch { return }
                frames.next(at: Date())
            }
        }
    }

    /// The last picture while the next one loads, or while the sheet is off screen.
    @ViewBuilder private var waiting: some View {
        if let lastImage { lastImage.resizable().scaledToFit() } else { ProgressView() }
    }

    private var unavailable: some View {
        Label("Picture unavailable", systemImage: "video.slash")
            .font(.subheadline).foregroundStyle(.secondary)
    }
}
