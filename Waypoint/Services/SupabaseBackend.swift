import CryptoKit
import Foundation
import os
import Security
import Supabase
import UIKit

/// Talks to Supabase: Auth for turning an Apple identity token into a session, and the
/// `sync_snapshots` table (see `supabase/schema.sql`) for the actual data.
///
/// This is the one file in the app that knows a concrete backend exists. `SyncCoordinator` depends
/// on it directly for auth, since exchanging an Apple token for a session is inherently
/// Supabase-shaped plumbing, but treats it as a `SyncBackend` for pull/push — so swapping backends
/// later means replacing this file and the auth call site, not the coordinator.
final class SupabaseBackend: AccountBackend, Sendable {
    static let shared = SupabaseBackend()
    // Probe once per backend lifetime. A relaunch discovers newly deployed columns.
    private let missingReporterCount = OSAllocatedUnfairLock(initialState: false)

    /// The SDK client (for Auth: signing in, the stored session, refreshing it) and what the
    /// app's own requests are built from. `nil` until `SUPABASE_URL`/`SUPABASE_ANON_KEY` in
    /// `Secrets.xcconfig` hold real values — see `Secrets.xcconfig.example`.
    struct Connection: Sendable {
        let client: SupabaseClient
        let projectURL: URL
        /// Where the SDK keeps its session (the keychain in the app, behind
        /// `OwnedSessionStorage`), so a session that isn't the open account's can be dropped
        /// without a network call made with its token.
        let authStorage: any AuthLocalStorage
        /// The same store as the SDK can't filter it: what's really there.
        let rawStorage: any AuthLocalStorage
        let transport: URLSession

        init(client: SupabaseClient, projectURL: URL, authStorage: any AuthLocalStorage,
             rawStorage: (any AuthLocalStorage)? = nil, transport: URLSession) {
            self.client = client
            self.projectURL = projectURL
            self.authStorage = authStorage
            self.rawStorage = rawStorage ?? authStorage
            self.transport = transport
        }

        /// The SDK's storage key for this project's session (`sb-<ref>-auth-token`).
        var sessionKey: String {
            "sb-\(projectURL.host(percentEncoded: false)?.split(separator: ".").first ?? "")-auth-token"
        }
    }

    private let connection: Connection?
    private var client: SupabaseClient? { connection?.client }

    /// The account the app has open (`AccountStore`'s saved one), read on any thread. The SDK
    /// keeps its session in the keychain, which outlives the app's own record (a reinstall, a
    /// sign-out that never reached the SDK): a session that isn't this account's is never used.
    private let appAccountID: @Sendable () -> String?
    /// Whether the keychain can be read (false before the first unlock after a restart, when
    /// the session reads as missing though it's there).
    private let protectedDataAvailable: @Sendable () async -> Bool
    /// Tests: runs after a request was authorized and before it's sent.
    private let afterAuthorization: (@Sendable () -> Void)?

    var isConfigured: Bool { connection != nil }

    private init() {
        let openAccount: @Sendable () -> String? = { AccountStore.persistedAccount(in: UserDefaults.standard)?.id }
        appAccountID = openAccount
        protectedDataAvailable = { await MainActor.run { UIApplication.shared.isProtectedDataAvailable } }
        afterAuthorization = nil
        guard let url = Self.configuredProjectURL, let anonKey = Self.configuredAnonKey else {
            connection = nil
            return
        }
        // The SDK's own default storage (same keychain service and key), behind a filter that
        // shows it only a session it may use.
        let storage = OwnedSessionStorage(inner: SessionKeychainStorage(), owner: openAccount)
        connection = Self.makeConnection(url: url, anonKey: anonKey, storage: storage, transport: .shared)
    }

    /// The app's connection, with the production auth options (the SDK's defaults: it refreshes
    /// on its own, and its client listens for auth changes from the moment it's made).
    /// `storage` is in place before the client exists, so the SDK's first read already can't
    /// see a session that isn't the open account's: nothing refreshes it, at launch or ever.
    static func makeConnection(url: URL, anonKey: String, storage: OwnedSessionStorage, transport: URLSession) -> Connection {
        Connection(
            client: SupabaseClient(supabaseURL: url, supabaseKey: anonKey,
                                   options: SupabaseClientOptions(auth: .init(storage: storage), global: .init(session: transport))),
            projectURL: url, authStorage: storage, rawStorage: storage.inner, transport: transport
        )
    }

    /// A backend on a given connection (tests: a stubbed session and transport, and the account
    /// the app is meant to have open).
    init(connection: Connection?, appAccountID: @escaping @Sendable () -> String?,
         protectedDataAvailable: @escaping @Sendable () async -> Bool = { true },
         afterAuthorization: (@Sendable () -> Void)? = nil) {
        self.connection = connection
        self.appAccountID = appAccountID
        self.protectedDataAvailable = protectedDataAvailable
        self.afterAuthorization = afterAuthorization
    }

    // MARK: - Whose session

    /// The SDK's session, as it relates to the account the app has open.
    enum SessionOwner {
        /// No session: requests go with the public key only.
        case none
        /// The open account's own session.
        case app(Session)
        /// The open account's session, expired, and the refresh couldn't reach the server
        /// (offline): requests fail with that error instead of going signed out.
        case unavailable(Session, any Error)
        /// A session for someone the app doesn't have open (left in the keychain by an earlier
        /// install or a sign-out that never reached the SDK, or one a sign-in is still finishing).
        case foreign
    }

    static func sameUser(_ a: String, _ b: String) -> Bool { a.lowercased() == b.lowercased() }

    /// Read from the stored session first, so a foreign one is never refreshed (which would
    /// itself be a request made as that user).
    func sessionOwner() async -> SessionOwner {
        guard let client, let stored = client.auth.currentSession else { return .none }
        guard let expected = appAccountID(), Self.sameUser(stored.user.id.uuidString, expected) else { return .foreign }
        do {
            let session = try await client.auth.session
            return Self.sameUser(session.user.id.uuidString, expected) ? .app(session) : .foreign
        } catch {
            // The server refused the refresh and the SDK dropped the session: signed out.
            // Otherwise it's still there, unrefreshed.
            guard let still = client.auth.currentSession, Self.sameUser(still.user.id.uuidString, expected) else { return .none }
            return .unavailable(still, error)
        }
    }

    /// One request's own clients, built with a fixed `Authorization`: the validated session's
    /// token, or the public key for nobody. The SDK's shared clients read the session again when
    /// each request is sent, so a sign-in finishing in between would put the incoming account's
    /// token on a request authorized for someone else; these can't change.
    struct Bound: Sendable {
        let rest: PostgrestClient
        let functions: FunctionsClient
        let storage: SupabaseStorageClient
        /// The account the requests go as; nil: nobody (the public key).
        let userID: UUID?
        let token: String?
        /// `AccountSession.generation` when it was authorized.
        let generation: Int

        /// Before each further stage (an upload then an insert, a retry, a fallback): still the
        /// same account on the phone.
        func checkCurrent() throws {
            guard AccountSession.generation == generation else { throw SyncError.accountChanged }
        }
    }

    private func bind(_ connection: Connection, session: Session?) -> Bound {
        var headers = connection.client.headers.filter { $0.key.lowercased() != "authorization" }
        let anonKey = headers.first { $0.key.lowercased() == "apikey" }?.value ?? ""
        var functionsHeaders = headers
        if let session {
            headers["Authorization"] = "Bearer \(session.accessToken)"
            functionsHeaders = headers
        } else {
            headers["Authorization"] = "Bearer \(anonKey)"
            // A new-format publishable key isn't a JWT; Functions takes it as `apikey` only.
            if !(anonKey.hasPrefix("sb_publishable_") || anonKey.hasPrefix("sb_secret_")) { functionsHeaders = headers }
        }
        let transport = connection.transport
        let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await transport.data(for: $0) }
        let base = connection.projectURL
        let bound = Bound(
            rest: PostgrestClient(url: base.appendingPathComponent("rest/v1"), headers: headers, fetch: fetch),
            functions: FunctionsClient(url: base.appendingPathComponent("functions/v1"), headers: functionsHeaders, fetch: fetch),
            storage: SupabaseStorageClient(configuration: StorageClientConfiguration(
                url: base.appendingPathComponent("storage/v1"), headers: headers,
                session: StorageHTTPSession(fetch: fetch, upload: { try await transport.upload(for: $0, from: $1) }))),
            userID: session?.user.id,
            token: session?.accessToken,
            generation: AccountSession.generation
        )
        afterAuthorization?()
        return bound
    }

    /// For a request that may go signed in or signed out: the open account's session, or the
    /// public key. Refused while a foreign session is stored, and while the open account's
    /// session can't be refreshed (offline: it fails as the network error it is).
    private func forAnyCaller() async throws -> Bound {
        guard let connection else { throw SyncError.notConfigured }
        let generation = AccountSession.generation
        let owner = await sessionOwner()
        guard AccountSession.generation == generation else { throw SyncError.accountChanged }
        switch owner {
        case .none: return bind(connection, session: nil)
        case .app(let session): return bind(connection, session: session)
        case .unavailable(_, let error): throw error
        case .foreign: throw SyncError.accountChanged
        }
    }

    /// Nobody's: the public key, whatever the SDK holds.
    private func anonymous() throws -> Bound {
        guard let connection else { throw SyncError.notConfigured }
        return bind(connection, session: nil)
    }

    /// For a request only the open account may make.
    private func forApp() async throws -> Bound {
        guard let connection else { throw SyncError.notConfigured }
        let generation = AccountSession.generation
        let owner = await sessionOwner()
        guard AccountSession.generation == generation else { throw SyncError.accountChanged }
        switch owner {
        case .app(let session): return bind(connection, session: session)
        case .none: throw SyncError.notSignedIn
        case .unavailable(_, let error): throw error
        case .foreign: throw SyncError.accountChanged
        }
    }

    /// Whether `account` still has a session here: `.ended` when the SDK holds none (revoked,
    /// deleted elsewhere, refresh refused) or holds someone else's; `.unknown` when it couldn't
    /// tell (offline while refreshing, or the keychain locked before the first unlock).
    func sessionState(for account: Account) async -> AccountSessionState {
        guard let connection else { return .unknown }
        let client = connection.client
        guard let stored = client.auth.currentSession else {
            return await missingSessionState(connection)
        }
        guard Self.sameUser(stored.user.id.uuidString, account.id) else { return .ended }
        do {
            let session = try await client.auth.session
            return Self.sameUser(session.user.id.uuidString, account.id) ? .current : .ended
        } catch {
            guard client.auth.currentSession == nil else { return .unknown }
            return await missingSessionState(connection)
        }
    }

    private func missingSessionState(_ connection: Connection) async -> AccountSessionState {
        guard await protectedDataAvailable() else { return .unknown }
        do {
            // The SDK's synchronous session accessor can report nil when its storage throws.
            for key in [connection.sessionKey, Self.legacySessionKey] {
                _ = try connection.rawStorage.retrieve(key: key)
            }
            return .ended
        } catch {
            return .unknown
        }
    }

    /// Drops (on this device only) a stored session that isn't `accountID`'s: at launch, the
    /// keychain can hold a session from before a reinstall, or one whose sign-out never reached
    /// the SDK, while the app shows a guest or another account. Removed from storage directly:
    /// the SDK's sign-out would send its token to the server one last time.
    @discardableResult
    func endSessionNotOwned(by accountID: String?) async -> Bool {
        guard let connection else { return true }
        // Key by key: the open account's session under one key stays even when the other holds
        // someone else's. One that can't be read as a session can't be shown to be the
        // account's: it goes. A keychain that can't be read at all is unresolved, not empty.
        return Self.removeStoredSessions(connection) { user in
            guard let accountID, let user else { return true }
            return !Self.sameUser(user, accountID)
        }
    }

    /// The SDK's pre-2.0 key, which it would otherwise move back on its next read.
    static let legacySessionKey = "supabase.session"

    /// Removes, key by key, each stored session whose user (nil: not a readable session)
    /// `shouldRemove` picks. Read from what's really stored, including one `OwnedSessionStorage`
    /// hides. False when it couldn't be settled: a key that couldn't be read (the keychain
    /// locked, or failing), a removal that failed, or a session that changed between the read
    /// and the removal (a sign-in storing its own), which is left alone.
    @discardableResult
    private static func removeStoredSessions(_ connection: Connection, where shouldRemove: (String?) -> Bool) -> Bool {
        var settled = true
        for key in [connection.sessionKey, legacySessionKey] {
            let data: Data?
            do {
                data = try connection.rawStorage.retrieve(key: key)
            } catch {
                settled = false
                continue
            }
            guard let data, shouldRemove(OwnedSessionStorage.userID(in: data)) else { continue }
            if !removeIfUnchanged(connection, key: key, expected: data) { settled = false }
        }
        return settled
    }

    /// Removes `key` only if it still holds exactly `expected`. Behind `OwnedSessionStorage`
    /// (the app) the compare and the removal are one step against the SDK's own writes;
    /// otherwise it's read again right before removing.
    private static func removeIfUnchanged(_ connection: Connection, key: String, expected: Data) -> Bool {
        if let owned = connection.authStorage as? OwnedSessionStorage {
            return owned.removeIfUnchanged(key: key, expected: expected)
        }
        do {
            guard let stored = try connection.rawStorage.retrieve(key: key) else { return true }
            guard stored == expected else { return false }
            try connection.authStorage.remove(key: key)
            return true
        } catch {
            return false
        }
    }

    /// The project URL from the build settings, or nil when unset or a placeholder.
    static var configuredProjectURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String).flatMap(projectURL(from:))
    }

    /// The public anon key from the build settings, or nil when unset, a placeholder, or a
    /// secret key. Every plain REST call the app makes with the public key reads it here, so a
    /// placeholder or a secret is refused in one place rather than six.
    static let configuredAnonKey: String? = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String
        if let raw, isSecretKey(raw.trimmingCharacters(in: .whitespaces)) {
            // A server key shipped in the app would hand anyone with the binary full database
            // access. The release check refuses it at build time; this is the runtime backstop.
            Logger.supabase.fault("SUPABASE_ANON_KEY is a secret key; Supabase stays off")
            assertionFailure("SUPABASE_ANON_KEY must be the public key, never a secret key")
        }
        return anonKey(from: raw)
    }()

    /// The usable public key from a raw build setting: nil when unset, a placeholder, or a
    /// secret (`sb_secret_…` or a `service_role` JWT).
    static func anonKey(from raw: String?) -> String? {
        guard let key = raw?.trimmingCharacters(in: .whitespaces),
              !key.isEmpty, !key.contains("$"), !key.hasPrefix("YOUR_"), !isSecretKey(key) else { return nil }
        return key
    }

    /// A key that must never ship in the app: a new-format secret key, or a legacy JWT whose
    /// role is `service_role`.
    static func isSecretKey(_ key: String) -> Bool {
        if key.hasPrefix("sb_secret_") { return true }
        let parts = key.split(separator: ".")
        guard parts.count == 3 else { return false }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return claims["role"] as? String == "service_role"
    }

    /// Signs a plain REST request with the public key. A new-format `sb_publishable_…` key is
    /// not a JWT: PostgREST takes it as `apikey` alone, and sending it as a bearer token too
    /// is refused as a malformed JWT by gateways that check. A legacy anon JWT goes both ways.
    static func applyPublicKey(_ key: String, to request: inout URLRequest) {
        request.setValue(key, forHTTPHeaderField: "apikey")
        if key.hasPrefix("sb_publishable_") {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
    }

    /// `rest/v1/<path>` on the configured project, with no trailing-slash doubling.
    static func restURL(_ path: String, base: URL) -> URL? {
        URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/rest/v1/" + path)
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
    ///
    /// Offline with an expired token, that token is still sent (the proxy refuses it as expired,
    /// which `GoogleProxy` handles), so the call isn't made signed out under the person's nose.
    func caller() async -> GoogleProxy.Caller? {
        switch await sessionOwner() {
        case .app(let session), .unavailable(let session, _):
            return GoogleProxy.Caller(token: session.accessToken, userID: session.user.id.uuidString.lowercased())
        case .none, .foreign:
            return nil
        }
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
        if self === Self.shared { await LiveETA.shared.beforeSignOut() }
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
        guard let connection else { throw SyncError.notConfigured }
        // Bound to `userID`'s own token for both stages: neither the function nor the fallback
        // can run as an account that signed in meanwhile.
        let bound = try await forApp()
        guard let id = bound.userID, Self.sameUser(id.uuidString, userID) else { throw SyncError.accountChanged }
        do {
            try await bound.functions.invoke(
                "delete-account",
                options: FunctionInvokeOptions(body: DeleteAccountRequest(appleAuthorizationCode: appleAuthorizationCode))
            )
        } catch FunctionsError.httpError(code: 404, _) {
            try bound.checkCurrent()
            try await bound.rest.rpc("delete_my_account").execute()
        } catch FunctionsError.httpError(code: 400, let data) where Self.asksForAppleConfirmation(data) {
            throw SyncError.appleConfirmationNeeded
        }
        // The account is gone on the server; its session goes from this device, from storage
        // (no request with its token): only that account's, key by key.
        Self.removeStoredSessions(connection) { user in user.map { Self.sameUser($0, userID) } ?? false }
    }

    /// Read from Auth with the account's own token rather than the stored session, so an Apple
    /// identity linked since this device signed in counts too.
    func hasLinkedAppleIdentity(userID: String) async throws -> Bool {
        guard let connection else { throw SyncError.notConfigured }
        let bound = try await forApp()
        guard let id = bound.userID, Self.sameUser(id.uuidString, userID), let token = bound.token else {
            throw SyncError.accountChanged
        }
        var request = URLRequest(url: connection.projectURL.appendingPathComponent("auth/v1/user"))
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let apiKey = connection.client.headers.first(where: { $0.key.lowercased() == "apikey" })?.value {
            request.setValue(apiKey, forHTTPHeaderField: "apikey")
        }
        let (data, response) = try await connection.transport.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try bound.checkCurrent()
        return try Self.linksApple(userJSON: data)
    }

    /// Whether Auth's user (`GET /auth/v1/user`) has an Apple identity, the same test
    /// `delete-account` makes (`identities[].provider`), or lists Apple among its providers.
    static func linksApple(userJSON: Data) throws -> Bool {
        let user = try JSONDecoder().decode(AuthUserProviders.self, from: userJSON)
        return (user.identities ?? []).contains { $0.provider == "apple" }
            || (user.appMetadata?.providers ?? []).contains("apple")
    }

    /// `delete-account`'s 400 for an account with a linked Apple identity and no Apple code.
    static func asksForAppleConfirmation(_ body: Data) -> Bool {
        struct Refusal: Decodable { let error: String? }
        let message = (try? JSONDecoder().decode(Refusal.self, from: body))?.error ?? ""
        return message.localizedCaseInsensitiveContains("Confirm with Apple")
    }

    // MARK: - Traffic reports

    /// Files a report against the signed-in account. Reports are per-user rows rather than an
    /// anonymous firehose so the table can be moderated later and a single device can't flood it.
    func postTrafficReport(kind: String, latitude: Double, longitude: Double) async throws {
        let bound = try await forApp()
        guard let userID = bound.userID else { throw SyncError.notSignedIn }
        // The id and the time are the server's (an INSERT trigger sets them); `user_id` is sent
        // only because the table's insert policy still checks it before the hardening migration.
        try await bound.rest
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
    ) async throws -> [(id: UUID, kind: String, latitude: Double, longitude: Double, createdAt: Date, isMine: Bool, reporterCount: Int?)] {
        let bound = try await forAnyCaller()
        func query(_ columns: String) async throws -> [TrafficReportRow] {
            try bound.checkCurrent()
            return try await bound.rest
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
            let columns = "id,user_id,kind,latitude,longitude,created_at"
            if missingReporterCount.withLock({ $0 }) {
                rows = try await query(columns)
            } else {
                do {
                    rows = try await query(columns + ",reporter_count")
                } catch let error as PostgrestError where Self.isColumnRefused(error) {
                    if error.message.contains("user_id") { throw error }
                    missingReporterCount.withLock { $0 = true }
                    rows = try await query(columns)
                }
            }
        } catch let error as PostgrestError where Self.isColumnRefused(error) {
            rows = try await query("id,kind,latitude,longitude,created_at")
        }
        let me = bound.userID
        return rows.map { row in
            (row.id, row.kind, row.latitude, row.longitude, row.createdAt, Self.isMine(reporter: row.userID, me: me), row.reporterCount)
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
    ///
    /// A report written by an account (`FeedbackReport.accountID`) goes as that account, only
    /// while it is the one open: otherwise it throws `accountChanged` and nothing is sent, never
    /// anonymously and never as whoever is signed in now. A report written signed out goes as
    /// nobody. One whose writer wasn't recorded (queued by an earlier build) is never sent.
    func sendFeedback(_ report: FeedbackReport) async throws {
        guard report.writerRecorded == true else { throw SyncError.accountChanged }
        let bound: Bound
        if let writer = report.accountID {
            guard let open = appAccountID(), Self.sameUser(writer, open) else { throw SyncError.accountChanged }
            bound = try await forApp()
            guard let id = bound.userID, Self.sameUser(id.uuidString, writer) else { throw SyncError.accountChanged }
        } else {
            bound = try anonymous()
        }
        let userID = bound.userID?.uuidString
        let proof = userID == nil ? report.screenshotProof.map(Self.screenshotProofHeader) : nil
        var screenshotPath: String?
        if let screenshot = report.screenshot, userID != nil || proof != nil {
            let path = Self.screenshotPath(for: report.id)
            let metadata: [String: AnyJSON]? = proof.map { ["kova_feedback_proof": .string(Self.screenshotProofDigest($0))] }
            do {
                try await bound.storage.from("feedback-screenshots")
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
        // Signed in, the insert must still be that account's (the upload was).
        if bound.userID != nil { try bound.checkCurrent() }
        do {
            let insert = try bound.rest.from("feedback")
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
        let bound = try await forAnyCaller()
        return try await bound.rest.from("app_config").select("key,value").execute().data
    }

    /// Messages for everyone plus this user's own. Row-level security already hides anything
    /// withdrawn, scheduled for later, expired or addressed to someone else.
    func appMessagesData() async throws -> Data {
        let bound = try await forAnyCaller()
        return try await bound.rest.from("app_messages").select("id,title,body,level,url,created_at").limit(20).execute().data
    }

    /// Tells Tower this user saw a message. Signed out there's nobody to attribute it to, so the
    /// local "seen" list is all there is.
    func markMessageRead(_ id: UUID) async throws {
        guard let bound = try? await forApp(), let userID = bound.userID else { return }
        do {
            try await bound.rest.from("app_message_reads")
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
        let bound = try await forAnyCaller()
        try await bound.rest.rpc("report_client", params: ClientReport(
            installID: installID.uuidString.lowercased(), platform: "ios", appVersion: version, build: build, osVersion: osVersion,
            channel: channel, configKeys: configKeys
        )).execute()
    }

    /// `report_client` plus the hour it happens in (`report_client_hour`): everything
    /// `reportClient` sends, and the phone's offset from UTC in minutes east (New York in
    /// winter: -300), so Tower can count the hours an install is in use.
    ///
    /// Throws `ClientCheckInError.hourlyRPCMissing` when the database doesn't have the
    /// function yet (PostgREST `PGRST202`), so the caller can fall back to `reportClient`.
    func reportClientHour(installID: UUID, version: String, build: String?, osVersion: String, utcOffsetMinutes: Int,
                          channel: String = ClientCheckIn.channel, configKeys: [String] = ClientCheckIn.configKeys) async throws {
        guard client != nil else { throw SyncError.notConfigured }
        let bound = try await forAnyCaller()
        do {
            try await bound.rest.rpc("report_client_hour", params: ClientHourReport(
                report: ClientReport(
                    installID: installID.uuidString.lowercased(), platform: "ios", appVersion: version, build: build, osVersion: osVersion,
                    channel: channel, configKeys: configKeys
                ),
                utcOffsetMinutes: utcOffsetMinutes
            )).execute()
        } catch let error as PostgrestError where error.code == "PGRST202" {
            throw ClientCheckInError.hourlyRPCMissing
        }
    }

    // MARK: - SyncBackend

    func pull(for account: Account) async throws -> SyncSnapshot {
        let bound = try await bound(forSync: account)
        let rows: [PulledSyncRow]
        do {
            rows = try await bound.rest.from("sync_snapshots").select("favorites,recents,updated_at,version")
                .eq("user_id", value: account.id).limit(1).execute().value
        } catch let error as PostgrestError where Self.isColumnRefused(error) {
            // A database without the `version` counter (supabase/schema.sql, kova-web
            // 20261205140000). A write conditional on the time alone can't promise one writer
            // per version, so nothing is written.
            throw SyncError.serverOutdated
        }
        guard let row = rows.first else { return .empty }
        return SyncSnapshot(favorites: row.favorites, recents: row.recents,
                            updatedAt: Formatters.iso8601FractionalSeconds.date(from: row.updatedAt) ?? Formatters.iso8601.date(from: row.updatedAt) ?? Date(),
                            revision: PulledRevision(updatedAt: Self.revision(row.updatedAt), counter: row.version).encoded)
    }

    /// What a push must find on the server to replace it: the row's `version` (issued by the
    /// database: 1 on insert, +1 on every changing write, so it can't repeat or be chosen by a
    /// client) and its `updated_at`. Carried in `SyncSnapshot.revision` as
    /// `<updated_at>#<version>`.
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

    /// Requests bound to `account`'s own token, only while that's the account the app has open.
    private func bound(forSync account: Account) async throws -> Bound {
        let bound = try await forApp()
        guard let id = bound.userID, Self.sameUser(id.uuidString, account.id) else { throw SyncError.accountChanged }
        return bound
    }

    @discardableResult
    func push(_ snapshot: SyncSnapshot, for account: Account) async throws -> SyncPushReceipt {
        let bound = try await bound(forSync: account)
        let time = Self.writeTime(for: snapshot)
        do {
            return try await write(snapshot, at: time, for: account, bound)
        } catch let error as PostgrestError where Self.isClockRefusal(error) {
            // The clock here runs more than five minutes ahead of the database's. Once more,
            // stamped by the database's clock (the refusal's `server_time=` detail), never at or
            // before the row pulled; refused again, the change stays pending and the person is
            // told to fix the clock.
            guard let retry = Self.retryTime(after: error, replacing: snapshot), retry < time else { throw SyncError.clockAhead }
            do {
                try bound.checkCurrent()
                return try await write(snapshot, at: retry, for: account, bound)
            } catch let error as PostgrestError where Self.isClockRefusal(error) {
                throw SyncError.clockAhead
            }
        }
    }

    private static func isClockRefusal(_ error: PostgrestError) -> Bool {
        error.code == futureTimeCode && error.details.flatMap(serverTime) != nil
    }

    /// Use the database's clock, while still advancing past the revision being replaced.
    static func retryTime(after error: PostgrestError, replacing snapshot: SyncSnapshot) -> Date? {
        guard let server = error.details.flatMap(serverTime) else { return nil }
        let afterPulled = snapshot.revision.flatMap { revisionDate(PulledRevision($0).updatedAt) }?.addingTimeInterval(0.001)
        return max(server, afterPulled ?? server)
    }

    /// `server_time=<ISO time>` from the newest-wins trigger's 23514 DETAIL.
    static func serverTime(_ details: String) -> Date? {
        guard let match = details.firstMatch(of: /server_time=(\S+)/) else { return nil }
        let text = String(match.1)
        return Formatters.iso8601FractionalSeconds.date(from: text) ?? Formatters.iso8601.date(from: text)
    }

    /// `sync_snapshots_newest_wins` (supabase/schema.sql, kova-web 20261205140000): an older
    /// write than the stored row, or a different one at the same time, is refused with 40001; a
    /// time over five minutes ahead of the database's clock with 23514 (`server_time=` detail).
    static let staleWriteCode = "40001"
    static let futureTimeCode = "23514"

    private func write(_ snapshot: SyncSnapshot, at time: Date, for account: Account, _ bound: Bound) async throws -> SyncPushReceipt {
        let row = SyncRow(userID: account.id, favorites: snapshot.favorites, recents: snapshot.recents, updatedAt: time)
        // A conditional write, so two devices syncing at once can't overwrite each other's
        // additions: only the row this device pulled is replaced. Lost the race: pull and
        // merge again (`SyncCoordinator`).
        //
        // The write counts only if exactly one row came back, one version on from the row pulled
        // (so no other write landed on it), holding this write: its time, or, where a server
        // clamp stamped an earlier time (Tower 0027's `sync_snapshots_touch`, while it's
        // installed), exactly the content sent. Zero rows (another device wrote first), a
        // stale-write refusal from the database's newest-wins trigger, another version, or
        // another time with other content is a conflict, never an acknowledgement.
        //
        // The condition is the row's `version` (the database moves it on with every changing
        // write, whoever makes it, so two writes can never share it the way two times can), and
        // its `updated_at` as well.
        let written: [SyncRowStamp]
        let pulled = snapshot.revision.map(PulledRevision.init)
        do {
            if let pulled {
                guard let counter = pulled.counter else { throw SyncError.serverOutdated }
                written = try await bound.rest
                    .from("sync_snapshots")
                    .update(row)
                    .eq("user_id", value: account.id)
                    .eq("updated_at", value: pulled.updatedAt)
                    .eq("version", value: String(counter))
                    .select(Self.writtenColumns)
                    .execute()
                    .value
            } else {
                written = try await bound.rest.from("sync_snapshots").insert(row).select(Self.writtenColumns).execute().value
            }
        } catch let error as PostgrestError where error.code == "23505" || error.code == Self.staleWriteCode {
            // 23505: another device made the row first. 40001: the stored copy is newer.
            throw SyncError.conflict
        } catch let error as PostgrestError where Self.isColumnRefused(error) {
            // No `version` column: PostgREST refuses the select and the write rolls back.
            throw SyncError.serverOutdated
        }
        // Exactly one write landed on the row pulled: this one. (Its content or time differs
        // from the pulled row's, so the database moved the version on.)
        let expected = pulled?.counter.map { $0 + 1 } ?? 1
        guard written.count == 1, written[0].version == expected else { throw SyncError.conflict }
        var stamp = written[0]
        if !Self.isSameWrite(stamp.updatedAt, time) {
            // Stamped with another time: this write only if the row holds what was sent. Read
            // back when the reply didn't carry the content.
            if stamp.favorites == nil || stamp.recents == nil {
                try bound.checkCurrent()
                let rows: [SyncRowStamp] = try await bound.rest.from("sync_snapshots").select(Self.writtenColumns)
                    .eq("user_id", value: account.id).limit(1).execute().value
                guard let reread = rows.first, reread.version == expected else { throw SyncError.conflict }
                stamp = reread
            }
            guard let favorites = stamp.favorites, let recents = stamp.recents,
                  try Self.holdsWhatWasSent(SyncContent(favorites: favorites, recents: recents), snapshot, bound.rest.configuration)
            else { throw SyncError.conflict }
        }
        let updatedAt = Self.revisionDate(Self.revision(stamp.updatedAt))
            ?? Self.revisionDate(Self.revision(stamp.updatedAt) + "Z") ?? time
        return SyncPushReceipt(updatedAt: updatedAt,
                               revision: PulledRevision(updatedAt: Self.revision(stamp.updatedAt), counter: stamp.version).encoded)
    }

    /// What a sync write reads back: its stamp, and the content to recognise it by.
    static let writtenColumns = "updated_at,version,favorites,recents"

    /// Whether `stored` is what `snapshot` sent, compared after the same trip through the
    /// client's encoder and decoder (the dates in recents come back at the precision sent).
    static func holdsWhatWasSent(_ stored: SyncContent, _ snapshot: SyncSnapshot,
                                 _ configuration: PostgrestClient.Configuration) throws -> Bool {
        let sent = SyncContent(favorites: snapshot.favorites, recents: snapshot.recents)
        let roundTripped = try configuration.decoder.decode(SyncContent.self, from: configuration.encoder.encode(sent))
        return stored == roundTripped
    }
}

/// The places part of a sync row.
struct SyncContent: Codable, Equatable {
    let favorites: [FavoritePlace]
    let recents: [RecentSearch]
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

/// `report_client_hour`'s body: `report_client`'s, plus the offset.
private struct ClientHourReport: Encodable, Sendable {
    let report: ClientReport
    let utcOffsetMinutes: Int

    enum CodingKeys: String, CodingKey { case utcOffsetMinutes = "utc_offset_minutes" }

    func encode(to encoder: any Encoder) throws {
        try report.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(utcOffsetMinutes, forKey: .utcOffsetMinutes)
    }
}

/// A report as read back. `userID` is the caller's own id on their reports and the zero UUID on
/// everyone else's; it is only ever compared, never shown or kept.
private struct TrafficReportRow: Decodable {
    let reporterCount: Int?
    let id: UUID
    let userID: String?
    let kind: String
    let latitude: Double
    let longitude: Double
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case userID = "user_id"
        case reporterCount = "reporter_count"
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

/// What a sync write returned: the `updated_at` and `version` the row holds now, and its content
/// when the reply carries it.
private struct SyncRowStamp: Decodable {
    let updatedAt: String
    let version: Int64?
    let favorites: [FavoritePlace]?
    let recents: [RecentSearch]?
    enum CodingKeys: String, CodingKey { case updatedAt = "updated_at", version, favorites, recents }
}

/// The part of Auth's user that says which providers are linked.
private struct AuthUserProviders: Decodable {
    struct Identity: Decodable { let provider: String }
    struct AppMetadata: Decodable { let providers: [String]? }
    let identities: [Identity]?
    let appMetadata: AppMetadata?
    enum CodingKeys: String, CodingKey { case identities, appMetadata = "app_metadata" }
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
    let version: Int64?

    enum CodingKeys: String, CodingKey {
        case favorites
        case recents
        case updatedAt = "updated_at"
        case version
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

/// Reads and deletes the SDK's existing Keychain items using their OSStatus. Supabase Swift
/// 2.55.6 wraps the status in an internal error type, so its public API cannot distinguish a
/// missing item from a locked Keychain. Continue using the SDK for writes and accessibility.
struct SessionKeychainStorage: AuthLocalStorage {
    private let service: String
    private let writer: KeychainLocalStorage

    init(service: String = "supabase.gotrue.swift") {
        self.service = service
        writer = KeychainLocalStorage(service: service)
    }

    func store(key: String, value: Data) throws {
        try writer.store(key: key, value: value)
    }

    func retrieve(key: String) throws -> Data? {
        var query = itemQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        return try Self.readResult(status: status, value: value)
    }

    static func readResult(status: OSStatus, value: CFTypeRef?) throws -> Data? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard let data = value as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecDecode)) }
        return data
    }

    func remove(key: String) throws {
        let status = SecItemDelete(itemQuery(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func itemQuery(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }
}

/// The SDK's session storage, showing the SDK only a session it may use: the one belonging to
/// the account the app has open (`AccountStore`'s saved one), or one written by this run of the
/// app (a sign-in, or the SDK refreshing a session it could see). Anything else in the keychain
/// (left by an earlier install, or by a sign-out that never reached the SDK) reads as no
/// session, so the SDK never refreshes it or sends its token, not even in the moments after
/// launch before `SupabaseBackend.endSessionNotOwned` removes it.
///
/// Hidden, never deleted here: before the first unlock after a restart the app's saved account
/// can read as nobody, and deleting then would sign the real owner out.
final class OwnedSessionStorage: AuthLocalStorage, Sendable {
    let inner: any AuthLocalStorage
    private let owner: @Sendable () -> String?
    /// Keys this run of the app stored a session under.
    private let written = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Serializes writes and removals, so `removeIfUnchanged` can't remove a session the SDK
    /// stored after it was checked.
    private let mutation = NSLock()

    init(inner: any AuthLocalStorage, owner: @escaping @Sendable () -> String?) {
        self.inner = inner
        self.owner = owner
    }

    func store(key: String, value: Data) throws {
        try mutation.withLock {
            try inner.store(key: key, value: value)
            written.withLock { _ = $0.insert(key) }
        }
    }

    func retrieve(key: String) throws -> Data? {
        guard let data = try inner.retrieve(key: key) else { return nil }
        // Not a session (the sign-in's code verifier, for one): passed through.
        guard let user = Self.userID(in: data) else { return data }
        if written.withLock({ $0.contains(key) }) { return data }
        guard let owner = owner(), SupabaseBackend.sameUser(user, owner) else { return nil }
        return data
    }

    func remove(key: String) throws {
        try mutation.withLock {
            try inner.remove(key: key)
            written.withLock { _ = $0.remove(key) }
        }
    }

    /// Removes `key` only if it still holds `expected`, as one step against `store`. False if
    /// it changed (or couldn't be read or removed).
    func removeIfUnchanged(key: String, expected: Data) -> Bool {
        mutation.withLock {
            do {
                guard let data = try inner.retrieve(key: key) else {
                    written.withLock { _ = $0.remove(key) }
                    return true
                }
                guard data == expected else { return false }
                try inner.remove(key: key)
            } catch {
                return false
            }
            written.withLock { _ = $0.remove(key) }
            return true
        }
    }

    /// The user a stored session belongs to: the SDK's `Session` (`user.id`), or its pre-2.0
    /// wrapper (`session.user.id`).
    static func userID(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let user = (object["user"] as? [String: Any]) ?? ((object["session"] as? [String: Any])?["user"] as? [String: Any])
        return user?["id"] as? String
    }
}

extension SupabaseBackend: ETABackend {
    private func etaClient(owner: UUID) async throws -> PostgrestClient {
        let bound = try await forApp()
        try bound.checkCurrent()
        guard bound.userID == owner else { throw SyncError.accountChanged }
        return bound.rest
    }

    func createETA(owner: UUID, arrival: Date) async throws -> ETACreation {
        let client = try await etaClient(owner: owner)
        return try await client.rpc("create_eta", params: ["p_arrival": arrival.ISO8601Format()]).execute().value
    }

    func updateETA(owner: UUID, update: ETAUpdate) async throws -> Bool {
        let client = try await etaClient(owner: owner)
        return try await client.rpc("update_eta", params: update).execute().value
    }
}
