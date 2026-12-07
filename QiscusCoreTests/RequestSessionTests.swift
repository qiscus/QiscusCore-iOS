//
//  RequestSessionTests.swift
//  QiscusCoreTests
//
//  A request carries the headers (user token) of the session it was made in, taken when the
//  public API is called, not when the Router builds it after the coordinator hop / the wait
//  for the first /config. A token refresh retry is sent with the new token.
//  The requests go through a URLProtocol stub (no network).
//

import XCTest
@testable import QiscusCore

/// Answers every Router request from `handler` and records the user token it carried.
/// A status of 0 fails the request with a timeout.
final class RouterStubProtocol: URLProtocol {
    struct Sent: Equatable {
        let path: String
        let token: String?
    }

    private static let lock = NSLock()
    private static var _sent = [Sent]()
    private static var _handler: ((URLRequest) -> (Int, String))?

    static var sent: [Sent] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }

    static func reset(handler: @escaping (URLRequest) -> (Int, String)) {
        lock.lock(); defer { lock.unlock() }
        _sent = []
        _handler = handler
    }

    override class func canInit(with request: URLRequest) -> Bool { return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }

    override func startLoading() {
        let token = request.value(forHTTPHeaderField: "QISCUS-SDK-TOKEN")
        RouterStubProtocol.lock.lock()
        RouterStubProtocol._sent.append(Sent(path: request.url?.path ?? "", token: token))
        let handler = RouterStubProtocol._handler
        RouterStubProtocol.lock.unlock()
        let (status, body) = handler?(request) ?? (200, "{\"results\":{}}")
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

class RequestSessionTests: XCTestCase {

    private static let removePath = "/remove_user_device_token"
    private static let refreshPath = "/refresh_user_token"
    private static let profilePath = "/my_profile"
    private var cores = [QiscusCore]()

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RouterStubProtocol.self]
        RouterSessionConfiguration.override = configuration
        RouterStubProtocol.reset { _ in (200, "{\"results\":{\"success\":true}}") }
    }

    override func tearDown() {
        // the stub stays installed: a late request of a test (sync after a refresh, offline
        // presence) must not reach the real server
        RouterStubProtocol.reset { _ in (200, "{\"results\":{}}") }
        for core in cores {
            core.config.clearConfig()
            UserDefaults.standard.removeObject(forKey: core.config.prefix)
        }
        cores = []
        super.tearDown()
    }

    /// A QiscusCore with a logged in user (no network setup: /config is loaded by the test).
    private func makeCore(userId: String = "user-a", token: String, refreshToken: String = "") -> QiscusCore {
        let core = QiscusCore()
        core.appID = "unit-test-\(UUID().uuidString)"
        core.config.appID = core.appID
        // the realtime layer is not under test here (stopQiscusCore would talk to it)
        core.enableRealtime = false
        var user = QAccount()
        user.id = userId
        user.token = token
        user.refreshToken = refreshToken
        core.config.user = user
        cores.append(core)
        return core
    }

    private func sent(_ path: String) -> [RouterStubProtocol.Sent] {
        return RouterStubProtocol.sent.filter { $0.path.hasSuffix(path) }
    }

    /// The widget's logout: removeDeviceToken() and right after it clearUser(). The removal is
    /// built after clearUser() cleared the token, and must still carry the old user's token.
    /// The removal is held for the first /config here, so it is always built after the clear
    /// (with /config loaded only the coordinator hop separates them: a race, not a test).
    func testRemoveDeviceTokenThenClearUserSendsTheOldToken() {
        let core = makeCore(token: "token-a")
        let answered = expectation(description: "removal answered")
        core.shared.removeDeviceToken(token: "device-1", onSuccess: { success in
            XCTAssertTrue(success)
            answered.fulfill()
        }, onError: { error in
            XCTFail("removal failed: \(error.message)")
            answered.fulfill()
        })
        let cleared = expectation(description: "cleared")
        core.clearUser { _ in cleared.fulfill() }
        wait(for: [cleared], timeout: 5)
        XCTAssertFalse(core.hasSetupUser())

        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(sent(RequestSessionTests.removePath).map { $0.token }, ["token-a"])
    }

    /// A request held for the first /config while another user logs in goes out with the
    /// token of the user it was made for, not the new user's.
    func testARequestHeldForTheConfigKeepsTheTokenOfItsCall() {
        let core = makeCore(token: "token-a")
        let answered = expectation(description: "removal answered")
        core.shared.removeDeviceToken(token: "device-1", onSuccess: { _ in
            answered.fulfill()
        }, onError: { error in
            XCTFail("removal failed: \(error.message)")
            answered.fulfill()
        })
        // another user logs in before the held request goes out
        var userB = QAccount()
        userB.id = "user-b"
        userB.token = "token-b"
        core.config.user = userB
        core.bumpSessionGeneration()

        XCTAssertTrue(sent(RequestSessionTests.removePath).isEmpty, "sent before the config was loaded")
        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(sent(RequestSessionTests.removePath).map { $0.token }, ["token-a"])
    }

    /// A request refused with 401 waits for the token refresh and is sent again with the NEW
    /// token, not with the one taken when it was made.
    func testARefreshRetryUsesTheNewToken() {
        let core = makeCore(token: "token-old", refreshToken: "refresh-1")
        core.enableRefreshToken = true
        core.enableAutoRefreshToken = true
        RouterStubProtocol.reset { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix(RequestSessionTests.refreshPath) {
                return (200, "{\"results\":{\"token\":\"token-new\",\"refresh_token\":\"refresh-2\",\"token_expires_at\":\"\"}}")
            }
            if request.value(forHTTPHeaderField: "QISCUS-SDK-TOKEN") == "token-old" {
                return (401, "{\"error\":{\"message\":\"unauthorized\"}}")
            }
            return (200, "{\"results\":{\"success\":true}}")
        }
        core.requestCoordinator.configDidLoad()
        let answered = expectation(description: "removal answered")
        core.shared.removeDeviceToken(token: "device-1", onSuccess: { success in
            XCTAssertTrue(success)
            answered.fulfill()
        }, onError: { error in
            XCTFail("removal failed: \(error.message)")
            answered.fulfill()
        })
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(sent(RequestSessionTests.removePath).map { $0.token }, ["token-old", "token-new"])
        XCTAssertEqual(sent(RequestSessionTests.refreshPath).count, 1)
        XCTAssertEqual(core.getUserData()?.token, "token-new")
    }

    /// The token was replaced (refresh) after the request took its headers: its 401 sends it
    /// again with the current token, without another refresh.
    func testA401WithAReplacedTokenIsSentAgainWithoutARefresh() {
        let core = makeCore(token: "token-1", refreshToken: "refresh-1")
        core.enableRefreshToken = true
        core.enableAutoRefreshToken = true
        let lock = NSLock()
        var countWhenResent: Int? = nil
        RouterStubProtocol.reset { request in
            if request.value(forHTTPHeaderField: "QISCUS-SDK-TOKEN") == "token-1" {
                return (401, "{\"error\":{\"message\":\"unauthorized\"}}")
            }
            // the 401 of the replaced token was not counted (a 2xx resets the count later)
            lock.lock(); countWhenResent = core.maxErrorCountInvalidToken; lock.unlock()
            return (200, "{\"results\":{\"success\":true}}")
        }
        let answered = expectation(description: "removal answered")
        core.shared.removeDeviceToken(token: "device-1", onSuccess: { _ in
            answered.fulfill()
        }, onError: { error in
            XCTFail("removal failed: \(error.message)")
            answered.fulfill()
        })
        // same session, new token (what a refresh does) while the request is held
        var user = core.getUserData()!
        user.token = "token-2"
        core.config.user = user
        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(sent(RequestSessionTests.removePath).map { $0.token }, ["token-1", "token-2"])
        XCTAssertTrue(sent(RequestSessionTests.refreshPath).isEmpty)
        lock.lock(); let count = countWhenResent; lock.unlock()
        XCTAssertEqual(count, 0)
    }

    /// A 401 of a request whose session ended (another user logged in meanwhile) is its
    /// answer: no refresh of the new user's token, no retry with the new user's headers.
    func testA401OfAnEndedSessionIsDeliveredAsIs() {
        let core = makeCore(token: "token-a", refreshToken: "refresh-a")
        core.enableRefreshToken = true
        core.enableAutoRefreshToken = true
        RouterStubProtocol.reset { request in
            if request.value(forHTTPHeaderField: "QISCUS-SDK-TOKEN") == "token-a" {
                return (401, "{\"error\":{\"message\":\"unauthorized\"}}")
            }
            return (200, "{\"results\":{\"success\":true}}")
        }
        let answered = expectation(description: "removal answered")
        core.shared.removeDeviceToken(token: "device-1", onSuccess: { _ in
            XCTFail("an ended session's request was sent again")
            answered.fulfill()
        }, onError: { _ in
            answered.fulfill()
        })
        var userB = QAccount()
        userB.id = "user-b"
        userB.token = "token-b"
        userB.refreshToken = "refresh-b"
        core.config.user = userB
        core.bumpSessionGeneration()
        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(sent(RequestSessionTests.removePath).map { $0.token }, ["token-a"])
        XCTAssertTrue(sent(RequestSessionTests.refreshPath).isEmpty)
        XCTAssertEqual(core.maxErrorCountInvalidToken, 0)
    }
    /// A request of a user whose session ended before it was sent is not sent (unless it
    /// finishes the logout, see the removal tests): here another user logged in, and the old
    /// code sent the profile read with the new user's token.
    func testARequestHeldForTheConfigIsNotSentAfterAnotherLogin() {
        let core = makeCore(token: "token-a")
        let profile = expectation(description: "profile answered")
        core.network.getProfile(onSuccess: { _ in
            XCTFail("a read of an ended session was sent")
            profile.fulfill()
        }, onError: { _ in
            profile.fulfill()
        })
        let update = expectation(description: "profile update answered")
        core.network.updateProfile(displayName: "A", onSuccess: { _ in
            XCTFail("a write of an ended session that does not finish a logout was sent")
            update.fulfill()
        }, onError: { _ in
            update.fulfill()
        })
        var userB = QAccount()
        userB.id = "user-b"
        userB.token = "token-b"
        core.config.user = userB
        core.bumpSessionGeneration()
        core.requestCoordinator.configDidLoad()
        wait(for: [profile, update], timeout: 5)

        XCTAssertTrue(sent(RequestSessionTests.profilePath).isEmpty)
    }

    /// A GET that timed out is retried only while its session lasts.
    func testATimedOutReadIsNotRetriedAfterTheSessionEnded() {
        let core = makeCore(token: "token-a")
        core.requestCoordinator.configDidLoad()
        RouterStubProtocol.reset { request in
            if (request.url?.path ?? "").hasSuffix(RequestSessionTests.profilePath) {
                // the user logs out before the retry (0.5 s after the timeout)
                core.bumpSessionGeneration()
                return (0, "")
            }
            return (200, "{\"results\":{}}")
        }
        let answered = expectation(description: "profile answered")
        core.network.getProfile(onSuccess: { _ in
            XCTFail("retried after the session ended")
            answered.fulfill()
        }, onError: { _ in
            answered.fulfill()
        })
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(sent(RequestSessionTests.profilePath).map { $0.token }, ["token-a"])
    }
    /// A message send held for /config whose user logged out is dropped (not kept pending to
    /// be resent later as the next user).
    func testAMessageOfAnEndedSessionIsDroppedNotKeptPending() {
        let core = makeCore(token: "token-a")
        let answered = expectation(description: "send answered")
        core.network.postComment(roomId: "1", message: "hi", uniqueTempId: "unit-\(UUID().uuidString)") { result, _, failure in
            XCTAssertNil(result)
            XCTAssertEqual(failure, .sessionEnded)
            answered.fulfill()
        }
        var userB = QAccount()
        userB.id = "user-b"
        userB.token = "token-b"
        core.config.user = userB
        core.bumpSessionGeneration()
        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)

        XCTAssertTrue(sent("/post_comment").isEmpty)
    }
    /// sendMessage of a user who logged out before the answer: the message is not saved into
    /// the next session (pending, it would be resent later as the next user).
    func testSendMessageOfALoggedOutUserIsNotKeptPending() {
        let core = makeCore(token: "token-a")
        let message = QMessage()
        message.type = "text"
        message.message = "hi"
        message.chatRoomId = "1"
        message.uniqueId = "ios_unit_\(UUID().uuidString)"
        let answered = expectation(description: "send answered")
        core.shared.sendMessage(message: message, onSuccess: { _ in
            XCTFail("sent after the session ended")
            answered.fulfill()
        }, onError: { _ in
            answered.fulfill()
        })
        var userB = QAccount()
        userB.id = "user-b"
        userB.token = "token-b"
        core.config.user = userB
        core.bumpSessionGeneration()
        core.requestCoordinator.configDidLoad()
        wait(for: [answered], timeout: 5)

        XCTAssertTrue(sent("/post_comment").isEmpty)
        XCTAssertNil(core.database.message.find(uniqueId: message.uniqueId))
    }

    /// A send waiting for a token refresh whose session ends meanwhile fails as "session
    /// ended" (dropped), not as a failed refresh (kept pending).
    func testASendWaitingForARefreshOfAnEndedSessionFailsAsSessionEnded() {
        let core = makeCore(token: "token-a", refreshToken: "refresh-a")
        core.enableRefreshToken = true
        core.enableAutoRefreshToken = true
        RouterStubProtocol.reset { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix(RequestSessionTests.refreshPath) {
                // another user logs in while the refresh runs: its answer is stale
                var userB = QAccount()
                userB.id = "user-b"
                userB.token = "token-b"
                core.config.user = userB
                core.bumpSessionGeneration()
                return (200, "{\"results\":{\"token\":\"token-a2\",\"refresh_token\":\"refresh-a2\",\"token_expires_at\":\"\"}}")
            }
            if request.value(forHTTPHeaderField: "QISCUS-SDK-TOKEN") == "token-a" {
                return (401, "{\"error\":{\"message\":\"unauthorized\"}}")
            }
            return (200, "{\"results\":{}}")
        }
        core.requestCoordinator.configDidLoad()
        let answered = expectation(description: "send answered")
        core.network.postComment(roomId: "1", message: "hi", uniqueTempId: "unit-\(UUID().uuidString)") { result, _, failure in
            XCTAssertNil(result)
            XCTAssertEqual(failure, .sessionEnded)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)

        XCTAssertEqual(sent("/post_comment").map { $0.token }, ["token-a"])
        XCTAssertEqual(core.getUserData()?.token, "token-b")
    }
}
