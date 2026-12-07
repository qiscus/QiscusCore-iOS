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

    /// Explicit send failure classification (decided by status code before the body is parsed).
    func testSendFailureClassification() {
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 500, data: nil))
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 502, data: "<html>Bad Gateway</html>".data(using: .utf8)))
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 503, data: Data()))
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 408, data: nil))
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 429, data: nil))
        let expired = "{\"status\":403,\"error\":{\"message\":\"Unauthorized. Token is expired\"}}".data(using: .utf8)
        XCTAssertTrue(NetworkManager.isTransientSendFailure(status: 403, data: expired))
        let forbidden = "{\"status\":403,\"error\":{\"message\":\"Unauthorized\"}}".data(using: .utf8)
        XCTAssertFalse(NetworkManager.isTransientSendFailure(status: 403, data: forbidden))
        XCTAssertFalse(NetworkManager.isTransientSendFailure(status: 400, data: nil))
        XCTAssertFalse(NetworkManager.isTransientSendFailure(status: 422, data: nil))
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

class QiscusSendTrackerTests: XCTestCase {

    func testAMessageInFlightIsNotResent() {
        let tracker = QiscusSendTracker()
        XCTAssertTrue(tracker.isDue("a", now: 0))
        tracker.begin("a")
        XCTAssertFalse(tracker.isDue("a", now: 0))
        XCTAssertTrue(tracker.isDue("b", now: 0))
        tracker.end("a", transientFailure: false, now: 0)
        XCTAssertTrue(tracker.isDue("a", now: 0))
    }

    func testTransientFailuresBackOffUpToFiveMinutes() {
        let tracker = QiscusSendTracker()
        tracker.begin("a")
        tracker.end("a", transientFailure: true, now: 100)
        XCTAssertFalse(tracker.isDue("a", now: 104))
        XCTAssertTrue(tracker.isDue("a", now: 105))
        tracker.begin("a")
        tracker.end("a", transientFailure: true, now: 200)
        XCTAssertFalse(tracker.isDue("a", now: 209))
        XCTAssertTrue(tracker.isDue("a", now: 210))
        XCTAssertEqual(QiscusSendTracker.backoff(failures: 1), 5)
        XCTAssertEqual(QiscusSendTracker.backoff(failures: 3), 20)
        XCTAssertEqual(QiscusSendTracker.backoff(failures: 50), 300)
        // a success forgets the backoff
        tracker.begin("a")
        tracker.end("a", transientFailure: false, now: 210)
        XCTAssertTrue(tracker.isDue("a", now: 210))
    }

    func testOverlappingSendsStayInFlightUntilTheLastEnds() {
        let tracker = QiscusSendTracker()
        tracker.begin("a")
        tracker.begin("a")
        tracker.end("a", transientFailure: false, now: 0)
        XCTAssertFalse(tracker.isDue("a", now: 0))
        tracker.end("a", transientFailure: false, now: 0)
        XCTAssertTrue(tracker.isDue("a", now: 0))
        tracker.begin("b")
        tracker.reset()
        XCTAssertTrue(tracker.isDue("b", now: 0))
    }
}

class StoredRealtimeConfigTests: XCTestCase {

    /// /config may fail at cold start: the transport this app id had last time is used meanwhile.
    func testTheLastRealtimeTransportOfTheAppIsUsedUntilConfigAnswers() {
        let core = QiscusCore()
        core.appID = "unit-test-\(UUID().uuidString)"
        defer {
            core.config.storedRealtimeTransport = nil
            core.config.storedRealtimeURL = nil
        }
        core.loadStoredRealtimeConfig()
        XCTAssertEqual(core.realtimeConfig.transport, .mqtt)
        XCTAssertFalse(core.realtimeConfig.fromServer)

        core.applyRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"phoenix\",\"realtime_url\":\"wss://realtime.qiscus.com\"}")))
        XCTAssertTrue(core.realtimeConfig.fromServer)

        // next launch, before /config answers
        let nextLaunch = QiscusCore()
        nextLaunch.appID = core.appID
        nextLaunch.loadStoredRealtimeConfig()
        XCTAssertEqual(nextLaunch.realtimeConfig.transport, .phoenix)
        XCTAssertEqual(nextLaunch.realtimeConfig.url, "wss://realtime.qiscus.com")
        XCTAssertFalse(nextLaunch.realtimeConfig.fromServer)

        // an unknown transport (sdk-api without its route table) is not remembered
        core.applyRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"unknown\"}")))
        nextLaunch.loadStoredRealtimeConfig()
        XCTAssertEqual(nextLaunch.realtimeConfig.transport, .phoenix)
    }
}

class LogRedactionTests: XCTestCase {

    func testCredentialEndpointsAreRedacted() {
        for path in ["login_or_register", "auth/verify_identity_token", "refresh_user_token", "logout"] {
            XCTAssertTrue(QiscusLogger.carriesCredentials(URL(string: "https://api.qiscus.com/api/v2/mobile/\(path)")), path)
        }
        XCTAssertFalse(QiscusLogger.carriesCredentials(URL(string: "https://api.qiscus.com/api/v2/mobile/sync")))
        XCTAssertFalse(QiscusLogger.carriesCredentials(nil))
    }
}

class UnauthorizedEventTests: XCTestCase {

    final class Recorder: QiscusCoreDelegate {
        var events = [QiscusRefreshTokenEvent]()
        func onRoomMessageReceived(_ room: QChatRoom, message: QMessage) {}
        func onRoomMessageUpdated(_ room: QChatRoom, message: QMessage) {}
        func onRoomMessageDeleted(room: QChatRoom, message: QMessage) {}
        func onRoomDidChangeComment(comment: QMessage, changeStatus status: QMessageStatus) {}
        func onRoomMessageDelivered(message: QMessage) {}
        func onRoomMessageRead(message: QMessage) {}
        func onRoom(update room: QChatRoom) {}
        func onRoom(deleted room: QChatRoom) {}
        func gotNew(room: QChatRoom) {}
        func onChatRoomCleared(roomId: String) {}
        func onRefreshToken(event: QiscusRefreshTokenEvent) { events.append(event) }
    }

    /// Router, refresh answer and loop guard may all detect it: the app hears it once per login.
    func testUnauthorizedIsSentOncePerSession() {
        let core = QiscusCore()
        let recorder = Recorder()
        core.delegate = recorder
        core.notifyUnauthorized()
        core.notifyUnauthorized()
        core.bumpSessionGeneration()
        core.notifyUnauthorized()
        let done = expectation(description: "main queue")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertEqual(recorder.events, [.isUnauthorized, .isUnauthorized])
    }

    /// An "unknown" realtime_transport on the first /config keeps the remembered transport.
    func testUnknownTransportKeepsTheRememberedOne() {
        let core = QiscusCore()
        core.appID = "unit-test-\(UUID().uuidString)"
        defer {
            core.config.storedRealtimeTransport = nil
            core.config.storedRealtimeURL = nil
        }
        core.applyRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"phoenix\",\"realtime_url\":\"wss://realtime.qiscus.com\"}")))
        core.loadStoredRealtimeConfig()
        XCTAssertFalse(core.applyFirstLoadRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"unknown\"}"))))
        XCTAssertEqual(core.realtimeConfig.transport, .phoenix)
        XCTAssertFalse(core.realtimeConfig.fromServer)
        XCTAssertTrue(core.applyFirstLoadRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"mqtt\"}"))))
        XCTAssertEqual(core.realtimeConfig.transport, .mqtt)
        XCTAssertTrue(core.realtimeConfig.fromServer)
    }
}
