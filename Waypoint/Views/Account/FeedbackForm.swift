import PhotosUI
import SwiftUI
import UIKit

/// "Send Feedback": a bug, an idea, or wrong map/transit data, sent to the `feedback` table.
/// Pushed from the Profile sheet, or presented on its own after a shake (with a screenshot of
/// whatever was on screen already attached).
struct FeedbackForm: View {
    @Environment(\.dismiss) private var dismiss

    var isSignedIn: Bool
    /// Set when opened by shaking: the screen as it was, attached by default.
    var initialScreenshot: UIImage?
    /// When presented standalone it needs its own Cancel button.
    var showsCancel = false

    @State private var draft = FeedbackDraft()
    @State private var includeDiagnostics = true
    @State private var includeLocation = false
    @State private var photoItem: PhotosPickerItem?
    @State private var screenshot: UIImage?
    @State private var didSeedScreenshot = false
    @State private var isSending = false
    @State private var outcome: FeedbackService.Outcome?
    @State private var showValidation = false
    @FocusState private var messageFocused: Bool

    private let service = FeedbackService.shared

    var body: some View {
        Form {
            if let outcome, outcome == .sent || outcome == .queued {
                resultSection(outcome)
            } else {
                kindSection
                messageSection
                if !isSignedIn { contactSection }
                screenshotSection
                diagnosticsSection
                sendSection
            }
        }
        .navigationTitle("Send Feedback")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCancel {
                ToolbarItem(placement: .cancellationAction) {
                    Button(outcome == .sent || outcome == .queued ? "Done" : "Cancel") { dismiss() }
                }
            }
        }
        .onAppear {
            if !didSeedScreenshot {
                screenshot = initialScreenshot
                didSeedScreenshot = true
            }
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    screenshot = image
                }
            }
        }
    }

    private var kindSection: some View {
        Section("What's this about?") {
            Picker("Type", selection: $draft.kind) {
                ForEach(FeedbackKind.allCases) { kind in
                    Label(kind.label, systemImage: kind.symbol).tag(kind)
                }
            }
            .pickerStyle(.navigationLink)
        }
    }

    private var messageSection: some View {
        Section {
            TextField(placeholder, text: $draft.message, axis: .vertical)
                .lineLimit(5...12)
                .focused($messageFocused)
                .accessibilityIdentifier("feedbackMessage")
        } header: {
            Text("Message")
        } footer: {
            if showValidation, let error = draft.validationError, error != .invalidContact {
                Text(error.message).foregroundStyle(.red)
            }
        }
    }

    private var placeholder: String {
        switch draft.kind {
        case .bug: "What happened, and what did you expect?"
        case .idea: "What would make Kova Maps better?"
        case .mapData: "Which place, line or stop is wrong, and how?"
        case .other: "Tell us anything."
        }
    }

    private var contactSection: some View {
        Section {
            TextField("Email (optional)", text: $draft.contact)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } footer: {
            if showValidation, draft.validationError == .invalidContact {
                Text(FeedbackDraft.ValidationError.invalidContact.message).foregroundStyle(.red)
            } else {
                Text("Only if you'd like a reply.")
            }
        }
    }

    private var screenshotSection: some View {
        Section("Screenshot") {
            if let screenshot {
                HStack(spacing: 12) {
                    Image(uiImage: screenshot)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("Attached").foregroundStyle(.secondary)
                    Spacer()
                    Button("Remove", role: .destructive) {
                        self.screenshot = nil
                        photoItem = nil
                    }
                    .buttonStyle(.borderless)
                }
            }
            PhotosPicker(selection: $photoItem, matching: .screenshots) {
                Label(screenshot == nil ? "Attach Screenshot" : "Choose Another", systemImage: "photo.on.rectangle")
            }
        }
    }

    private var diagnosticsSection: some View {
        Section {
            Toggle("Include diagnostics", isOn: $includeDiagnostics)
            if includeDiagnostics {
                Toggle("Include approximate location", isOn: $includeLocation)
            }
        } footer: {
            Text(includeDiagnostics
                 ? "App version, iOS version, device model and current map mode\(includeLocation ? ", plus your location rounded to about 1 km" : "")."
                 : "Only what you typed is sent.")
        }
    }

    private var sendSection: some View {
        Section {
            Button {
                Task { await send() }
            } label: {
                HStack {
                    Spacer()
                    if isSending { ProgressView() } else { Text("Send").fontWeight(.semibold) }
                    Spacer()
                }
            }
            .disabled(isSending)
            .accessibilityIdentifier("feedbackSend")
        } footer: {
            switch outcome {
            case .rateLimited(let seconds):
                Text("You just sent one. Try again in \(seconds)s.").foregroundStyle(.orange)
            case .failed(let message):
                Text(message).foregroundStyle(.red)
            default:
                EmptyView()
            }
        }
    }

    private func resultSection(_ outcome: FeedbackService.Outcome) -> some View {
        Section {
            VStack(spacing: 12) {
                Image(systemName: outcome == .sent ? "checkmark.circle.fill" : "tray.and.arrow.up.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(outcome == .sent ? .green : .orange)
                Text(outcome == .sent ? "Thanks — sent" : "Saved for later")
                    .font(.headline)
                Text(outcome == .sent
                     ? "Your feedback reached us."
                     : "You're offline or the server didn't answer. It'll send automatically next time you're online.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }

    private func send() async {
        showValidation = true
        guard draft.isValid else {
            messageFocused = draft.validationError != .invalidContact
            return
        }
        isSending = true
        defer { isSending = false }
        let contact = isSignedIn ? "" : draft.trimmedContact
        let report = FeedbackReport(
            kind: draft.kind,
            message: draft.trimmedMessage,
            contact: contact.isEmpty ? nil : contact,
            diagnostics: includeDiagnostics ? service.diagnostics(includeLocation: includeLocation) : nil,
            screenshot: screenshot.flatMap(Self.jpeg)
        )
        outcome = await service.submit(report)
    }

    /// Downscaled so a queued report stays small on disk and cheap on cellular.
    private static func jpeg(_ image: UIImage) -> Data? {
        let maxSide: CGFloat = 1600
        let scale = min(1, maxSide / max(image.size.width, image.size.height))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        // The bucket takes JPEGs up to 5 MB; a busy 1600 px screenshot is far below that, but a
        // refused upload would lose the report's picture, so step the quality down if needed.
        for quality in [0.7, 0.5, 0.3] {
            if let data = resized.jpegData(compressionQuality: quality), data.count <= maxScreenshotBytes { return data }
        }
        return nil
    }

    static let maxScreenshotBytes = 5 * 1024 * 1024
}

// MARK: - Shake to report

extension UIWindow {
    /// The app's windows get first crack at a shake; it's turned into a notification the app
    /// listens for, since SwiftUI has no shake gesture of its own.
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .feedbackShake, object: self)
        }
        super.motionEnded(motion, with: event)
    }
}

extension Notification.Name {
    static let feedbackShake = Notification.Name("waypoint.feedbackShake")
}

enum ShakeToReport {
    /// Snapshots the window that was shaken and presents the feedback form over whatever is on
    /// top, including other sheets. Ignored if the form is already up.
    @MainActor
    static func present(from window: UIWindow) {
        guard var top = window.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        if top is FeedbackHostingController { return }

        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: false) }
        let host = FeedbackHostingController(rootView: AnyView(
            NavigationStack {
                FeedbackForm(isSignedIn: AccountStore.shared.isSignedIn, initialScreenshot: image, showsCancel: true)
            }
        ))
        top.present(host, animated: true)
    }
}

final class FeedbackHostingController: UIHostingController<AnyView> {}
