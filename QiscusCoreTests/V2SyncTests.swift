//
//  V2SyncTests.swift
//  QiscusCoreTests
//
//  Unit tests (no network) of the V2 fixes ported to V3: refresh token request flow,
//  token expiry parsing, profile parsing and the endpoints added with them.
//

import XCTest
import SwiftyJSON
@testable import QiscusCore

class RefreshTokenModelTests: XCTestCase {

    func testLoginResponseCarriesTheRefreshTokenAndExpiry() {
        let json = JSON(parseJSON: """
        {"email":"user@example.com","token":"t1","refresh_token":"r1","token_expires_at":"2026-12-08T10:00:00Z"}
        """)
        let user = QAccount(json: json)
        XCTAssertEqual(user.id, "user@example.com")
        XCTAssertEqual(user.token, "t1")
        XCTAssertEqual(user.refreshToken, "r1")
        XCTAssertEqual(user.tokenExpiresAt, "2026-12-08T10:00:00Z")
    }

    /// my_profile / update profile answers have no token: the logged in user's tokens stay.
    func testProfileWithoutTokenKeepsTheCurrentTokens() {
        var current = QAccount()
        current.token = "t1"
        current.refreshToken = "r1"
        current.tokenExpiresAt = "2026-12-08T10:00:00Z"
        let profile = JSON(parseJSON: """
        {"user":{"email":"user@example.com","username":"New Name"}}
        """)
        let user = UserApiResponse.userWithoutToken(from: profile, current: current)
        XCTAssertEqual(user.name, "New Name")
        XCTAssertEqual(user.token, "t1")
        XCTAssertEqual(user.refreshToken, "r1")
        XCTAssertEqual(user.tokenExpiresAt, "2026-12-08T10:00:00Z")
    }

    func testTokenExpiryParsesTheIso8601Shapes() {
        let expected = Date(timeIntervalSince1970: 1_796_724_000) // 2026-12-08T10:00:00Z
        XCTAssertEqual(QiscusCore.parseTokenExpiry("2026-12-08T10:00:00Z"), expected)
        XCTAssertEqual(QiscusCore.parseTokenExpiry("2026-12-08T17:00:00+07:00"), expected)
        XCTAssertEqual(QiscusCore.parseTokenExpiry("2026-12-08T17:00:00+0700"), expected)
        XCTAssertEqual(QiscusCore.parseTokenExpiry("2026-12-08T10:00:00.000Z"), expected)
        XCTAssertNil(QiscusCore.parseTokenExpiry(""))
        XCTAssertNil(QiscusCore.parseTokenExpiry("not a date"))
    }

    func testRefreshTokenConfigDefaults() {
        let config = AppConfigModel(json: JSON(parseJSON: "{}"))
        XCTAssertTrue(config.autoRefreshToken)
        XCTAssertFalse(config.enableRefreshToken)
        let enabled = AppConfigModel(json: JSON(parseJSON: "{\"auto_refresh_token\":false,\"enable_refresh_token\":true}"))
        XCTAssertFalse(enabled.autoRefreshToken)
        XCTAssertTrue(enabled.enableRefreshToken)
    }
}

class RefreshTokenEndpointTests: XCTestCase {

    func testRefreshAndLogoutArePostsWithTheUser() {
        XCTAssertEqual(APIClient.refreshUserToken(userId: "u", refreshToken: "r").path, "/refresh_user_token")
        XCTAssertEqual(APIClient.refreshUserToken(userId: "u", refreshToken: "r").httpMethod, .post)
        XCTAssertEqual(APIClient.logout(userId: "u", token: "t").path, "/logout")
        XCTAssertEqual(APIClient.logout(userId: "u", token: "t").httpMethod, .post)
        guard case .requestParameters(let body, _, _) = APIClient.refreshUserToken(userId: "u", refreshToken: "r").task else {
            return XCTFail("expected requestParameters")
        }
        XCTAssertEqual(body?["user_id"] as? String, "u")
        XCTAssertEqual(body?["refresh_token"] as? String, "r")
    }

    func testRegisterDeviceTokenSendsBundleAndDeviceId() {
        guard case .requestParameters(let body, _, _) = APIClient.registerDeviceToken(token: "d", isDevelopment: true, bundleId: "com.example", deviceId: "uuid").task else {
            return XCTFail("expected requestParameters")
        }
        XCTAssertEqual(body?["device_token"] as? String, "d")
        XCTAssertEqual(body?["is_development"] as? Bool, true)
        XCTAssertEqual(body?["bundle_id"] as? String, "com.example")
        XCTAssertEqual(body?["device_id"] as? String, "uuid")
    }
}

class QiscusRequestCoordinatorTests: XCTestCase {

    func testRequestsWaitForTheConfigButTheConfigRequestDoesNot() {
        let core = QiscusCore()
        let coordinator = QiscusRequestCoordinator(qiscusCore: core)
        let config = expectation(description: "config runs right away")
        let waiting = expectation(description: "other requests wait for the config")
        let lock = NSLock()
        var configLoaded = false

        coordinator.submit(path: "/sync") {
            lock.lock(); let loaded = configLoaded; lock.unlock()
            XCTAssertTrue(loaded, "ran before the config was loaded")
            waiting.fulfill()
        }
        coordinator.submit(path: QiscusRequestCoordinator.configPath) {
            config.fulfill()
        }
        wait(for: [config], timeout: 2)

        lock.lock(); configLoaded = true; lock.unlock()
        coordinator.configDidLoad()
        wait(for: [waiting], timeout: 2)
    }

    func testRequestsAfterTheConfigRunRightAway() {
        let coordinator = QiscusRequestCoordinator(qiscusCore: QiscusCore())
        coordinator.configDidLoad()
        let ran = expectation(description: "runs")
        coordinator.submit(path: "/sync") { ran.fulfill() }
        wait(for: [ran], timeout: 2)
    }

    /// Without a logged in user (no refresh token) the refresh fails: every waiting request is
    /// completed with an error instead of hanging.
    func testAFailedRefreshCancelsEveryWaitingRequest() {
        let core = QiscusCore()
        let coordinator = QiscusRequestCoordinator(qiscusCore: core)
        let cancelled = expectation(description: "cancelled")
        cancelled.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            coordinator.waitForTokenRefresh(retry: {
                XCTFail("retried after a failed refresh")
            }, cancel: { error in
                XCTAssertEqual((error as NSError).code, 401)
                cancelled.fulfill()
            })
        }
        wait(for: [cancelled], timeout: 2)
    }
}

class SendRetryLimitTests: XCTestCase {

    /// A message that keeps getting server errors stops being resent after the limit,
    /// per message and per QiscusCore instance; a success resets it.
    func testTransientSendErrorsAreCountedPerMessage() {
        let core = QiscusCore()
        let other = QiscusCore()
        for i in 1..<QiscusCore.maxTransientSendErrors {
            XCTAssertEqual(core.registerTransientSendError(uniqueId: "a"), i)
        }
        XCTAssertEqual(core.registerTransientSendError(uniqueId: "a"), QiscusCore.maxTransientSendErrors)
        XCTAssertEqual(core.registerTransientSendError(uniqueId: "b"), 1)
        XCTAssertEqual(other.registerTransientSendError(uniqueId: "a"), 1)
        core.clearTransientSendErrors(uniqueId: "a")
        XCTAssertEqual(core.registerTransientSendError(uniqueId: "a"), 1)
    }

    func testSessionGenerationChangesOnEveryBump() {
        let core = QiscusCore()
        let start = core.sessionGeneration
        core.bumpSessionGeneration()
        XCTAssertEqual(core.sessionGeneration, start + 1)
    }

    func testTokenExpiredMessageMatchesTheServerText() {
        XCTAssertTrue(NetworkManager.isTokenExpiredMessage("Unauthorized. Token is expired"))
        XCTAssertTrue(NetworkManager.isTokenExpiredMessage("json: {error = {message = \"Unauthorized. Token is expired\"}}"))
        XCTAssertFalse(NetworkManager.isTokenExpiredMessage("Unauthorized"))
    }
}
