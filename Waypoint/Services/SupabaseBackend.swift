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

    /// The account the app has open (`AccountStore`'s saved one), read on any thread. The SDK
    /// keeps its session in the keychain, which outlives the app's own record (a reinstall, a
    /// sign-out that never reached the SDK): a session that isn't this account's is never used.
    private let appAccountID: @Sendable () -> String?

    var isConfigured: Bool { client != nil }

    private init() {
        appAccountID = { AccountStore.persistedAccount(in: UserDefaults.standard)?.id }
        guard let url = Self.configuredProjectURL, let anonKey = Self.configuredAnonKey else {
            client = nil
            return
        }
        client = SupabaseClient(supabaseURL: url, supabaseKey: anonKey)
    }

    /// A backend on a given client (tests: a client whose session is stubbed, and the account
    /// the app is meant to have open).
    init(client: SupabaseClient?, appAccountID: @escaping @Sendable () -> String?) {
        self.client = client
        self.appAccountID = appAccountID
    }

    // MARK: - Whose session

    /// The SDK's session, as it relates to the account the app has open.
    enum SessionOwner {
        /// No session: requests go with the public key only.
        case none
        /// The open account's own session.
        case app(Session)
        /// A session for someone the app doesn't have open (left in the keychain by an earlier
        /// install or a sign-out that never reached the SDK, or one a sign-in is still finishing).
        /// The SDK would put its token on every request, so nothing is sent while it's there.
        case foreign
    }

    static func sameUser(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// Read from the stored session first, so a foreign one is never refreshed (which would
    /// itself be a request made as that user).
    func sessionOwner() async -> SessionOwner {
        guard let client, let stored = client.auth.currentSession else { return .none }
        guard let expected = appAccountID(), Self.sameUser(stored.user.id.uuidString, expected) else { return .foreign }
        guard let session = try? await client.auth.session else { return .none }
        return Self.sameUser(session.user.id.uuidString, expected) ? .app(session) : .foreign
    }

    /// The client, for a request that may go signed in or signed out: refused while a foreign
    /// session is stored (it would go as that user).
    private func clientForAnyCaller() async throws -> (SupabaseClient, Session?) {
        guard let client else { throw SyncError.notConfigured }
        switch await sessionOwner() {
        case .none: return (client, nil)
        case .app(let session): return (client, session)
        case .foreign: throw SyncError.accountChanged
        }
    }

    /// The client and the open account's session, for a request only that account may make.
    private func clientForApp() async throws -> (SupabaseClient, Session) {
        guard let client else { throw SyncError.notConfigured }
        switch await sessionOwner() {
        case .app(let session): return (client, session)
        case .none: throw SyncError.notSignedIn
        case .foreign: throw SyncError.accountChanged
        }
    }

    /// Whether `account` still has a session here: `.ended` when the SDK holds none (revoked,
    /// deleted elsewhere, refresh refused) or holds someone else's; `.unknown` when it couldn't
    /// tell (offline while refreshing).
    func sessionState(for account: Account) async -> AccountSessionState {
        guard let client else { return .unknown }
        guard let stored = client.auth.currentSession else { return .ended }
        guard Self.sameUser(stored.user.id.uuidString, account.id) else { return .ended }
        do {
            let session = try await client.auth.session
            return Self.sameUser(session.user.id.uuidString, account.id) ? .current : .ended
        } catch AuthError.sessionMissing {
            return .ended
        } catch {
            return client.auth.currentSession == nil ? .ended : .unknown
        }
    }

    /// Drops (on this device only) a stored session that isn't `accountID`'s: at launch, the
    /// keychain can hold a session from before a reinstall, or one whose sign-out never reached
    /// the SDK, while the app shows a guest or another account.
    func endSessionNotOwned(by accountID: String?) async {
        guard let client, let stored = client.auth.currentSession else { return }
        if let accountID, Self.sameUser(stored.user.id.uuidString, accountID) { return }
        try? await client.auth.signOut(scope: .local)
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
    /// Only the open account's session: a foreign one is never sent (the proxy call goes signed
    /// out instead, with nobody's token).
    func caller() async -> GoogleProxy.Caller? {
        guard case .app(let session) = await sessionOwner() else { return nil }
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

    /// The SDK drops the session on this device before it tells the server, so once this
    /// returns (or throws, offline) nothing goes out with the old token.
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
    ///
    /// The deletion goes through the `delete-account` server function (`supabase/functions`),
    /// which first revokes Kova's Sign in with Apple tokens when given a fresh Apple
    /// authorization code (Apple asks apps that offer deletion to do this; the signing key stays
    /// on the server), then runs `delete_my_account` as the caller. Until that function is
    /// deployed (404), `delete_my_account` is called directly: the data goes, the Apple grant
    /// stays until the person removes it in Settings.
    func deleteAccount(userID: String, appleAuthorizationCode: String?) async throws {
        guard let client else { throw SyncError.notConfigured }
        guard try await Self.isSession(of: userID, client) else { throw SyncError.accountChanged }
        do {
            try await client.functions.invoke(
                "delete-account",
                options: FunctionInvokeOptions(body: DeleteAccountRequest(appleAuthorizationCode: appleAuthorizationCode))
            )
        } catch FunctionsError.httpError(code: 404, _) {
            try await client.rpc("delete_my_account").execute()
        }
        if (try? await Self.isSession(of: userID, client)) == true { try? await client.auth.signOut(scope: .local) }
    }

    private static func isSession(of userID: String, _ client: SupabaseClient) async throws -> Bool {
        try await client.auth.session.user.id.uuidString.lowercased() == userID.lowercased()
    }

    // MARK: - Traffic reports

    /// Files a report against the signed-in account. Reports are per-user rows rather than an
    /// anonymous firehose so the table can be moderated later and a single device can't flood it.
    func postTrafficReport(kind: String, latitude: Double, longitude: Double) async throws {
        let (client, session) = try await clientForApp()
        let userID = session.user.id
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
        let (client, session) = try await clientForAnyCaller()
        func query(_ columns: String) async throws -> [TrafficReportRow] {
            try await client
                .from("traffic_reports")
                .select(columns)
                .gte("latitude", value: minLatitude)
                .lte("latitude", value: maxLatitude)
                .gte("longitude", value: minLongitude)
                .lte("longitude", value: maxLongitude)
                .gte("created_at", value: Formatters.iso8601.string(from: since))
                .limit(200)
                .execute()
                .value
        }
        // The reporter column comes back masked (Tower's `traffic_reports` view: zeros for
        // everyone but the caller), unmasked (a project without that view, where the app only
        // ever compares it), or not at all (a project that revoked the column): then no row is
        // marked as the caller's.
        let rows: [TrafficReportRow]
        do {
            rows = try await query("id,user_id,kind,latitude,longitude,created_at")
        } catch let error as PostgrestError where Self.isColumnRefused(error) {
            rows = try await query("id,kind,latitude,longitude,created_at")
        }
        let me = session?.user.id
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

    /// A select refused because a column isn't readable (permission denied, or no such column).
    nonisolated static func isColumnRefused(_ error: PostgrestError) -> Bool {
        error.code == "42501" || error.code == "42703"
    }

    // MARK: - Feedback

    /// Inserts a feedback row (and uploads its screenshot first, if any). Works signed out: the
    /// table and bucket allow anonymous inserts and nothing else, see `supabase/schema.sql`.
    /// A retry of a report whose insert already landed fails on the primary key, which counts as
    /// delivered.
    func sendFeedback(_ report: FeedbackReport) async throws {
        let (client, session) = try await clientForAnyCaller()
        let userID = session?.user.id.uuidString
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
        let (client, _) = try await clientForAnyCaller()
        return try await client.from("app_config").select("key,value").execute().data
    }

    /// Messages for everyone plus this user's own. Row-level security already hides anything
    /// withdrawn, scheduled for later, expired or addressed to someone else.
    func appMessagesData() async throws -> Data {
        let (client, _) = try await clientForAnyCaller()
        return try await client.from("app_messages").select("id,title,body,level,url,created_at").limit(20).execute().data
    }

    /// Tells Tower this user saw a message. Signed out there's nobody to attribute it to, so the
    /// local "seen" list is all there is.
    func markMessageRead(_ id: UUID) async throws {
        guard let app = try? await clientForApp() else { return }
        let (client, userID) = (app.0, app.1.user.id)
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
        guard client != nil else { return }
        let (client, _) = try await clientForAnyCaller()
        try await client.rpc("report_client", params: ClientReport(
            installID: installID.uuidString.lowercased(), platform: "ios", appVersion: version, build: build, osVersion: osVersion,
            channel: channel, configKeys: configKeys
        )).execute()
    }

    // MARK: - SyncBackend

    func pull(for account: Account) async throws -> SyncSnapshot {
        let client = try await clientForSync(account)
        func select(_ columns: String) async throws -> [PulledSyncRow] {
            try await client.from("sync_snapshots").select(columns).eq("user_id", value: account.id).limit(1).execute().value
        }
        let rows: [PulledSyncRow]
        do {
            rows = try await select("favorites,recents,updated_at,revision")
        } catch let error as PostgrestError where Self.isColumnRefused(error) {
            // A database without the `revision` counter yet (supabase/schema.sql): the write is
            // conditional on `updated_at` alone.
            rows = try await select("favorites,recents,updated_at")
        }
        guard let row = rows.first else { return .empty }
        return SyncSnapshot(favorites: row.favorites, recents: row.recents,
                            updatedAt: Formatters.iso8601FractionalSeconds.date(from: row.updatedAt) ?? Formatters.iso8601.date(from: row.updatedAt) ?? Date(),
                            revision: PulledRevision(updatedAt: Self.revision(row.updatedAt), counter: row.revision).encoded)
    }

    /// What a push must find on the server to replace it: the row's `revision` counter (bumped by
    /// the database on every write, so it can't repeat or be chosen by a client) and its
    /// `updated_at`. Carried in `SyncSnapshot.revision` as `<updated_at>#<counter>`, or the time
    /// alone from a database without the counter.
    struct PulledRevision: Equatable {
        let updatedAt: String
        let counter: Int64?

        var encoded: String { counter.map { "\(updatedAt)#\($0)" } ?? updatedAt }

        init(updatedAt: String, counter: Int64?) {
            self.updatedAt = updatedAt
            self.counter = counter
        }

        init(_ encoded: String) {
            let parts = encoded.split(separator: "#", maxSplits: 1).map(String.init)
            if parts.count == 2, let counter = Int64(parts[1]) {
                self.init(updatedAt: parts[0], counter: counter)
            } else {
                self.init(updatedAt: encoded, counter: nil)
            }
        }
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
        guard let revision = snapshot.revision, let replaced = revisionDate(PulledRevision(revision).updatedAt) else { return snapshot.updatedAt }
        return SyncCoordinator.writeTime(after: replaced, now: snapshot.updatedAt)
    }

    /// Whether the `updated_at` the server returned is the time this write sent (to the
    /// millisecond the app writes; a zone-less reply is UTC, as Postgres reads the write).
    static func isSameWrite(_ returned: String, _ sent: Date) -> Bool {
        guard let date = revisionDate(revision(returned)) ?? revisionDate(revision(returned) + "Z") else { return false }
        return abs(date.timeIntervalSince(sent)) < 0.0015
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

    /// The client, only while its session is `account`'s and that's the account the app has open.
    private func clientForSync(_ account: Account) async throws -> SupabaseClient {
        let (client, session) = try await clientForApp()
        guard Self.sameUser(session.user.id.uuidString, account.id) else { throw SyncError.accountChanged }
        return client
    }

    func push(_ snapshot: SyncSnapshot, for account: Account) async throws {
        let client = try await clientForSync(account)
        let time = Self.writeTime(for: snapshot)
        do {
            try await write(snapshot, at: time, for: account, client)
        } catch let error as PostgrestError where error.code == Self.futureTimeCode {
            // The clock here runs more than five minutes ahead of the database's. Once more at
            // the earliest time that still moves the revision on (just after the row pulled,
            // which the database wrote by its own clock); without a row to go by, or refused
            // again, the person is told to fix the clock.
            guard let revision = snapshot.revision, let replaced = Self.revisionDate(PulledRevision(revision).updatedAt),
                  replaced.addingTimeInterval(0.001) < time else { throw SyncError.clockAhead }
            do {
                try await write(snapshot, at: replaced.addingTimeInterval(0.001), for: account, client)
            } catch let error as PostgrestError where error.code == Self.futureTimeCode {
                throw SyncError.clockAhead
            }
        }
    }

    /// `sync_snapshots_newest_wins` (supabase/schema.sql, kova-web 20261205140000): an older
    /// write than the stored row is refused with 40001, a time over five minutes ahead of the
    /// database's clock with 23514.
    static let staleWriteCode = "40001"
    static let futureTimeCode = "23514"

    private func write(_ snapshot: SyncSnapshot, at time: Date, for account: Account, _ client: SupabaseClient) async throws {
        let row = SyncRow(userID: account.id, favorites: snapshot.favorites, recents: snapshot.recents, updatedAt: time)
        // A conditional write, so two devices syncing at once can't overwrite each other's
        // additions: only the row this device pulled is replaced. Lost the race: pull and
        // merge again (`SyncCoordinator`).
        //
        // As the web app does: the write counts only if the row came back holding exactly this
        // write's time. Zero rows (another device wrote first), a stale-write refusal from the
        // database's newest-wins trigger, or another time is a conflict, never an
        // acknowledgement.
        //
        // The condition is the row's `revision` counter where the database has one (it moves on
        // with every write, whoever makes it, so two writes can never share it the way two
        // times can), and its `updated_at` as well.
        let written: [SyncRowStamp]
        let pulled = snapshot.revision.map(PulledRevision.init)
        do {
            if let pulled {
                var update = try client
                    .from("sync_snapshots")
                    .update(row)
                    .eq("user_id", value: account.id)
                    .eq("updated_at", value: pulled.updatedAt)
                if let counter = pulled.counter { update = update.eq("revision", value: String(counter)) }
                written = try await update
                    .select(pulled.counter == nil ? "updated_at" : "updated_at,revision")
                    .execute()
                    .value
            } else {
                written = try await client.from("sync_snapshots").insert(row).select("updated_at").execute().value
            }
        } catch let error as PostgrestError where error.code == "23505" || error.code == Self.staleWriteCode {
            // 23505: another device made the row first. 40001: the stored copy is newer.
            throw SyncError.conflict
        }
        guard written.count == 1, Self.isSameWrite(written[0].updatedAt, time) else { throw SyncError.conflict }
        // Exactly one write landed on the row pulled: this one.
        if let counter = pulled?.counter, let now = written[0].revision, now != counter + 1 { throw SyncError.conflict }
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

/// What a sync write returned: the `updated_at` the row holds now.
private struct SyncRowStamp: Decodable {
    let updatedAt: String
    let revision: Int64?
    enum CodingKeys: String, CodingKey { case updatedAt = "updated_at", revision }
}

/// The `delete-account` server function's body.
private struct DeleteAccountRequest: Encodable, Sendable {
    let appleAuthorizationCode: String?
    /// Which app the code was issued to (the Mapbox and MapKit apps share the project).
    var appleClientId: String? = Bundle.main.bundleIdentifier
}

/// A pulled row, `updated_at` kept as the server's text (see `SupabaseBackend.revision`).
private struct PulledSyncRow: Decodable {
    let favorites: [FavoritePlace]
    let recents: [RecentSearch]
    let updatedAt: String
    /// nil on a database without the counter.
    let revision: Int64?

    enum CodingKeys: String, CodingKey {
        case favorites
        case recents
        case updatedAt = "updated_at"
        case revision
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
