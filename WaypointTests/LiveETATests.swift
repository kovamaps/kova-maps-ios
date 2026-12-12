import XCTest
@testable import Waypoint

@MainActor
final class LiveETATests: XCTestCase {
    func testSignedInRPCsAndExplicitNull() async throws {
        let seen = RequestLog()
        let owner = UUID(uuidString: SyncWritePathTests.u1)!
        let id = UUID()
        let token = String(repeating: "a", count: 64)
        StubbedURLProtocol.handler = { request in
            seen.append(request)
            if request.url?.lastPathComponent == "create_eta" {
                return (200, Data(#"{"id":"\#(id)","token":"\#(token)","expires_at":"2026-12-12T18:18:00+00:00"}"#.utf8))
            }
            return (200, Data("true".utf8))
        }
        defer { StubbedURLProtocol.handler = nil }
        let backend = SupabaseBackend(connection: SyncWritePathTests.connection(sessionFor: SyncWritePathTests.u1),
                                      appAccountID: { SyncWritePathTests.u1 })
        let arrival = Date(timeIntervalSince1970: 1_800_000_000)
        let result = try await backend.createETA(owner: owner, arrival: arrival)
        XCTAssertEqual(result.viewerURL?.absoluteString, "https://app.kovamaps.com/eta.html#\(token)")
        for date in [arrival, nil] {
            _ = try await backend.updateETA(owner: owner, update: .init(id: id, arrival: date))
        }
        do {
            _ = try await backend.createETA(owner: UUID(), arrival: arrival)
            XCTFail("Foreign owner")
        } catch {}
        XCTAssertEqual(seen.all.map { $0.url?.path }, ["/rest/v1/rpc/create_eta", "/rest/v1/rpc/update_eta", "/rest/v1/rpc/update_eta"])
        for (index, request) in seen.all.enumerated() {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
            XCTAssertNotNil(request.value(forHTTPHeaderField: "apikey"))
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.bodyData ?? Data()) as? [String: Any])
            XCTAssertEqual(Set(body.keys), index == 0 ? ["p_arrival"] : ["p_arrival", "p_id"])
            if index > 0 { XCTAssertEqual(body["p_id"] as? String, id.uuidString) }
            if index == 2 { XCTAssertTrue(body["p_arrival"] is NSNull) }
            else { XCTAssertEqual(body["p_arrival"] as? String, arrival.ISO8601Format()) }
        }
    }

    @MainActor final class Mock: ETABackend {
        let id = UUID()
        var owner: UUID? = UUID()
        var token = String(repeating: "b", count: 64)
        var offline = false
        var creates = 0
        var updates: [Date?] = []
        var duringCreate: (() -> Void)?
        var duringUpdate: (() -> Void)?
        var accepted = true

        func createETA(owner: UUID, arrival: Date) async throws -> ETACreation {
            creates += 1
            duringCreate?()
            if offline { throw URLError(.timedOut) }
            return .init(id: id, token: token, expires_at: arrival.addingTimeInterval(3600))
        }

        func updateETA(owner: UUID, update: ETAUpdate) async throws -> Bool {
            XCTAssertEqual(owner, self.owner)
            XCTAssertEqual(update.id, id)
            updates.append(update.arrival)
            duringUpdate?()
            if offline { throw URLError(.notConnectedToInternet) }
            return accepted
        }

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        func service() -> LiveETA { LiveETA(backend: self, defaults: defaults) { self.owner } }
    }

    func testCancelDuringCreationOrInSheet() async {
        for duringCreation in [true, false] {
            let mock = Mock(), service = mock.service()
            if duringCreation { mock.duringCreate = { [weak service] in service?.stop() } }
            service.start { Date().addingTimeInterval(900) }
            await service.waitForRequests()
            if !duringCreation {
                XCTAssertNotNil(service.link)
                service.finished(id: mock.id, sent: false)
                await service.waitForRequests()
            }
            XCTAssertNil(service.link)
            XCTAssertFalse(service.sharing)
            XCTAssertEqual(mock.updates, [nil])
        }
    }

    func testUnchangedRefreshAndStopDuringUpdateAreSerialized() async {
        let mock = Mock(), service = mock.service(), eta = Date().addingTimeInterval(600)
        service.start { eta }
        await service.waitForRequests()
        service.finished(id: mock.id, sent: true)
        mock.offline = true
        service.resume()
        await service.waitForRequests()
        XCTAssertTrue(service.delayed)
        mock.offline = false
        mock.duringUpdate = { [weak service] in service?.stop() }
        service.resume()
        service.resume()
        await service.waitForRequests()
        XCTAssertEqual(mock.updates, [eta, eta, nil])
        XCTAssertFalse(service.sharing)
    }

    func testAccountSwitchDuringCreationOrRefreshDefersStopUntilOwnerReturns() async {
        for creating in [true, false] {
            let mock = Mock(), service = mock.service(), original = mock.owner
            let eta = Date().addingTimeInterval(600)
            if creating { mock.duringCreate = { [weak mock] in mock?.owner = UUID() } }
            service.start { eta }
            await service.waitForRequests()
            if !creating {
                service.finished(id: mock.id, sent: true)
                mock.duringUpdate = { [weak mock] in mock?.owner = UUID() }
                service.resume()
                await service.waitForRequests()
                mock.duringUpdate = nil
            }
            XCTAssertFalse(service.sharing)
            XCTAssertNil(service.link)
            XCTAssertEqual(mock.updates, creating ? [] : [eta])
            mock.owner = original
            service.resume()
            await service.waitForRequests()
            XCTAssertEqual(mock.updates, creating ? [nil] : [eta, nil])
            XCTAssertFalse(service.stopping)
        }
    }

    func testOfflineStopSurvivesRelaunchOnlyForOwner() async {
        let mock = Mock(), service = mock.service(), original = mock.owner
        service.start { Date().addingTimeInterval(900) }
        await service.waitForRequests()
        mock.offline = true
        await service.beforeSignOut()
        XCTAssertTrue(service.stopping)
        let data = mock.defaults.data(forKey: "liveETA.pendingStops") ?? Data()
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(mock.token))
        mock.owner = UUID()
        let relaunched = mock.service()
        relaunched.resume()
        await relaunched.waitForRequests()
        XCTAssertEqual(mock.updates, [nil])
        mock.owner = original
        mock.offline = false
        mock.accepted = false
        relaunched.resume()
        await relaunched.waitForRequests()
        XCTAssertEqual(mock.updates, [nil, nil])
        XCTAssertFalse(relaunched.stopping)
    }

    func testUnavailableAndInvalidWindowsNeverRetryCreate() async {
        let mock = Mock(), service = mock.service()
        mock.offline = true
        for offset in [-1.0, 43201, 900] {
            service.start { Date().addingTimeInterval(offset) }
            await service.waitForRequests()
            XCTAssertTrue(service.failed)
            XCTAssertNil(service.link)
        }
        service.resume()
        XCTAssertEqual(mock.creates, 1)
        XCTAssertTrue(mock.updates.isEmpty)
    }

    func testMalformedTokenOrOutgrownWindowRevokes() async {
        for badToken in [true, false] {
            let mock = Mock(), service = mock.service()
            if badToken { mock.token = String(repeating: "A", count: 64) }
            var eta = Date().addingTimeInterval(600)
            service.start { eta }
            await service.waitForRequests()
            eta = Date().addingTimeInterval(7200)
            service.resume()
            await service.waitForRequests()
            XCTAssertNil(service.link)
            XCTAssertEqual(mock.updates, [nil])
        }
    }
}
