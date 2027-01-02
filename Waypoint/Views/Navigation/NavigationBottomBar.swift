import SwiftUI

/// Bottom navigation card. Collapsed it's just arrival / min / mi; dragging or tapping expands it
/// into the destination row plus Add Stop, Share ETA, Report an Incident, Voice Controls, and
/// End Route — matching Apple Maps' navigation sheet: four big rows a thumb can't miss. (It had
/// eight small ones. Search Along Route is what Add Stop opens, a speed trap is one of the
/// incidents, the step list is a tap on the turn banner, and the two sound switches are the
/// three choices under Voice Controls.)
struct NavigationBottomBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let arrival: String
    /// Whole minutes left in the trip, shown through `TripDuration`.
    let minutes: Int
    let distance: String
    let destinationName: String
    var destinationPhone: String?
    var isMuted: Bool = false
    var isDriving = true
    /// Room for the pulled-up list. On a short screen (closed iPhone Duo) the whole list was
    /// taller than the space under the turn banner and End Route hung off the bottom of the
    /// screen; past this height the list scrolls instead.
    var maxExpandedHeight: CGFloat = .infinity
    var alertsOnly = false
    var onToggleAlertsOnly: () -> Void = {}
    let onEndRoute: () -> Void
    var onAddStop: () -> Void = {}
    var onReportIncident: () -> Void = {}
    var onToggleMute: () -> Void = {}
    /// Whether the cameras along the route are shown on this trip; nil where they aren't offered.
    var showsLiveCameras: Bool?
    var onToggleLiveCameras: () -> Void = {}
    /// Reports the lowered card's height so the floating map buttons can sit right above it. Never
    /// a height on the way up or down: the road camera is framed by it, and moved with every one.
    var onHeightChange: (CGFloat) -> Void = { _ in }
    /// How far a finger has the card from where it rests: negative upwards. Observed by the few
    /// views that move with it, so a pull lays out the card and nothing else.
    var pull = LiveLength()
    /// Pulled up or not. The map screen owns it: the turn banner steps aside while the list is
    /// up, as Apple's does, so the list has the whole screen.
    @Binding var isExpanded: Bool

    @State private var expandedContentHeight: CGFloat = 420
    @State private var slop = PullSlop()
    /// True while a finger is on the card. Goes back by itself however the pull ends.
    @GestureState private var isPulling = false
    /// The list swaps to the three voice choices when Voice Controls is tapped.
    @State private var isChoosingVoice = false

    /// The full-size list is about 420pt tall, 80 more with Live Share ETA and with Live Cameras;
    /// under that the rows tighten up.
    private var usesCompactRows: Bool {
        maxExpandedHeight < (FeatureFlags.liveETA && isDriving ? 505 : 425) + (showsLiveCameras == nil ? 0 : 80)
    }

    /// What the voice says, as Apple's three choices.
    enum Voice: CaseIterable {
        case off, alertsOnly, on

        var title: String {
            switch self {
            case .off: "Sound Off"
            case .alertsOnly: "Alerts Only"
            case .on: "Sound On"
            }
        }

        var symbol: String {
            switch self {
            case .off: "speaker.slash.fill"
            case .alertsOnly: "exclamationmark.bubble.fill"
            case .on: "speaker.wave.2.fill"
            }
        }

        static func current(isMuted: Bool, alertsOnly: Bool) -> Voice {
            isMuted ? .off : alertsOnly ? .alertsOnly : .on
        }
    }

    private var voice: Voice { .current(isMuted: isMuted, alertsOnly: alertsOnly) }

    /// Gets from the voice setting in force to the one picked, with the two switches the map
    /// screen offers. Turning Alerts Only on or off also unmutes, so mute is settled last.
    private func choose(_ wanted: Voice) {
        guard wanted != voice else { return }
        var muted = isMuted
        if (wanted == .alertsOnly) != alertsOnly {
            onToggleAlertsOnly()
            muted = false
        }
        if (wanted == .off) != muted { onToggleMute() }
    }

    var body: some View {
        TripCardReveal(pull: pull, isExpanded: isExpanded, listHeight: listHeight + Self.listBottom) {
            summaryRow
                .navigationPanelText()
                .padding(.horizontal, 18)
                // Apple's trip bar is a tall, thumb-sized slab: the numbers sit in its middle
                // with plenty of glass above and below.
                .padding(.top, Self.summaryTop)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeightChange($0 + TripCardPlace.loweredBottom) }
        } list: {
            // Always there, and measured before it is wanted: made when the pull ended, it came
            // in at a guessed height and grew again once laid out. Full-size rows where there's
            // room; tighter rows on a short screen (closed iPhone Duo) so the whole list and End
            // Route show at once. Scrolling is the last resort, at very large text sizes.
            ScrollView {
                expandedContent(compact: usesCompactRows)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { height in
                        withAnimation(isExpanded && !reduceMotion ? .smooth(duration: 0.25) : nil) { expandedContentHeight = height }
                    }
            }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .scrollDisabled(!listScrolls)
                .frame(height: listHeight)
                .padding(.horizontal, 14)
                .padding(.bottom, Self.listBottom)
                .allowsHitTesting(isExpanded)
                .accessibilityHidden(!isExpanded)
        }
        .overlay(alignment: .top) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
            } label: {
                VStack(spacing: 0) {
                    Capsule().fill(.secondary.opacity(0.5)).frame(width: 36, height: 4)
                        .padding(.top, 10)
                    Spacer(minLength: 0)
                }
                .frame(width: 80, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // It lies over the summary, so where the card itself can't be pulled it needs its own.
            .highPriorityGesture(pullGesture, including: listScrolls ? .all : .subviews)
            .accessibilityLabel(isExpanded ? "Collapse" : "Expand")
            .accessibilityIdentifier("navigationBottomBarToggle")
        }
        .padding(.horizontal, 10)
        .contentShape(Rectangle())
        // Dragging can start anywhere on the card, but tap-to-expand belongs only to the
        // summary/grabber. Tapping a voice or route action must not also collapse its parent.
        // High priority: the rows now stay under the finger as the card moves, and a pull that
        // began on End Route ended the trip when it let go there.
        // Not over a list long enough to scroll: scrolling it back up closed the whole card.
        .highPriorityGesture(pullGesture, including: listScrolls ? .subviews : .all)
        // A pull the system takes away (a call, Control Center, a second finger) never ends.
        .onChange(of: isPulling) { _, pulling in
            guard !pulling else { return }
            slop.start = nil
            if pull.value != 0 { settle(open: nil) }
        }
        .onDisappear { pull.value = 0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("navigationBottomBar")
    }

    private static let summaryTop: CGFloat = 30
    private static let listBottom: CGFloat = 16

    private var listHeight: CGFloat { min(expandedContentHeight, maxExpandedHeight) }
    private var listScrolls: Bool { isExpanded && expandedContentHeight > maxExpandedHeight }

    /// Where the finger was when the pull was recognised, so the card starts from rest under it
    /// rather than jumping the few points it took. Not observed.
    private final class PullSlop { var start: CGFloat? }

    private var pullGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($isPulling) { _, pulling, _ in pulling = true }
            .onChanged { value in
                let start = slop.start ?? value.translation.height
                slop.start = start
                // Tracked, so the spring that settles the card leaves at the speed of the finger.
                var tracking = Transaction()
                tracking.tracksVelocity = true
                withTransaction(tracking) { pull.value = value.translation.height - start }
            }
            .onEnded { value in
                slop.start = nil
                settle(open: Self.opens(translation: value.translation.height,
                                        predicted: value.predictedEndTranslation.height))
            }
    }

    /// One animation from under the finger to rest, open or closed; nil goes back where it was.
    private func settle(open: Bool?) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.35)) {
            pull.value = 0
            if let open { isExpanded = open }
        }
    }

    /// Up opens (true), down closes. A flick goes the way it was flicked, even at the end of a
    /// pull the other way; without one it takes 40 points.
    nonisolated static func opens(translation: CGFloat, predicted: CGFloat) -> Bool? {
        let flick = predicted - translation
        if abs(flick) > 120 { return flick < 0 }
        return abs(translation) > 40 ? translation < 0 : nil
    }

    private var summaryRow: some View {
        // Three equal columns, centred, as Apple's trip bar has them.
        HStack(spacing: 0) {
            stat(value: Self.clockOnly(arrival), label: "arrival").frame(maxWidth: .infinity)
            stat(value: TripDuration.stat(minutes: minutes).value, label: TripDuration.stat(minutes: minutes).label)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(TripDuration.spoken(minutes: minutes)) left")
            stat(value: distanceValue, label: distanceUnit).frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
        .highPriorityGesture(pullGesture, including: listScrolls ? .all : .subviews)
        .onTapGesture {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { isExpanded.toggle() }
        }
    }

    /// `distance` arrives already formatted with its unit ("0.4 mi"), so it gets split back apart
    /// to sit under the big number the way Apple stacks it. It used to be hardcoded to "mi",
    /// which was simply wrong on a phone set to kilometres.
    private var distanceParts: (value: String, unit: String) {
        let parts = distance.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { return (distance, "") }
        return (String(parts[0]), String(parts[1]))
    }

    private var distanceValue: String { distanceParts.value }
    private var distanceUnit: String { distanceParts.unit }

    /// "12:29 PM" reads "12:29" on the bar, as Apple shows it: the arrival is minutes away,
    /// so which half of the day it is goes without saying.
    static func clockOnly(_ time: String) -> String {
        time.replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: #"\s?[AaPp]\.?[Mm]\.?$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private func stat(value: String, label: String) -> some View {
        VStack(spacing: 0) {
            Text(value)
                .scaledFont(size: 34, weight: .semibold, relativeTo: .title2)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.title3.weight(.medium))
                .navigationPanelLabel()
                .navigationPanelSmallText()
        }
    }

    private func expandedContent(compact: Bool) -> some View {
        VStack(spacing: compact ? 8 : 14) {
            destinationRow(compact: compact)

            VStack(spacing: 0) {
                if isChoosingVoice {
                    voiceChoices(compact: compact)
                } else {
                    if isDriving {
                        // Opens the stops along the route, with a search for anywhere else.
                        actionRow(compact: compact, icon: "plus", tint: .blue, title: "Add Stop", action: onAddStop)
                            .accessibilityIdentifier("searchAlongRouteButton")
                        rowDivider(compact: compact)
                    }
                    shareETARow(compact: compact)
                    rowDivider(compact: compact)
                    // Hidden in Release until the Live ETA backend (kova-web #52) is deployed.
                    if FeatureFlags.liveETA {
                        LiveETARow(compact: compact, service: .shared) {
                            let trip = NavigationViewModel.shared
                            guard trip.isActive, !trip.hasAnnouncedArrival, trip.accountSession == AccountSession.generation else { return nil }
                            return Date().addingTimeInterval(trip.remainingTime)
                        }
                        rowDivider(compact: compact)
                    }
                    if isDriving {
                        // Speed traps are one of the incidents on its card.
                        actionRow(compact: compact, icon: "exclamationmark.bubble.fill", tint: .red, title: "Report an Incident", action: onReportIncident)
                        rowDivider(compact: compact)
                        if let showsLiveCameras {
                            actionRow(compact: compact, icon: showsLiveCameras ? "video.slash.fill" : "video.fill", tint: .blue,
                                      title: showsLiveCameras ? "Hide Live Cameras" : "Show Live Cameras", action: onToggleLiveCameras)
                                .accessibilityIdentifier("tripLiveCamerasButton")
                            rowDivider(compact: compact)
                        }
                    }
                    actionRow(compact: compact, icon: voice.symbol, tint: .secondary, title: "Voice Controls") {
                        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { isChoosingVoice = true }
                    }
                    .accessibilityValue(voice.title)
                }
            }
            .background(Self.rowFill, in: RoundedRectangle(cornerRadius: compact ? 18 : 26))

            Button {
                Haptics.commit()
                onEndRoute()
            } label: {
                Text("End Route")
                    .font(compact ? .headline : .title2.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, compact ? 11 : 19)
                    .background(Color(red: 0.86, green: 0.13, blue: 0.13), in: RoundedRectangle(cornerRadius: compact ? 18 : 30))
            }
            .buttonStyle(.pressableCard(cornerRadius: compact ? 18 : 30))
            .accessibilityIdentifier("endRouteButton")
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded { isChoosingVoice = false }
        }
    }

    /// Flat, not a material: a blur inside the card's glass was worked out afresh for every step
    /// of a pull.
    private static let rowFill = Color(uiColor: .tertiarySystemBackground).opacity(0.72)

    private func rowDivider(compact: Bool) -> some View {
        Divider().padding(.leading, compact ? 56 : 74).padding(.trailing, compact ? 0 : 16)
    }

    /// Sound Off, Alerts Only and Sound On, the one in force ticked. Picking one goes back to
    /// the list.
    @ViewBuilder
    private func voiceChoices(compact: Bool) -> some View {
        let choices = Voice.allCases.filter { isDriving || $0 != .alertsOnly }
        ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
            Button {
                choose(choice)
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) { isChoosingVoice = false }
            } label: {
                HStack(spacing: compact ? 14 : 18) {
                    Image(systemName: choice.symbol)
                        .scaledFont(size: compact ? 20 : 28, relativeTo: .title3)
                        .foregroundStyle(choice == voice ? Color.blue : .secondary)
                        .frame(width: compact ? 30 : 40)
                    Text(choice.title)
                        .font(compact ? .body : .title2.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    if choice == voice {
                        Image(systemName: "checkmark")
                            .font(.headline)
                            .foregroundStyle(.blue)
                    }
                }
                .padding(.horizontal, compact ? 14 : 18)
                .padding(.vertical, compact ? 7 : 17)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(choice == voice ? .isSelected : [])
            if index < choices.count - 1 { rowDivider(compact: compact) }
        }
    }

    private func destinationRow(compact: Bool) -> some View {
        HStack(spacing: compact ? 12 : 16) {
            Image(systemName: "mappin")
                .scaledFont(size: compact ? 15 : 22, weight: .semibold, relativeTo: .title3)
                .foregroundStyle(.white)
                .frame(width: compact ? 30 : 46, height: compact ? 30 : 46)
                .background(Color.pink, in: Circle())
            Text(destinationName)
                .font(compact ? .body : .title2.weight(.medium))
                .lineLimit(1)
            Spacer()
            if let phone = destinationPhone, let url = RemoteConfig.webURL(phone, purpose: .phone) {
                Button {
                    UIApplication.shared.open(url)
                } label: {
                    Image(systemName: "phone.fill")
                        .scaledFont(size: compact ? 17 : 20, relativeTo: .body)
                        .foregroundStyle(.blue)
                        .frame(width: compact ? 38 : 46, height: compact ? 38 : 46)
                        .background(.quaternary, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Call")
            }
        }
        .padding(.horizontal, compact ? 12 : 16)
        .padding(.vertical, compact ? 6 : 14)
        .background(Self.rowFill, in: RoundedRectangle(cornerRadius: compact ? 18 : 26))
    }

    /// One-time text includes the destination. Live links contain only an estimate.
    private func shareETARow(compact: Bool) -> some View {
        ShareLink(item: shareText) {
            HStack(spacing: compact ? 14 : 18) {
                Image(systemName: "person.crop.circle.badge.plus")
                    .scaledFont(size: compact ? 20 : 28, relativeTo: .title3)
                    .foregroundStyle(.green)
                    .frame(width: compact ? 30 : 40)
                // "Once" only reads right beside the live option.
                Text(FeatureFlags.liveETA ? LocalizedStringKey("Share ETA Once") : LocalizedStringKey("Share ETA"))
                    .font(compact ? .body : .title2.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, compact ? 14 : 18)
            .padding(.vertical, compact ? 7 : 17)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var shareText: String {
        "On my way to \(destinationName). ETA \(arrival) (\(TripDuration.text(minutes: minutes)))."
    }

    private func actionRow(compact: Bool, icon: String, tint: Color, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: compact ? 14 : 18) {
                Image(systemName: icon)
                    .scaledFont(size: compact ? 20 : 28, weight: .medium, relativeTo: .title3)
                    .foregroundStyle(tint)
                    .frame(width: compact ? 30 : 40)
                Text(title)
                    .font(compact ? .body : .title2.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, compact ? 14 : 18)
            .padding(.vertical, compact ? 7 : 17)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// The trip card at any height between its summary alone and its whole list. Bottom-anchored by
/// whoever places it, so its top edge keeps to the finger point for point; past either end it
/// gives a little. The pull is read here, so a drag runs this and not the card's contents.
struct TripCardReveal<Summary: View, List: View>: View {
    let pull: LiveLength
    let isExpanded: Bool
    let listHeight: CGFloat
    @ViewBuilder let summary: Summary
    @ViewBuilder let list: List

    init(pull: LiveLength, isExpanded: Bool, listHeight: CGFloat,
         @ViewBuilder summary: () -> Summary, @ViewBuilder list: () -> List) {
        self.pull = pull
        self.isExpanded = isExpanded
        self.listHeight = listHeight
        self.summary = summary()
        self.list = list()
    }

    var body: some View {
        let place = TripCardPlace(pull: pull.value, isExpanded: isExpanded, listHeight: listHeight)
        VStack(spacing: 0) {
            summary
                .padding(.bottom, TripCardPlace.loweredBottom - TripCardPlace.slack * place.progress)
            list
                .opacity(min(1, place.progress * 4))
                .frame(height: place.list, alignment: .top)
        }
        .frame(maxWidth: .infinity)
        .navigationPanelGlass()
        .offset(y: place.sink)
    }
}

/// Where a pulled trip card stands, kept apart from the view so it can be tested.
struct TripCardPlace: Equatable {
    /// Glass under the numbers with the card lowered, and with the list beneath them.
    static let loweredBottom: CGFloat = 24, raisedBottom: CGFloat = 12

    /// 0 lowered, 1 with the whole list up.
    let progress: CGFloat
    /// How much of the list shows.
    let list: CGFloat
    /// How far a lowered card gives when pulled further down.
    let sink: CGFloat

    /// What the summary's own foot loses on the way up. The list makes up for it, so the card's
    /// height changes by exactly what the finger moved.
    static let slack = loweredBottom - raisedBottom

    init(pull: CGFloat, isExpanded: Bool, listHeight: CGFloat) {
        let travel: CGFloat = max(1, listHeight - Self.slack)
        let raised: CGFloat = RubberBand.height((isExpanded ? travel : 0) - pull, in: 0...travel)
        progress = min(max(raised / travel, 0), 1)
        list = max(0, raised) + Self.slack * progress
        sink = max(0, -raised)
    }
}

/// Fades what stands above the trip card as the card is pulled up over it.
struct FadesUnderTripList: ViewModifier {
    let pull: LiveLength
    let isExpanded: Bool

    func body(content: Content) -> some View {
        content.opacity(Self.opacity(pull: pull.value, isExpanded: isExpanded))
    }

    /// Gone by the time the card is 140 points up, and until it is lowered again.
    static func opacity(pull: CGFloat, isExpanded: Bool) -> Double {
        isExpanded ? 0 : 1 - Double(min(1, max(0, -pull) / CGFloat(140)))
    }
}
