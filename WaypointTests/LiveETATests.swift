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
        var id = UUID()
        var revokeIDs: [UUID] = []
        var pauseRevoke = false
        var release: CheckedContinuation<Void, Never>?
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
            if update.arrival == nil {
                revokeIDs.append(update.id)
                if pauseRevoke { await withCheckedContinuation { release = $0 } }
            } else {
                XCTAssertEqual(update.id, id)
            }
            updates.append(update.arrival)
            duringUpdate?()
            if offline { throw URLError(.notConnectedToInternet) }
            return accepted
        }

        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        func service(refreshCooldown: TimeInterval = 0) -> LiveETA {
            LiveETA(backend: self, defaults: defaults, refreshCooldown: refreshCooldown) { self.owner }
        }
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

    func testStalledRevokeDoesNotBlockNewLinkOrRevokeIt() async {
        let mock = Mock(), service = mock.service(), old = mock.id
        service.start { Date().addingTimeInterval(600) }
        await service.waitForRequests()
        mock.offline = true
        service.stop()
        await service.waitForRequests()
        XCTAssertTrue(service.stopping)
        mock.offline = false
        mock.pauseRevoke = true
        service.resume()
        for _ in 0..<100 where mock.release == nil { await Task.yield() }
        guard let release = mock.release else { return XCTFail("Expected a pending revoke") }
        mock.id = UUID()
        service.start { Date().addingTimeInterval(900) }
        for _ in 0..<100 where service.creating { await Task.yield() }
        XCTAssertEqual(service.link?.id, mock.id)
        release.resume()
        await service.waitForRequests()
        XCTAssertEqual(mock.revokeIDs, [old, old])
        XCTAssertEqual(service.link?.id, mock.id)
    }

    func testExpiryDuringCreationAndRefresh() async {
        for creating in [true, false] {
            let mock = Mock(), service = mock.service()
            var eta = Date().addingTimeInterval(600)
            if creating { mock.duringCreate = { eta.addTimeInterval(3600) } }
            service.start { eta }
            await service.waitForRequests()
            if !creating {
                mock.duringUpdate = { eta.addTimeInterval(3600) }
                service.resume()
                await service.waitForRequests()
            }
            XCTAssertTrue(service.expired)
            XCTAssertFalse(service.failed)
            XCTAssertFalse(service.sharing)
            XCTAssertEqual(mock.revokeIDs, [mock.id])
            service.stop()
            XCTAssertFalse(service.expired)
        }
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
            XCTAssertEqual(service.expired, !badToken)
            XCTAssertEqual(mock.updates, [nil])
        }
    }

    func testResumeInsideTheRefreshCooldownWaitsForTheMinuteTick() async {
        let mock = Mock(), service = mock.service(refreshCooldown: 10), eta = Date().addingTimeInterval(600)
        service.start { eta }
        await service.waitForRequests()
        service.finished(id: mock.id, sent: true)
        // Coming back from the share sheet lands well inside update_eta's ten-second window.
        service.resume()
        await service.waitForRequests()
        XCTAssertTrue(mock.updates.isEmpty)
        XCTAssertFalse(service.delayed)
        XCTAssertTrue(service.sharing)
        // A stop is never held back by the cooldown.
        service.stop()
        await service.waitForRequests()
        XCTAssertEqual(mock.updates, [nil])
    }

    func testSignOutWaitsOnlyBrieflyForAStalledRevoke() async {
        let mock = Mock(), service = mock.service()
        service.start { Date().addingTimeInterval(600) }
        await service.waitForRequests()
        mock.pauseRevoke = true
        let started = Date()
        await service.beforeSignOut(deadline: .milliseconds(200))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertFalse(service.sharing)
        XCTAssertTrue(service.stopping)
        XCTAssertEqual(mock.revokeIDs, [mock.id])
        mock.release?.resume()
        await service.waitForRequests()
        XCTAssertFalse(service.stopping)
    }
}
