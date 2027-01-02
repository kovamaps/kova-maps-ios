import SwiftUI

/// The pictures of the live cameras, docked at the foot of the map: a strip of them, or the one that
/// is open. The map above stays free to move and tap. Folded, it is a button (`LiveCameraPill`).
struct LiveCameraDock: View {
    let model: LiveCamerasModel
    /// How tall an open picture may be.
    var pictureHeight: CGFloat = 200
    let onFold: () -> Void
    /// Turns the layer off.
    let onTurnOff: () -> Void
    /// A card was tapped, or Previous, Next or another view: the map may have to show it.
    let onOpen: (LiveCamera) -> Void

    var body: some View {
        Group {
            if let camera = model.open {
                LiveCameraPicture(camera: camera, model: model, pictureHeight: pictureHeight, onOpen: onOpen)
            } else {
                LiveCameraStrip(model: model, onFold: onFold, onTurnOff: onTurnOff, onOpen: onOpen)
            }
        }
        .glassEffect(.regular, in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
        // Over the map: past this it would leave none of it.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityElement(children: .contain)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 24, style: .continuous) }
}

/// The strip folded away: how many cameras there are, and the way back.
struct LiveCameraPill: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "video.fill").foregroundStyle(.blue)
                Text("Live Cameras").foregroundStyle(.primary)
                if count > 0 { Text(count, format: .number).foregroundStyle(.secondary).monospacedDigit() }
                Image(systemName: "chevron.up").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .font(.footnote.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityLabel("Live cameras, \(count)")
        .accessibilityHint("Shows their pictures.")
        .accessibilityIdentifier("liveCamerasPill")
    }
}

/// The same on a drive, a button the size of the one it stands beside.
struct LiveCameraTripButton: View {
    let count: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "video.fill")
                .scaledFont(size: 17, weight: .medium, relativeTo: .body)
                .foregroundStyle(Color.blue)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .overlay(alignment: .topTrailing) {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.caption2.weight(.bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 18, minHeight: 18)
                        .background(.blue, in: Capsule())
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        // One element: the picture and the count inside aren't things of their own.
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityLabel("Live cameras, \(count) ahead")
        .accessibilityHint("Shows their pictures.")
        .accessibilityIdentifier("liveCamerasTripButton")
    }
}

private struct LiveCameraStrip: View {
    let model: LiveCamerasModel
    let onFold: () -> Void
    let onTurnOff: () -> Void
    let onOpen: (LiveCamera) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "video.fill").foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Live Cameras").font(.footnote.weight(.semibold))
                    Text(Self.summary(status: model.status, count: model.count, shown: model.sites, isDrive: model.scope.isDrive))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityIdentifier("liveCamerasSummary")
                }
                .lineLimit(1)
                Spacer(minLength: 4)
                DockButton(symbol: "chevron.down", label: "Fold the pictures away", action: onFold)
                    .accessibilityIdentifier("liveCamerasFold")
                DockButton(symbol: "xmark", label: "Turn live cameras off", action: onTurnOff)
            }
            .font(.footnote)
            .padding(.leading, 14)
            .padding(.trailing, 4)

            if !model.sites.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    // Lazy: only the cards scrolled into the strip ask an agency for anything.
                    LazyHStack(spacing: 8) {
                        ForEach(model.sites) { site in
                            LiveCameraCard(site: site, pictures: model.pictures) { onOpen(site.camera) }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .frame(height: LiveCameraCard.height)
                // The first card again when the cameras are others.
                .id(model.sites.first?.id)
                LiveCameraCredits(feeds: model.sites.map(\.camera.feed))
                    .padding(.horizontal, 14)
                    .padding(.top, 5)
                    .padding(.bottom, 10)
            }
        }
    }

    static func summary(status: LiveCamerasModel.Status, count: Int, shown: [LiveCameraSite], isDrive: Bool) -> String {
        let listed = shown.reduce(0) { $0 + $1.views }
        switch status {
        case .loading: return "Looking for cameras…"
        case .missing: return "Could not be loaded. Trying again soon"
        case .far: return count > 0 ? "\(count.formatted()) in view. Zoom in for pictures" : "Zoom in to see them"
        case .ready where count == 0: return isDrive ? "None ahead on this drive" : "None here"
        case .ready where isDrive: return listed < count ? "Next \(shown.count) of \(count.formatted()) on this drive" : "\(count) ahead on this drive"
        case .ready: return listed < count ? "Nearest \(shown.count) of \(count.formatted())" : "\(count) in view"
        }
    }
}

/// What a licence asks to be said is said wherever its pictures are.
private struct LiveCameraCredits: View {
    let feeds: [LiveCameraFeed]

    var body: some View {
        Text(Self.text(feeds))
            .scaledFont(size: 9, weight: .regular, relativeTo: .caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func text(_ feeds: [LiveCameraFeed]) -> String {
        let feeds = LiveCameraFeed.allCases.filter(feeds.contains)
        return (["Pictures: " + feeds.map(\.agency).joined(separator: ", ") + "."] + feeds.compactMap(\.credit)).joined(separator: " ")
    }
}

private struct LiveCameraCard: View {
    static let height: CGFloat = 104
    let site: LiveCameraSite
    let pictures: LiveCameraPictures
    let action: () -> Void

    private var camera: LiveCamera { site.camera }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                LiveCameraImage(camera: camera, pictures: pictures,
                                // A card is a glance: an agency is asked less often than for an open picture.
                                seconds: max(90, camera.feed.refreshSeconds), fills: true)
                    .frame(width: 128, height: 80)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if site.views > 1 {
                            Text("\(site.views) views")
                                .scaledFont(size: 10, weight: .semibold, relativeTo: .caption2)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.black.opacity(0.6), in: Capsule())
                                .padding(5)
                        }
                    }
                Text(camera.title)
                    .scaledFont(size: 11, weight: .medium, relativeTo: .caption2)
                    .lineLimit(1)
                    .frame(width: 128, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // One element: the picture and the count inside aren't things of their own.
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
        .accessibilityLabel([camera.title, camera.view].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Opens its picture.")
        .accessibilityIdentifier("liveCameraCard")
    }
}

/// One camera's picture, loaded again on its agency's beat while it is on screen.
private struct LiveCameraPicture: View {
    let camera: LiveCamera
    let model: LiveCamerasModel
    let pictureHeight: CGFloat
    let onOpen: (LiveCamera) -> Void

    var body: some View {
        let views = model.views
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(camera.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                        .accessibilityIdentifier("liveCameraTitle")
                    Text([camera.view, "New picture \(camera.feed.cadence)"].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                step(-1, symbol: "chevron.left", label: "Previous camera")
                step(1, symbol: "chevron.right", label: "Next camera")
                DockButton(symbol: "xmark", label: "Close the picture") { model.close() }
                    .accessibilityIdentifier("liveCameraClose")
            }
            .padding(.leading, 14)
            .padding(.trailing, 4)

            LiveCameraImage(camera: camera, pictures: model.pictures, seconds: camera.feed.refreshSeconds, fills: false)
                .frame(maxWidth: .infinity)
                .frame(height: pictureHeight)
                .background(.black.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 10)

            if views.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(views.enumerated()), id: \.element.id) { index, other in
                            Button { onOpen(other) } label: {
                                Text(other.view ?? "View \(index + 1)")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 32)
                                    .foregroundStyle(other.id == camera.id ? Color.white : .primary)
                                    .background(other.id == camera.id ? AnyShapeStyle(Color.blue) : AnyShapeStyle(.quaternary), in: Capsule())
                                    .contentShape(Rectangle().inset(by: -6))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(other.id == camera.id ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 12)
                }
            }
            LiveCameraCredits(feeds: [camera.feed]).padding(.horizontal, 14)
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
    }

    @ViewBuilder private func step(_ by: Int, symbol: String, label: String) -> some View {
        let next = model.neighbour(by)
        DockButton(symbol: symbol, label: label) { if let next { onOpen(next) } }
            .disabled(next == nil)
            .opacity(next == nil ? 0.3 : 1)
    }
}

private struct DockButton: View {
    let symbol: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .scaledFont(size: 14, weight: .semibold, relativeTo: .footnote)
                .foregroundStyle(.primary)
                .frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A camera's last picture, kept fresh while it is on screen and the app is in front.
struct LiveCameraImage: View {
    let camera: LiveCamera
    let pictures: LiveCameraPictures
    let seconds: TimeInterval
    /// Fills its frame, cropped, or shows the whole picture.
    let fills: Bool
    @State private var isForeground = PhoneScreen.showsApp

    private struct Key: Equatable { let id: String, isForeground: Bool }

    var body: some View {
        let frame = pictures.frames[camera.id]
        ZStack {
            Rectangle().fill(.quaternary)
            if let image = frame?.image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: fills ? .fill : .fit)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else if frame?.failed == true {
                Label("No picture now", systemImage: "video.slash")
                    .font(fills ? .caption2 : .subheadline)
                    .foregroundStyle(fills ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white.opacity(0.8)))
            } else {
                ProgressView().tint(fills ? nil : .white)
            }
        }
        .clipped()
        .overlay(alignment: .bottomLeading) {
            if frame?.image != nil, frame?.failed == true {
                Text("Paused").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: Capsule()).padding(6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(frame?.image == nil ? "No picture now" : "Live picture from \(camera.title)")
        // Not behind the lock screen, where a trip keeps the app running.
        .tracksForeground($isForeground)
        .task(id: Key(id: camera.id, isForeground: isForeground)) {
            if isForeground { await pictures.follow(camera, every: seconds) }
        }
    }
}
