import Foundation

/// Latest value only. No route geometry, destination field, identifiers or history.
struct WatchGuidance: Codable, Equatable, Sendable {
    static let key = "guidance.v1"

    struct Step: Codable, Equatable, Sendable {
        let instruction: String
        let symbol: String
        let distance: String?
        let arrival: Date
        let line: String?
        let exit: String?
    }

    enum State: Codable, Equatable, Sendable {
        case idle, ended, rerouting, active(Step)
    }

    let sent: Date
    let observed: Date
    let state: State

    enum Display: Equatable {
        case disconnected, waiting, stale, current(State)
    }

    struct Inbox {
        private(set) var latest: WatchGuidance?

        mutating func receive(_ data: Data) {
            guard let value = try? JSONDecoder().decode(WatchGuidance.self, from: data),
                  latest.map({ value.sent > $0.sent }) ?? true else { return }
            latest = value
        }

        func display(at now: Date, connected: Bool) -> Display {
            guard connected else { return .disconnected }
            guard let latest else { return .waiting }
            switch latest.state {
            case .idle: return .current(.idle)
            case .ended: return .current(now.timeIntervalSince(latest.sent) < 60 ? .ended : .idle)
            case .active, .rerouting:
                guard (-5..<45).contains(now.timeIntervalSince(latest.observed)) else { return .stale }
                return .current(latest.state)
            }
        }
    }
}
