import SwiftUI

struct LiveETARow: View {
    let compact: Bool
    let service: LiveETA
    let estimate: () -> Date?
    @State private var confirming = false
    @State private var presentedID: UUID?

    private var title: LocalizedStringKey {
        if service.creating { return "Cancel Live ETA" }
        if service.sharing { return "Stop Sharing" }
        return "Live Share ETA"
    }

    var body: some View {
        Button {
            if service.sharing { service.stop() }
            else { confirming = true }
        } label: {
            HStack(spacing: compact ? 14 : 18) {
                Image(systemName: service.sharing ? "stop.circle.fill" : "clock.arrow.2.circlepath")
                    .scaledFont(size: compact ? 20 : 28, relativeTo: .title3)
                    .foregroundStyle(service.sharing ? Color.red : .blue)
                    .frame(width: compact ? 30 : 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(compact ? .body : .title2.weight(.medium))
                    Group {
                        if service.expired {
                            Text("Link expired — share a new one")
                        } else if service.stopping {
                            Text("Stop pending. The link may still work until Kova reconnects or it expires.")
                        } else if service.delayed {
                            Text("Updates paused. Kova will retry.")
                        } else if service.failed {
                            Text("Live ETA unavailable. You can still share a one-time ETA.")
                        } else if service.sharing && !service.creating {
                            Text("Live ETA is on")
                        } else if !service.signedIn {
                            Text("Sign in to share live updates.")
                        }
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, compact ? 14 : 18)
            .padding(.vertical, compact ? 7 : 17)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!service.signedIn && !service.sharing)
        .accessibilityIdentifier("liveETAButton")
        .alert("Share live ETA?", isPresented: $confirming) {
            Button("Create Link") { service.start(estimate: estimate) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone with the link can see your arrival time, updated about every minute. Your location, destination and name stay private. Sharing stops on arrival or when navigation ends. Offline, the last estimate may remain visible until one hour after your original ETA.")
        }
        .sheet(item: Binding(get: { service.link }, set: { _ in }), onDismiss: {
            if let presentedID { service.finished(id: presentedID, sent: false) }
        }) { link in
            ETAActivitySheet(link: link, service: service)
                .onAppear { presentedID = link.id }
                .interactiveDismissDisabled()
        }
    }
}

private struct ETAActivitySheet: UIViewControllerRepresentable {
    let link: LiveETA.Link
    let service: LiveETA

    func makeUIViewController(context: Context) -> UIActivityViewController {
        // Plain text avoids asking the system to fetch a link preview.
        let sheet = UIActivityViewController(activityItems: [link.url.absoluteString], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, completed, _, error in
            let sent = completed && error == nil
            Task { @MainActor in service.finished(id: link.id, sent: sent) }
        }
        return sheet
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
