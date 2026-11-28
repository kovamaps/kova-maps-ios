import UIKit
import XCTest
@testable import Waypoint

final class GooglePhotoRetryTests: XCTestCase {
    private let url = URL(string: "https://places.googleapis.com/v1/places/x/photos/y/media")!

    private func response(_ status: Int) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private var png: Data {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }

    func testNoAnswerIsANetworkFailure() {
        guard case .networkFailure = GooglePhotoLoader.outcome(of: nil) else { return XCTFail("expected networkFailure") }
    }

    func testHTTPErrorsAreUnavailable() {
        for status in [400, 403, 404, 429, 500] {
            guard case .unavailable = GooglePhotoLoader.outcome(of: (png, response(status))) else {
                return XCTFail("HTTP \(status) should be unavailable")
            }
        }
    }

    func testBytesThatAreNotAnImageAreUnavailable() {
        guard case .unavailable = GooglePhotoLoader.outcome(of: (Data("<html>".utf8), response(200))) else {
            return XCTFail("expected unavailable")
        }
    }

    func testAnImageIsDecoded() {
        guard case .image(let image) = GooglePhotoLoader.outcome(of: (png, response(200))) else { return XCTFail("expected image") }
        XCTAssertGreaterThan(image.size.width, 0)
    }

    func testOnlyANetworkFailureWaitsForTheConnection() {
        XCTAssertTrue(GooglePhotoRetry.waitsForConnection(after: .networkFailure))
        XCTAssertFalse(GooglePhotoRetry.waitsForConnection(after: .unavailable))
        XCTAssertFalse(GooglePhotoRetry.waitsForConnection(after: .image(UIImage())))
    }

    func testRetriesOnlyWhenBackOnlineAfterAnOfflineFailure() {
        XCTAssertTrue(GooglePhotoRetry.retries(connected: true, failedOffline: true))
        XCTAssertFalse(GooglePhotoRetry.retries(connected: false, failedOffline: true))
        XCTAssertFalse(GooglePhotoRetry.retries(connected: true, failedOffline: false))
        XCTAssertFalse(GooglePhotoRetry.retries(connected: false, failedOffline: false))
    }
}
