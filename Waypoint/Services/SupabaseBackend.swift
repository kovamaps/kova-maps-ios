import Foundation
import Supabase

/// Talks to Supabase: Auth for turning an Apple identity token into a session, and the
/// `sync_snapshots` table (see `supabase/schema.sql`) for the actual data.
///
/// This is the one file in the app that knows a concrete backend exists. `SyncCoordinator` depends
/// on it directly for auth, since exchanging an Apple token for a session is inherently
/// Supabase-shaped plumbing, but treats it as a `SyncBackend` for pull/push — so swapping backends
/// later means replacing this file and the auth call site, not the coordinator.
final class SupabaseBackend: SyncBackend, Sendable {
    static let shared = SupabaseBackend()

    /// `nil` until `SUPABASE_URL`/`SUPABASE_ANON_KEY` in `Secrets.xcconfig` hold real values —
    /// see `Secrets.xcconfig.example`.
    private let client: SupabaseClient?

    var isConfigured: Bool { client != nil }

    private init() {
        guard let url = Self.configuredProjectURL, let anonKey = Self.configuredAnonKey else {
            client = nil
            return
        }
        client = SupabaseClient(supabaseURL: url, supabaseKey: anonKey)
    }

    /// The project URL from the build settings, or nil when unset or a placeholder.
    static var configuredProjectURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String).flatMap(projectURL(from:))
    }

    /// The public anon key from the build settings, or nil when unset or a placeholder.
    static var configuredAnonKey: String? {
        guard let key = (Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String)?
            .trimmingCharacters(in: .whitespaces),
            !key.isEmpty, !key.contains("$"), !key.hasPrefix("YOUR_") else { return nil }
        return key
    }

    /// The signed-in user's access token (refreshed by the SDK when it has expired), or nil
    /// signed out. Sent to Kova's Google proxy so its budgets can be per user.
    func accessToken() async -> String? {
        guard let client else { return nil }
        return try? await client.auth.session.accessToken
    }

    /// Turns whatever the build settings actually produced into a project URL, or nothing.
    ///
    /// This crashed the app on launch for anyone who followed our own setup instructions. An
    /// xcconfig file treats `//` as the start of a comment, so
    /// `SUPABASE_URL = https://your-ref.supabase.co` builds as the literal string `https:` —
    /// scheme intact, host gone. The old check only asked for a scheme, so that value sailed
    /// through and went straight into supabase-swift, which answers a hostless URL with
    /// `preconditionFailure("supabaseURL must have a valid host.")`. And because this type is
    /// built eagerly (`SupabaseBackend.shared` is a default argument of `SyncCoordinator.init`,
    /// which runs while the first view is being constructed), that trap fired before the map
    /// ever drew: a mistyped config took the whole app down instead of switching sync off.
    ///
    /// So the host is taken however it arrives — bare, with a scheme, with slashes the config
    /// swallowed — and anything without one disables sync rather than being handed to the SDK.
    static func projectURL(from raw: String) -> URL? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://", "http://", "https:", "http:"] where host.hasPrefix(prefix) {
            host.removeFirst(prefix.count)
            break
        }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        // A project host is `<ref>.supabase.co` — anything without a dot, or with whitespace in
        // it, is a placeholder or a half-substituted build variable, not an address.
        guard !host.isEmpty, host.contains("."), !host.contains(" "), !host.contains("$") else {
            return nil
        }
        guard let url = URL(string: "https://\(host)"), url.host(percentEncoded: false)?.isEmpty == false else {
            return nil
        }
        return url
    }

    // MARK: - Auth

    /// Exchanges Apple's identity token for a Supabase session. Supabase verifies the token against
    /// Apple's public keys server-side, so this app never has to hold that logic itself.
    func signInWithApple(idToken: String) async throws -> Account {
        guard let client else { throw SyncError.notConfigured }
        let session = try await client.auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(provider: .apple, idToken: idToken)
        )
        return Account(id: session.user.id.uuidString, provider: .apple, displayName: nil, email: session.user.email)
    }

    /// Same idea as `signInWithApple(idToken:)`, for Google's identity token instead.
    func signInWithGoogle(idToken: String) async throws -> Account {
        guard let client else { throw SyncError.notConfigured }
        let session = try await client.auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(provider: .google, idToken: idToken)
        )
        return Account(id: session.user.id.uuidString, provider: .google, displayName: nil, email: session.user.email)
    }

    func signOut() async throws {
        guard let client else { return }
        try await client.auth.signOut()
    }

    /// Deletes the signed-in user and everything keyed to them. The work happens in a Postgres
    /// function running as the table owner (see `delete_my_account` in `supabase/schema.sql`):
    /// the anon key can't delete an auth user itself, and routing it through the database keeps
    /// the service role key off the phone. The `on delete cascade` / `set null` references on
    /// the tables take the rows with the user.
    func deleteAccount() async throws {
        guard let client else { throw SyncError.notConfigured }
        try await client.rpc("delete_my_account").execute()
        try? await client.auth.signOut()
    }

    // MARK: - Traffic reports

    /// Files a report against the signed-in account. Reports are per-user rows rather than an
    /// anonymous firehose so the table can be moderated later and a single device can't flood it.
    func postTrafficReport(kind: String, latitude: Double, longitude: Double) async throws {
        guard let client else { throw SyncError.notConfigured }
        let userID = try await client.auth.session.user.id
        try await client
            .from("traffic_reports")
            .insert(TrafficReportRow(
                userID: userID.uuidString,
                kind: kind,
                latitude: latitude,
                longitude: longitude,
                createdAt: Date()
            ))
            .execute()
    }

    /// Everyone's recent reports inside a bounding box.
    ///
    /// A box rather than a radius because Postgres can answer it off a plain index without PostGIS
    /// — the caller trims the corners. `since` keeps stale reports on the server rather than on
    /// the map: a lane that was blocked an hour ago usually isn't.
    func trafficReports(
        minLatitude: Double,
        maxLatitude: Double,
        minLongitude: Double,
        maxLongitude: Double,
        since: Date
    ) async throws -> [(id: UUID, kind: String, latitude: Double, longitude: Double, createdAt: Date, userID: String)] {
        guard let client else { throw SyncError.notConfigured }
        let rows: [TrafficReportRow] = try await client
            .from("traffic_reports")
            .select()
            .gte("latitude", value: minLatitude)
            .lte("latitude", value: maxLatitude)
            .gte("longitude", value: minLongitude)
            .lte("longitude", value: maxLongitude)
            .gte("created_at", value: Formatters.iso8601.string(from: since))
            .limit(200)
            .execute()
            .value
        return rows.compactMap { row in
            guard let id = row.id else { return nil }
            return (id, row.kind, row.latitude, row.longitude, row.createdAt, row.userID)
        }
    }

    /// The signed-in user's id, or nil when nobody is signed in — used to tell your own reports
    /// apart from everyone else's.
    func currentUserID() async -> String? {
        guard let client else { return nil }
        return try? await client.auth.session.user.id.uuidString
    }

    // MARK: - Feedback

    /// Inserts a feedback row (and uploads its screenshot first, if any). Works signed out: the
    /// table and bucket allow anonymous inserts and nothing else, see `supabase/schema.sql`.
    /// A retry of a report whose insert already landed fails on the primary key, which counts as
    /// delivered.
    func sendFeedback(_ report: FeedbackReport) async throws {
        guard let client else { throw SyncError.notConfigured }
        let userID = try? await client.auth.session.user.id.uuidString
        var screenshotPath: String?
        if let screenshot = report.screenshot {
            let path = "\(report.id.uuidString.lowercased()).jpg"
            do {
                try await client.storage
                    .from("feedback-screenshots")
                    .upload(path, data: screenshot, options: FileOptions(contentType: "image/jpeg", upsert: false))
            } catch let error as StorageError where error.statusCode == "409" || error.message.contains("exists") {
                // Uploaded on an earlier attempt.
            }
            screenshotPath = path
        }
        do {
            try await client
                .from("feedback")
                .insert(FeedbackRow(
                    id: report.id,
                    createdAt: report.createdAt,
                    userID: userID,
                    kind: report.kind.rawValue,
                    message: report.message,
                    contact: report.contact,
                    diagnostics: report.diagnostics,
                    screenshotPath: screenshotPath
                ), returning: .minimal)
                .execute()
        } catch let error as PostgrestError where error.code == "23505" {
            return
        }
    }

    // MARK: - Kova Tower controls

    /// Tower's switches: the raw `[{key, value}]` rows from the public `app_config` table.
    /// Parsing lives in `RemoteConfig.parse` so a bad value is dropped there, not here.
    func appConfigData() async throws -> Data {
        guard let client else { throw SyncError.notConfigured }
        return try await client.from("app_config").select("key,value").execute().data
    }

    /// Messages for everyone plus this user's own. Row-level security already hides anything
    /// withdrawn, scheduled for later, expired or addressed to someone else.
    func appMessagesData() async throws -> Data {
        guard let client else { throw SyncError.notConfigured }
        return try await client.from("app_messages").select("id,title,body,level,url,created_at").limit(20).execute().data
    }

    /// Tells Tower this user saw a message. Signed out there's nobody to attribute it to, so the
    /// local "seen" list is all there is.
    func markMessageRead(_ id: UUID) async throws {
        guard let client, let userID = try? await client.auth.session.user.id else { return }
        do {
            try await client.from("app_message_reads")
                .insert(["message_id": id.uuidString.lowercased(), "user_id": userID.uuidString.lowercased()], returning: .minimal)
                .execute()
        } catch let error as PostgrestError where error.code == "23505" {
            return
        }
    }

    /// Tells Tower which version this install runs (`report_client`, see the contract doc).
    func reportClient(installID: UUID, version: String, build: String?, osVersion: String,
                      channel: String = ClientCheckIn.channel, configKeys: [String] = ClientCheckIn.configKeys) async throws {
        guard let client else { return }
        try await client.rpc("report_client", params: ClientReport(
            installID: installID.uuidString.lowercased(), platform: "ios", appVersion: version, build: build, osVersion: osVersion,
            channel: channel, configKeys: configKeys
        )).execute()
    }

    // MARK: - SyncBackend

    func pull(for account: Account) async throws -> SyncSnapshot {
        guard let client else { throw SyncError.notConfigured }
        let rows: [SyncRow] = try await client
            .from("sync_snapshots")
            .select()
            .eq("user_id", value: account.id)
            .limit(1)
            .execute()
            .value
        guard let row = rows.first else { return .empty }
        return SyncSnapshot(favorites: row.favorites, recents: row.recents, updatedAt: row.updatedAt)
    }

    func push(_ snapshot: SyncSnapshot, for account: Account) async throws {
        guard let client else { throw SyncError.notConfigured }
        let row = SyncRow(
            userID: account.id,
            favorites: snapshot.favorites,
            recents: snapshot.recents,
            updatedAt: snapshot.updatedAt
        )
        try await client
            .from("sync_snapshots")
            .upsert(row, onConflict: "user_id")
            .execute()
    }
}

private struct ClientReport: Encodable, Sendable {
    let installID: String
    let platform: String
    let appVersion: String
    let build: String?
    let osVersion: String
    let channel: String
    let configKeys: [String]

    enum CodingKeys: String, CodingKey {
        case installID = "install_id", platform, appVersion = "app_version", build, osVersion = "os_version"
        case channel, configKeys = "config_keys"
    }
}

private struct TrafficReportRow: Codable {
    /// Assigned by Postgres, so it's absent on the way up and present on the way down.
    var id: UUID?
    let userID: String
    let kind: String
    let latitude: Double
    let longitude: Double
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userID = "user_id"
        case kind
        case latitude
        case longitude
        case createdAt = "created_at"
    }
}

extension SupabaseBackend: FeedbackSending {}

private struct FeedbackRow: Encodable {
    let id: UUID
    let createdAt: Date
    let userID: String?
    let kind: String
    let message: String
    let contact: String?
    let diagnostics: FeedbackDiagnostics?
    let screenshotPath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case userID = "user_id"
        case kind, message, contact, diagnostics
        case screenshotPath = "screenshot_path"
    }
}

private struct SyncRow: Codable {
    let userID: String
    let favorites: [FavoritePlace]
    let recents: [RecentSearch]
    let updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case favorites
        case recents
        case updatedAt = "updated_at"
    }
}
