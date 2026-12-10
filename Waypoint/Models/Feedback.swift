import Foundation

/// What a feedback report is about. Raw values match the `feedback.kind` check constraint in
/// `supabase/schema.sql`, so renaming one means changing both.
enum FeedbackKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case bug
    case idea
    case mapData = "map_data"
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .bug: "Bug"
        case .idea: "Idea"
        case .mapData: "Map or transit data"
        case .other: "Other"
        }
    }

    var symbol: String {
        switch self {
        case .bug: "ladybug.fill"
        case .idea: "lightbulb.fill"
        case .mapData: "map.fill"
        case .other: "ellipsis.bubble.fill"
        }
    }
}

/// What the user typed, checked before anything leaves the phone. The same limits are enforced
/// by the table's check constraints; checking here just means the user hears about it instead of
/// getting a vague server error.
struct FeedbackDraft: Equatable, Sendable {
    static let maxMessageLength = 4000
    static let maxContactLength = 254

    var kind: FeedbackKind = .bug
    var message: String = ""
    var contact: String = ""

    enum ValidationError: Error, Equatable {
        case emptyMessage
        case messageTooLong
        case invalidContact
    }

    var trimmedMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedContact: String { contact.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The first problem, or nil when the draft can be sent.
    var validationError: ValidationError? {
        if trimmedMessage.isEmpty { return .emptyMessage }
        if trimmedMessage.count > Self.maxMessageLength { return .messageTooLong }
        let contact = trimmedContact
        if !contact.isEmpty {
            // Deliberately loose: one @, something either side, a dot in the domain.
            let parts = contact.split(separator: "@", omittingEmptySubsequences: false)
            guard contact.count <= Self.maxContactLength,
                  parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                  !parts[1].hasPrefix("."), !parts[1].hasSuffix("."),
                  !contact.contains(where: \.isWhitespace)
            else { return .invalidContact }
        }
        return nil
    }

    var isValid: Bool { validationError == nil }
}

extension FeedbackDraft.ValidationError {
    var message: String {
        switch self {
        case .emptyMessage: "Write a few words about what happened."
        case .messageTooLong: "Keep it under \(FeedbackDraft.maxMessageLength) characters."
        case .invalidContact: "That email address doesn't look right."
        }
    }
}

/// Device and app facts attached to a report when the user leaves "Include diagnostics" on.
/// Nothing here identifies the person: no device name, no identifiers, and location only when
/// they opt in, rounded to ~1 km.
struct FeedbackDiagnostics: Codable, Equatable, Sendable {
    var appVersion: String
    var appBuild: String
    var osVersion: String
    var deviceModel: String
    var renderer: String
    var mapMode: String?
    var approximateLatitude: Double?
    var approximateLongitude: Double?
    var locale: String

    enum CodingKeys: String, CodingKey {
        case appVersion = "app_version"
        case appBuild = "app_build"
        case osVersion = "os_version"
        case deviceModel = "device_model"
        case renderer
        case mapMode = "map_mode"
        case approximateLatitude = "approx_latitude"
        case approximateLongitude = "approx_longitude"
        case locale
    }

    /// Two decimal places is roughly a kilometre: enough to know which city's transit data is
    /// wrong, not enough to find a house.
    static func approximate(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }

    /// Pure builder: every input is passed in so tests don't depend on the simulator.
    static func build(
        info: [String: Any]?,
        osVersion: String,
        deviceModel: String,
        mapMode: String?,
        location: (latitude: Double, longitude: Double)?,
        includeLocation: Bool,
        locale: Locale = .current
    ) -> FeedbackDiagnostics {
        let approx = includeLocation ? location : nil
        return FeedbackDiagnostics(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            appBuild: info?["CFBundleVersion"] as? String ?? "unknown",
            osVersion: osVersion,
            deviceModel: deviceModel,
            renderer: "mapbox",
            mapMode: mapMode,
            approximateLatitude: approx.map { approximate($0.latitude) },
            approximateLongitude: approx.map { approximate($0.longitude) },
            locale: locale.identifier
        )
    }

    /// The hardware identifier (e.g. "iPhone17,1"), not the user-chosen device name.
    static var hardwareModel: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}

/// One report as it's queued on disk and sent. `id` is generated on the phone so a retry after an
/// ambiguous failure can't create a duplicate row (the insert conflicts on the primary key).
struct FeedbackReport: Codable, Equatable, Identifiable, Sendable {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var kind: FeedbackKind
    var message: String
    var contact: String?
    var diagnostics: FeedbackDiagnostics?
    /// JPEG bytes, kept only until upload; the row stores the Storage path instead.
    var screenshot: Data?
    /// Random and stable across retries. Older queued reports decode this as nil.
    var screenshotProof: UUID? = UUID()
    var attempts: Int = 0
    /// Who wrote it: the account open when it was submitted, nil signed out. A report written
    /// by an account is sent as that account and only while it's the one open: never as
    /// another account and never anonymously. Its queued copy (screenshot included) is deleted
    /// when that account signs out or is deleted (`FeedbackQueue.purge`).
    var accountID: String? = nil
    /// Whether `accountID` was recorded when the report was written. Reports queued by builds
    /// before that decode it as nil: their writer isn't known, so they are never sent and are
    /// deleted at the next flush or sign-out.
    var writerRecorded: Bool? = true
}
