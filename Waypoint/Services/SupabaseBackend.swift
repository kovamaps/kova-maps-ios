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

    /// Permanently deletes the signed-in account and everything stored against it.
    ///
    /// Goes through the `delete-account` server function, which also revokes Waypoint's access
    /// with Apple when given a fresh Apple authorization code. Until that function is deployed it
    /// falls back to the `delete_my_account` database function, which deletes the same data but
    /// can't talk to Apple. The local session is dropped either way: its user no longer exists.
    func deleteAccount(appleAuthorizationCode: String?) async throws {
        guard let client else { throw SyncError.notConfigured }
        do {
            try await client.functions.invoke(
                "delete-account",
                options: FunctionInvokeOptions(body: ["appleAuthorizationCode": appleAuthorizationCode])
            )
        } catch FunctionsError.httpError(code: 404, _) {
            try await client.rpc("delete_my_account").execute()
        }
        try? await client.auth.signOut(scope: .local)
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

    /// Flags someone else's report as wrong or abusive. A second flag from another driver deletes
    /// it server-side (see `supabase/schema.sql`). Flagging the same report twice is a no-op.
    func flagTrafficReport(id: UUID) async throws {
        guard let client else { throw SyncError.notConfigured }
        let userID = try await client.auth.session.user.id
        try await client
            .from("traffic_report_flags")
            // Nothing read back: flags are write-only to the app, so there's no select policy.
            .upsert(
                ["report_id": id.uuidString, "flagged_by": userID.uuidString],
                returning: .minimal,
                ignoreDuplicates: true
            )
            .execute()
    }

    /// Takes back one of your own reports. Row-level security means it can't touch anyone else's.
    func deleteTrafficReport(id: UUID) async throws {
        guard let client else { throw SyncError.notConfigured }
        try await client.from("traffic_reports").delete().eq("id", value: id.uuidString).execute()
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

    func push(_ snapshot: SyncSnapshot, for account: Account) async throws {
        guard let client else { throw SyncError.notConfigured }
        let row = SyncRow(
            userID: account.id,
            favorites: snapshot.favorites,
            recents: snapshot.recents,
            updatedAt: snapshot.updatedAt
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
