import SwiftUI

struct GuidanceView: View {
    let display: WatchGuidance.Display

    var body: some View {
        ScrollView {
            switch display {
            case .disconnected: status("iPhone disconnected", "iphone.slash")
            case .waiting: status("Waiting for iPhone", "iphone")
            case .stale: status("Guidance expired. Check iPhone.", "clock.badge.exclamationmark")
            case .current(.idle): status("Start navigation on iPhone", "location")
            case .current(.ended): status("Navigation ended", "flag.checkered")
            case .current(.rerouting): status("Rerouting…", "arrow.triangle.swap")
            case .current(.active(let step)):
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: step.line == nil ? step.symbol : "tram.fill")
                            .accessibilityHidden(true)
                        if let line = step.line {
                            Text(verbatim: line)
                        } else if let distance = step.distance {
                            Text(verbatim: distance)
                        }
                    }
                    .font(.title2.bold()).foregroundStyle(.mint)
                    if let exit = step.exit, !exit.isEmpty {
                        Text("Exit at \(exit)").font(.headline)
                    } else if step.instruction.isEmpty {
                        Text("Continue").font(.headline)
                    } else {
                        Text(verbatim: step.instruction).font(.headline)
                    }
                    if step.hideArrival != true {
                        Divider()
                        Text("Arrival \(step.arrival, style: .time)").font(.footnote)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 4)
    }

    private func status(_ title: LocalizedStringKey, _ symbol: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.title).foregroundStyle(.mint).accessibilityHidden(true)
            Text(title).multilineTextAlignment(.center)
        }.padding(.top)
    }
}
