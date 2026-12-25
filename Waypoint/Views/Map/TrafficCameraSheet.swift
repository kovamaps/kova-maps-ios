import SwiftUI

/// A traffic camera's live picture. NYC DOT refreshes each still every few seconds, so the
/// sheet reloads it on the same beat while it's open.
struct TrafficCameraSheet: View {
    let camera: SpeedCamera
    /// Changing it makes a new URL, so neither URLSession nor AsyncImage hands back the old frame.
    @State private var stamp = Int(Date().timeIntervalSince1970)
    @State private var lastImage: Image?
    @State private var isForeground = PhoneScreen.showsApp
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
                if let url = frameURL {
                    AsyncImage(url: url, transaction: Transaction(animation: nil)) { phase in
                        switch phase {
                        case .success(let image):
                            image.resizable().scaledToFit()
                                .onAppear { lastImage = image }
                        case .failure:
                            // Keep the last good frame through a dropped refresh.
                            if let lastImage { lastImage.resizable().scaledToFit() } else { unavailable }
                        default:
                            if let lastImage { lastImage.resizable().scaledToFit() } else { ProgressView() }
                        }
                    }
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
        .tracksForeground($isForeground)
        // A new picture at once on coming back: the one left up is from before the phone was locked.
        .onChange(of: isForeground) { _, isForeground in
            if isForeground { stamp = Int(Date().timeIntervalSince1970) }
        }
        .task(id: isForeground) {
            guard isForeground else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(Self.refreshSeconds)) } catch { return }
                stamp = Int(Date().timeIntervalSince1970)
            }
        }
    }

    private var frameURL: URL? {
        guard let base = camera.liveImageURL,
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "t", value: String(stamp))]
        return parts.url
    }

    private var unavailable: some View {
        Label("Picture unavailable", systemImage: "video.slash")
            .font(.subheadline).foregroundStyle(.secondary)
    }
}
