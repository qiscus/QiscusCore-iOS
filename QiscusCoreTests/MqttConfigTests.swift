//
//  MqttConfigTests.swift
//  QiscusCoreTests
//
//  mqtt_config in the three server modes (Halodoc MQTT per-user login, sdk-api 16 Dec 2026):
//  "old" sends the shared login only, "both" adds realtime_id, "new" sends realtime_id and the
//  user's own login. Plus the rule that forgets a per-user login (and only that one).
//

import XCTest
import SwiftyJSON
@testable import QiscusCore

class MqttConfigTests: XCTestCase {

    private func model(_ results: String) -> MQTTModel {
        return UserApiResponse.getMQTTData(from: JSON(parseJSON: results))
    }

    override func tearDown() {
        QiscusCore.defaultUserMqtt = ""
        QiscusCore.defaultPassMqtt = ""
        QiscusCore.defaultRealtimeIdMqtt = ""
        QiscusCore.mqttLoginToken = ""
        super.tearDown()
    }

    func testOldModeHasNoRealtimeId() {
        let m = model("{\"url\":\"ssl://mqtt.example.com:1885\",\"username\":\"shared\",\"password\":\"p1\"}")
        XCTAssertEqual(m.usernameMQTT, "shared")
        XCTAssertEqual(m.passwordMQTT, "p1")
        XCTAssertEqual(m.realtimeId, "")
    }

    func testBothAndNewModesCarryRealtimeId() {
        let both = model("{\"username\":\"shared\",\"password\":\"p1\",\"realtime_id\":\"0b6f1c2e-7d4a-4c1e-9a55-2f0e8d1b3c77\"}")
        XCTAssertEqual(both.usernameMQTT, "shared")
        XCTAssertEqual(both.realtimeId, "0b6f1c2e-7d4a-4c1e-9a55-2f0e8d1b3c77")

        let fresh = model("{\"url\":\"ssl://mqtt.example.com:1885\",\"realtime_id\":\"rt-42\",\"username\":\"user-login\",\"password\":\"user-secret\"}")
        XCTAssertEqual(fresh.usernameMQTT, "user-login")
        XCTAssertEqual(fresh.passwordMQTT, "user-secret")
        XCTAssertEqual(fresh.realtimeId, "rt-42")
    }

    func testNullOrWrongTypedRealtimeIdIsIgnored() {
        XCTAssertEqual(model("{\"realtime_id\":null}").realtimeId, "")
        XCTAssertEqual(model("{\"realtime_id\":{\"a\":1}}").realtimeId, "")
        XCTAssertEqual(model("{\"realtime_id\":\"  \"}").realtimeId, "")
    }

    func testClearForgetsOnlyAPerUserLogin() {
        // mode "old" (or a login the app set itself): kept
        QiscusCore.defaultUserMqtt = "shared"
        QiscusCore.defaultPassMqtt = "p1"
        XCTAssertFalse(QiscusCore.clearPerUserMqttLogin())
        XCTAssertEqual(QiscusCore.defaultUserMqtt, "shared")
        XCTAssertEqual(QiscusCore.defaultPassMqtt, "p1")

        // per-user login: forgotten, so the next connect asks mqtt_config again
        QiscusCore.defaultUserMqtt = "user-login"
        QiscusCore.defaultPassMqtt = "user-secret"
        QiscusCore.defaultRealtimeIdMqtt = "rt-42"
        QiscusCore.mqttLoginToken = "token-1"
        XCTAssertTrue(QiscusCore.clearPerUserMqttLogin())
        XCTAssertEqual(QiscusCore.defaultUserMqtt, "")
        XCTAssertEqual(QiscusCore.defaultPassMqtt, "")
        XCTAssertEqual(QiscusCore.defaultRealtimeIdMqtt, "")
        XCTAssertEqual(QiscusCore.mqttLoginToken, "")
    }

    // MARK: - RealtimeManagerRules (user topic id, new login, refused login)

    func testUserTopicIdUsesRealtimeIdElseToken() {
        XCTAssertEqual(RealtimeManagerRules.userTopicId(realtimeId: "rt-42", token: "tok"), "rt-42")
        XCTAssertEqual(RealtimeManagerRules.userTopicId(realtimeId: "", token: "tok"), "tok")
    }

    func testNewTokenOnPerUserLoginNeedsNewLogin() {
        XCTAssertTrue(RealtimeManagerRules.needsNewMQTTLogin(connectionRealtimeId: "rt-1", connectionLoginToken: "tok-1", token: "tok-2"))
        XCTAssertFalse(RealtimeManagerRules.needsNewMQTTLogin(connectionRealtimeId: "rt-1", connectionLoginToken: "tok-1", token: "tok-1"))
    }

    func testSharedLoginNeverNeedsNewLoginOnTokenChange() {
        // mode "old" / a login the app set: no realtime_id, the login is not tied to the token
        XCTAssertFalse(RealtimeManagerRules.needsNewMQTTLogin(connectionRealtimeId: "", connectionLoginToken: "", token: "tok-2"))
    }

    func testRefusedLoginBeforeConnected() {
        let remoteClose = NSError(domain: "MGCDAsyncSocketErrorDomain", code: 7)
        let remoteCloseOldFork = NSError(domain: "GCDAsyncSocketErrorDomain", code: 7)
        let timeout = NSError(domain: "MGCDAsyncSocketErrorDomain", code: 3)
        let unreachable = NSError(domain: NSPOSIXErrorDomain, code: 61)
        // local close on a refused CONNACK (plain tcp)
        XCTAssertTrue(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: nil, failedConnects: 1))
        // over TLS the broker's close can arrive first
        XCTAssertTrue(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: remoteClose, failedConnects: 1))
        XCTAssertTrue(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: remoteCloseOldFork, failedConnects: 1))
        // one network failure keeps the login, the second in a row with the same login does not
        XCTAssertFalse(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: timeout, failedConnects: 1))
        XCTAssertFalse(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: unreachable, failedConnects: 1))
        XCTAssertTrue(RealtimeManagerRules.mqttLoginRefused(neverConnected: true, error: timeout, failedConnects: 2))
        // a drop after connected is never a refused login
        XCTAssertFalse(RealtimeManagerRules.mqttLoginRefused(neverConnected: false, error: nil, failedConnects: 0))
        XCTAssertFalse(RealtimeManagerRules.mqttLoginRefused(neverConnected: false, error: remoteClose, failedConnects: 0))
    }

    func testMqttConfigResponseIsNeverLogged() {
        XCTAssertTrue(RealtimeAPI.isCredentialURL(URL(string: "https://api.qiscus.com/api/v2/mobile/mqtt_config")))
        XCTAssertTrue(RealtimeAPI.isCredentialURL(URL(string: "https://api.qiscus.com/api/v2/mobile/realtime_token")))
        XCTAssertFalse(RealtimeAPI.isCredentialURL(URL(string: "https://api.qiscus.com/api/v2/mobile/user_rooms")))
        XCTAssertFalse(RealtimeAPI.isCredentialURL(nil))
    }

    func testMqttConfigAnswerForAnotherTokenIsDropped() {
        XCTAssertTrue(RealtimeManagerRules.mqttConfigAnswerIsCurrent(stopped: false, currentToken: "tok-a", requestToken: "tok-a"))
        // logout then login of user B before A's answer landed
        XCTAssertFalse(RealtimeManagerRules.mqttConfigAnswerIsCurrent(stopped: false, currentToken: "tok-b", requestToken: "tok-a"))
        // logged out / realtime stopped
        XCTAssertFalse(RealtimeManagerRules.mqttConfigAnswerIsCurrent(stopped: false, currentToken: nil, requestToken: "tok-a"))
        XCTAssertFalse(RealtimeManagerRules.mqttConfigAnswerIsCurrent(stopped: true, currentToken: "tok-a", requestToken: "tok-a"))
    }

    func testDroppedAnswerAsksAgainOnlyForTheSameUser() {
        // token refreshed meanwhile: ask again with the new token
        XCTAssertTrue(RealtimeManagerRules.askMqttConfigAgain(currentEmail: "a@x", currentToken: "tok-a2", requestEmail: "a@x", requestToken: "tok-a1", loginStored: false))
        // a newer answer already stored a login
        XCTAssertFalse(RealtimeManagerRules.askMqttConfigAgain(currentEmail: "a@x", currentToken: "tok-a2", requestEmail: "a@x", requestToken: "tok-a1", loginStored: true))
        // another user: its own connect() asks
        XCTAssertFalse(RealtimeManagerRules.askMqttConfigAgain(currentEmail: "b@x", currentToken: "tok-b", requestEmail: "a@x", requestToken: "tok-a1", loginStored: false))
        // logged out
        XCTAssertFalse(RealtimeManagerRules.askMqttConfigAgain(currentEmail: nil, currentToken: nil, requestEmail: "a@x", requestToken: "tok-a1", loginStored: false))
    }
}
