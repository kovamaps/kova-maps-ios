import CryptoKit
import Foundation
import Supabase

/// Talks to Supabase: Auth for turning an Apple identity token into a session, and the
/// `sync_snapshots` table (see `supabase/schema.sql`) for the actual data.
///
/// This is the one file in the app that knows a concrete backend exists. `SyncCoordinator` depends
/// on it directly for auth, since exchanging an Apple token for a session is inherently
/// Supabase-shaped plumbing, but treats it as a `SyncBackend` for pull/push — so swapping backends
/// later means replacing this file and the auth call site, not the coordinator.
final class SupabaseBackend: AccountBackend, Sendable {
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

    /// A backend on a given client (tests: a client whose session is stubbed).
    init(client: SupabaseClient?) {
        self.client = client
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
        await caller()?.token
    }

    /// The signed-in session's access token and its user's id, read together from one session
    /// (so a pause for one account's budget is keyed to the account that was refused).
    func caller() async -> GoogleProxy.Caller? {
        guard let client, let session = try? await client.auth.session else { return nil }
        return GoogleProxy.Caller(token: session.accessToken, userID: session.user.id.uuidString.lowercased())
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
    /// `nonce` is the raw value whose SHA-256 went on the Apple request: Supabase hashes it and
    /// requires the token's `nonce` claim to match, so a replayed token is refused.
    func signInWithApple(idToken: String, nonce: String) async throws -> Account {
        guard let client else { throw SyncError.notConfigured }
        let session = try await client.auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(provider: .apple, idToken: idToken, nonce: nonce)
        )
        return Account(id: session.user.id.uuidString, provider: .apple, displayName: nil, email: session.user.email)
    }

    /// Same idea as `signInWithApple(idToken:)`, for Google's identity token instead.
    func signInWithGoogle(idToken: String, accessToken: String, nonce: String) async throws -> Account {
        guard let client else { throw SyncError.notConfigured }
        let session = try await client.auth.signInWithIdToken(
            credentials: OpenIDConnectCredentials(provider: .google, idToken: idToken, accessToken: accessToken, nonce: nonce)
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
    ///
    /// `delete_my_account` deletes whoever the session is, so the session is checked to be
    /// `userID`'s first, and signed out afterwards only if it still is: a late reply can't sign
    /// out (or have deleted) an account that signed in meanwhile.
    func deleteAccount(userID: String) async throws {
        guard let client else { throw SyncError.notConfigured }
        guard try await Self.isSession(of: userID, client) else { throw SyncError.accountChanged }
        try await client.rpc("delete_my_account").execute()
        if (try? await Self.isSession(of: userID, client)) == true { try? await client.auth.signOut() }
    }

    private static func isSession(of userID: String, _ client: SupabaseClient) async throws -> Bool {
        try await client.auth.session.user.id.uuidString.lowercased() == userID.lowercased()
    }

    // MARK: - Traffic reports

    /// Files a report against the signed-in account. Reports are per-user rows rather than an
    /// anonymous firehose so the table can be moderated later and a single device can't flood it.
    func postTrafficReport(kind: String, latitude: Double, longitude: Double) async throws {
        guard let client else { throw SyncError.notConfigured }
        let userID = try await client.auth.session.user.id
        // The id and the time are the server's (an INSERT trigger sets them); `user_id` is sent
        // only because the table's insert policy still checks it before the hardening migration.
        try await client
            .from("traffic_reports")
            .insert(NewTrafficReport(
                userID: userID.uuidString.lowercased(),
                kind: kind,
                latitude: latitude,
                longitude: longitude
            ), returning: .minimal)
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
    ) async throws -> [(id: UUID, kind: String, latitude: Double, longitude: Double, createdAt: Date, isMine: Bool)] {
        guard let client else { throw SyncError.notConfigured }
        let rows: [TrafficReportRow] = try await client
            .from("traffic_reports")
            .select("id,user_id,kind,latitude,longitude,created_at")
            .gte("latitude", value: minLatitude)
            .lte("latitude", value: maxLatitude)
            .gte("longitude", value: minLongitude)
            .lte("longitude", value: maxLongitude)
            .gte("created_at", value: Formatters.iso8601.string(from: since))
            .limit(200)
            .execute()
            .value
        let me = try? await client.auth.session.user.id
        return rows.map { row in
            (row.id, row.kind, row.latitude, row.longitude, row.createdAt, Self.isMine(reporter: row.userID, me: me))
        }
    }

    /// Other people's reports come back with the reporter masked to the all-zero UUID (the
    /// `traffic_reports` view), so the only thing the app can tell, and the only thing it asks,
    /// is whether a row is the caller's own. The zero UUID is never anyone's, and a missing or
    /// unreadable reporter isn't either.
    nonisolated static func isMine(reporter: String?, me: UUID?) -> Bool {
        guard let me, let reporter, let id = UUID(uuidString: reporter), id != maskedReporter else { return false }
        return id == me
    }

    nonisolated static let maskedReporter = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!

    // MARK: - Feedback

    /// Inserts a feedback row (and uploads its screenshot first, if any). Works signed out: the
    /// table and bucket allow anonymous inserts and nothing else, see `supabase/schema.sql`.
    /// A retry of a report whose insert already landed fails on the primary key, which counts as
    /// delivered.
    func sendFeedback(_ report: FeedbackReport) async throws {
        guard let client else { throw SyncError.notConfigured }
        let userID = try? await client.auth.session.user.id.uuidString
        let proof = userID == nil ? report.screenshotProof.map(Self.screenshotProofHeader) : nil
        var screenshotPath: String?
        if let screenshot = report.screenshot, userID != nil || proof != nil {
            let path = Self.screenshotPath(for: report.id)
            let metadata: [String: AnyJSON]? = proof.map { ["kova_feedback_proof": .string(Self.screenshotProofDigest($0))] }
            do {
                try await client.storage.from("feedback-screenshots")
                    .upload(path, data: screenshot, options: FileOptions(contentType: "image/jpeg", metadata: metadata))
                screenshotPath = path
            } catch {
                switch Self.screenshotUploadFailure(error) {
                case .alreadyUploaded:
                    screenshotPath = path
                case .sendText:
                    break
                case .retry:
                    throw error
                }
            }
        }
        do {
            let insert = try client.from("feedback")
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
            if let proof, screenshotPath != nil {
                insert.setHeader(name: "x-kova-screenshot-proof", value: proof)
            }
            try await insert.execute()
        } catch let error as PostgrestError where error.code == "23505" {
            return
        }
    }

    enum ScreenshotUploadFailure {
        case alreadyUploaded
        case sendText
        case retry
    }

    nonisolated static func screenshotUploadFailure(_ error: any Error) -> ScreenshotUploadFailure {
        let status: Int?
        let message: String
        if let storage = error as? StorageError {
            status = storage.statusCode.flatMap(Int.init)
            message = storage.message.lowercased()
            if storage.error == "Duplicate" {
                return .alreadyUploaded
            }
        } else if let http = error as? HTTPError {
            status = http.response.statusCode
            message = String(decoding: http.data.prefix(1024), as: UTF8.self).lowercased()
        } else {
            return .retry
        }
        if status == 409 || (status == 400 && message.contains("already exists")) {
            return .alreadyUploaded
        }
        if let status, [400, 403, 413, 415, 422, 429].contains(status) {
            return .sendText
        }
        if message.contains("screenshot upload limit reached") || message.contains("screenshot upload is closed") {
            return .sendText
        }
        return .retry
    }

    nonisolated static func screenshotProofHeader(_ id: UUID) -> String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    nonisolated static func screenshotProofDigest(_ proof: String) -> String {
        SHA256.hash(data: Data(proof.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The storage object for a report's screenshot: `<feedback id, lower case>.jpg`. The bucket
    /// accepts only that name (`^[0-9a-f-]{36}\.jpg$`), and the feedback row's `screenshot_path`
    /// must be exactly it.
    nonisolated static func screenshotPath(for id: UUID) -> String {
        "\(id.uuidString.lowercased()).jpg"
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
        let rows: [PulledSyncRow] = try await client
            .from("sync_snapshots")
            .select("favorites,recents,updated_at")
            .eq("user_id", value: account.id)
            .limit(1)
            .execute()
            .value
        guard let row = rows.first else { return .empty }
        return SyncSnapshot(favorites: row.favorites, recents: row.recents,
                            updatedAt: Formatters.iso8601FractionalSeconds.date(from: row.updatedAt) ?? Formatters.iso8601.date(from: row.updatedAt) ?? Date(),
                            revision: Self.revision(row.updatedAt))
    }

    /// The row's `updated_at` exactly as the server wrote it, in the form a filter can carry
    /// (`Z`, not `+00:00`, whose `+` a query string would read as a space). Compared as
    /// Postgres's own timestamp, so no precision is lost on the way through a `Date`.
    static func revision(_ updatedAt: String) -> String {
        updatedAt.hasSuffix("+00:00") ? String(updatedAt.dropLast(6)) + "Z" : updatedAt
    }

    /// The `updated_at` a push writes: never at or before the revision it replaces, so every
    /// write moves the revision on (a device whose clock runs behind, or two writes in the same
    /// instant, could otherwise leave it where it was, and a second device's write against that
    /// revision would then overwrite this one instead of conflicting).
    static func writeTime(for snapshot: SyncSnapshot) -> Date {
        guard let revision = snapshot.revision, let replaced = revisionDate(revision) else { return snapshot.updatedAt }
        return SyncCoordinator.writeTime(after: replaced, now: snapshot.updatedAt)
    }

    /// A revision (`updated_at` as Postgres wrote it, to the microsecond) as a date, rounded
    /// *up* to the millisecond a `Date` formatter can read: the write time made from it is then
    /// after the exact revision, never at it.
    static func revisionDate(_ revision: String) -> Date? {
        guard let match = revision.firstMatch(of: /^(.+T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:?\d{2})$/) else { return nil }
        let digits = String(match.2 ?? "")
        let millis = String((digits + "000").prefix(3))
        let roundUp = digits.count > 3 && digits.dropFirst(3).contains { $0 != "0" }
        guard let date = Formatters.iso8601FractionalSeconds.date(from: "\(match.1).\(millis)\(match.3)") else { return nil }
        return roundUp ? date.addingTimeInterval(0.001) : date
    }

    func push(_ snapshot: SyncSnapshot, for account: Account) async throws {
        guard let client else { throw SyncError.notConfigured }
        let row = SyncRow(
            userID: account.id,
            favorites: snapshot.favorites,
            recents: snapshot.recents,
            updatedAt: Self.writeTime(for: snapshot)
        )
        // A conditional write, so two devices syncing at once can't overwrite each other's
        // additions: only the row this device pulled is replaced. Lost the race: pull and
        // merge again (`SyncCoordinator`).
        if let revision = snapshot.revision {
            let replaced: [SyncRowID] = try await client
                .from("sync_snapshots")
                .update(row)
                .eq("user_id", value: account.id)
                .eq("updated_at", value: revision)
                .select("user_id")
                .execute()
                .value
            if replaced.isEmpty { throw SyncError.conflict }
        } else {
            do {
                try await client.from("sync_snapshots").insert(row).execute()
            } catch let error as PostgrestError where error.code == "23505" {
                // Another device made the row first.
                throw SyncError.conflict
            }
        }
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

/// A report as read back. `userID` is the caller's own id on their reports and the zero UUID on
/// everyone else's; it is only ever compared, never shown or kept.
private struct TrafficReportRow: Decodable {
    let id: UUID
    let userID: String?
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

private struct NewTrafficReport: Encodable {
    let userID: String
    let kind: String
    let latitude: Double
    let longitude: Double

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case kind, latitude, longitude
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

private struct SyncRowID: Decodable {
    let userID: String
    enum CodingKeys: String, CodingKey { case userID = "user_id" }
}

/// A pulled row, `updated_at` kept as the server's text (see `SupabaseBackend.revision`).
private struct PulledSyncRow: Decodable {
    let favorites: [FavoritePlace]
    let recents: [RecentSearch]
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case favorites
        case recents
        case updatedAt = "updated_at"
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
