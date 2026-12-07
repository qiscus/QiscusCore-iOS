//
//  RealtimeTransportTests.swift
//  QiscusCoreTests
//
//  Unit tests for the realtime transport switching rules (mqtt | both | phoenix).
//  No network, no connection: config parsing, token response parsing, endpoint
//  definitions and the pure transport selector.
//

import XCTest
import SwiftyJSON
import QiscusRealtime
@testable import QiscusCore

// MARK: - /config parsing

class RealtimeConfigParsingTests: XCTestCase {

    private func config(_ json: String) -> AppConfigModel {
        return AppConfigModel(json: JSON(parseJSON: json))
    }

    func testMissingFieldsDefaultToMqttAndEmptyUrl() {
        let model = config("{}")
        XCTAssertEqual(model.realtimeTransport, .mqtt)
        XCTAssertEqual(model.realtimeURL, "")
    }

    func testAcceptedTransportValues() {
        XCTAssertEqual(config("{\"realtime_transport\":\"mqtt\"}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":\"both\"}").realtimeTransport, .both)
        XCTAssertEqual(config("{\"realtime_transport\":\"phoenix\"}").realtimeTransport, .phoenix)
    }

    func testTransportIsTrimmedAndLowercased() {
        XCTAssertEqual(config("{\"realtime_transport\":\"  Phoenix \"}").realtimeTransport, .phoenix)
        XCTAssertEqual(config("{\"realtime_transport\":\"BOTH\"}").realtimeTransport, .both)
    }

    func testUnknownTransportFallsBackToMqtt() {
        XCTAssertEqual(config("{\"realtime_transport\":\"websocket\"}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":\"\"}").realtimeTransport, .mqtt)
    }

    func testNonStringTransportFallsBackToMqtt() {
        XCTAssertEqual(config("{\"realtime_transport\":1}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":true}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":null}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":[\"phoenix\"]}").realtimeTransport, .mqtt)
        XCTAssertEqual(config("{\"realtime_transport\":{\"mode\":\"phoenix\"}}").realtimeTransport, .mqtt)
    }

    func testOnlyWssUrlWithHostIsKept() {
        XCTAssertEqual(config("{\"realtime_url\":\"wss://realtime.qiscus.com/socket/websocket\"}").realtimeURL,
                       "wss://realtime.qiscus.com/socket/websocket")
        XCTAssertEqual(config("{\"realtime_url\":\"wss://realtime.qiscus.com\"}").realtimeURL,
                       "wss://realtime.qiscus.com")
        XCTAssertEqual(config("{\"realtime_url\":\"  wss://realtime.qiscus.com  \"}").realtimeURL,
                       "wss://realtime.qiscus.com")
    }

    func testInvalidUrlBecomesEmpty() {
        XCTAssertEqual(config("{\"realtime_url\":\"ws://realtime.qiscus.com\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"https://realtime.qiscus.com\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"realtime.qiscus.com\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"wss://\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"wss:///socket\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"\"}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":\"   \"}").realtimeURL, "")
    }

    func testNonStringUrlBecomesEmpty() {
        XCTAssertEqual(config("{\"realtime_url\":123}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":null}").realtimeURL, "")
        XCTAssertEqual(config("{\"realtime_url\":{\"url\":\"wss://realtime.qiscus.com\"}}").realtimeURL, "")
    }

    // /config results as sdk-api builds them (api/sdk/v2/realtime.go applyRealtimeConfig)

    private func realtimeEnabled(_ model: AppConfigModel) -> Bool {
        return RealtimeTransportSelector.isRealtimeEnabled(serverEnableRealtime: model.enableRealtime,
                                                           configured: model.realtimeTransport,
                                                           url: model.realtimeURL)
    }

    func testPhoenixAppWithServerForcedEnableRealtimeFalse() {
        let model = config("""
        {"enable_realtime":false,"broker_url":"realtime-disabled.invalid","broker_lb_url":"","realtime_transport":"phoenix","realtime_url":"wss://realtime.qiscus.com/socket/websocket"}
        """)
        XCTAssertFalse(model.enableRealtime)
        XCTAssertEqual(model.realtimeTransport, .phoenix)
        XCTAssertEqual(model.realtimeURL, "wss://realtime.qiscus.com/socket/websocket")
        XCTAssertTrue(realtimeEnabled(model))
        XCTAssertEqual(RealtimeTransportSelector.effectiveMode(configured: model.realtimeTransport, url: model.realtimeURL, fellBack: false), .phoenix)
    }

    func testPhoenixAppWithEmptyUrlHasNoRealtime() {
        let model = config("""
        {"enable_realtime":false,"broker_url":"realtime-disabled.invalid","broker_lb_url":"","realtime_transport":"phoenix","realtime_url":""}
        """)
        XCTAssertEqual(model.realtimeTransport, .phoenix)
        XCTAssertEqual(model.realtimeURL, "")
        XCTAssertFalse(realtimeEnabled(model))
        // and never MQTT: the broker is disabled
        let effective = RealtimeTransportSelector.effectiveMode(configured: model.realtimeTransport, url: model.realtimeURL, fellBack: false)
        XCTAssertFalse(RealtimeTransportSelector.capabilities(for: effective).connectsMQTT)
    }

    func testBothAppKeepsTheConfiguredEnableRealtime() {
        let on = config("""
        {"enable_realtime":true,"realtime_transport":"both","realtime_url":"wss://realtime.qiscus.com/socket/websocket"}
        """)
        XCTAssertEqual(on.realtimeTransport, .both)
        XCTAssertTrue(realtimeEnabled(on))
        let off = config("""
        {"enable_realtime":false,"realtime_transport":"both","realtime_url":"wss://realtime.qiscus.com/socket/websocket"}
        """)
        XCTAssertFalse(realtimeEnabled(off))
    }

    func testUnknownTransportFromAnUnloadedRouteTablePolls() {
        let model = config("""
        {"enable_realtime":false,"broker_url":"realtime-disabled.invalid","broker_lb_url":"","realtime_transport":"unknown","realtime_url":""}
        """)
        XCTAssertEqual(model.realtimeTransport, .mqtt)
        XCTAssertEqual(model.realtimeURL, "")
        XCTAssertFalse(realtimeEnabled(model))
    }

    // MARK: realtime_transport known flag (config reload guard)

    func testKnownTransportValuesAreFlaggedKnown() {
        XCTAssertTrue(config("{\"realtime_transport\":\"mqtt\"}").realtimeTransportKnown)
        XCTAssertTrue(config("{\"realtime_transport\":\"both\"}").realtimeTransportKnown)
        XCTAssertTrue(config("{\"realtime_transport\":\"phoenix\"}").realtimeTransportKnown)
        // same trim / lowercase as the mode itself
        XCTAssertTrue(config("{\"realtime_transport\":\"  Phoenix \"}").realtimeTransportKnown)
        XCTAssertTrue(config("{\"realtime_transport\":\"BOTH\"}").realtimeTransportKnown)
    }

    func testUnknownMissingOrNonStringTransportIsNotKnown() {
        XCTAssertFalse(config("{}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":\"unknown\"}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":\"websocket\"}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":\"\"}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":null}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":1}").realtimeTransportKnown)
        XCTAssertFalse(config("{\"realtime_transport\":[\"phoenix\"]}").realtimeTransportKnown)
    }

    func testAReloadDoesNotApplyTheAnswerOfAPodWithoutItsRouteTable() {
        // sdk-api api/sdk/v2/realtime.go applyRealtimeConfig, route table not loaded
        let model = config("""
        {"enable_realtime":false,"broker_url":"realtime-disabled.invalid","broker_lb_url":"","realtime_transport":"unknown","realtime_url":""}
        """)
        XCTAssertFalse(model.realtimeTransportKnown)
        XCTAssertFalse(RealtimeTransportSelector.reloadAppliesConfig(transportKnown: model.realtimeTransportKnown))
    }

    func testAReloadDoesNotApplyAnAnswerWithoutTransport() {
        let model = config("{\"enable_realtime\":true,\"broker_url\":\"realtime.qiscus.com\"}")
        XCTAssertFalse(RealtimeTransportSelector.reloadAppliesConfig(transportKnown: model.realtimeTransportKnown))
    }

    func testAReloadAppliesEveryKnownTransport() {
        let phoenix = config("""
        {"enable_realtime":false,"broker_url":"realtime-disabled.invalid","broker_lb_url":"","realtime_transport":"phoenix","realtime_url":"wss://realtime.qiscus.com/socket/websocket"}
        """)
        XCTAssertTrue(RealtimeTransportSelector.reloadAppliesConfig(transportKnown: phoenix.realtimeTransportKnown))
        let both = config("{\"enable_realtime\":true,\"realtime_transport\":\"both\",\"realtime_url\":\"wss://realtime.qiscus.com\"}")
        XCTAssertTrue(RealtimeTransportSelector.reloadAppliesConfig(transportKnown: both.realtimeTransportKnown))
        // an app the server moved back to mqtt is a real answer
        let mqtt = config("{\"enable_realtime\":true,\"realtime_transport\":\"mqtt\",\"realtime_url\":\"\"}")
        XCTAssertTrue(RealtimeTransportSelector.reloadAppliesConfig(transportKnown: mqtt.realtimeTransportKnown))
    }

    func testMqttAppConfig() {
        let model = config("""
        {"enable_realtime":true,"realtime_transport":"mqtt","realtime_url":""}
        """)
        XCTAssertEqual(model.realtimeTransport, .mqtt)
        XCTAssertTrue(realtimeEnabled(model))
    }

    func testExistingConfigFieldsAreUntouched() {
        let model = config("{\"enable_realtime\":false,\"sync_interval\":7000,\"realtime_transport\":\"both\"}")
        XCTAssertFalse(model.enableRealtime)
        XCTAssertEqual(model.syncInterval, 7000)
        XCTAssertEqual(model.realtimeTransport, .both)
    }
}

// MARK: - /config realtime state (thread safety)

class RealtimeConfigStateTests: XCTestCase {

    /// applyRealtimeConfig runs on the /config callback thread while the realtime threads read
    /// the fields: a reader must never see the transport of one answer with the url of another.
    func testConcurrentApplyAndReadKeepFieldsTogether() {
        let core = QiscusCore()
        let phoenix = AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"phoenix\",\"realtime_url\":\"wss://realtime.qiscus.com\"}"))
        let mqtt = AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"mqtt\"}"))
        XCTAssertEqual(phoenix.realtimeTransport, .phoenix)
        XCTAssertFalse(phoenix.realtimeURL.isEmpty)
        XCTAssertEqual(mqtt.realtimeURL, "")

        let counterLock = NSLock()
        var mismatches = 0
        DispatchQueue.concurrentPerform(iterations: 4000) { i in
            if i % 2 == 0 {
                core.applyRealtimeConfig(i % 4 == 0 ? phoenix : mqtt)
            } else {
                let state = core.realtimeConfig
                let consistent = (state.transport == .phoenix && state.url == phoenix.realtimeURL)
                    || (state.transport == .mqtt && state.url.isEmpty)
                if !consistent {
                    counterLock.lock()
                    mismatches += 1
                    counterLock.unlock()
                }
            }
        }
        XCTAssertEqual(mismatches, 0)
        XCTAssertTrue(core.realtimeConfig.fromServer)
    }

    /// V3 runs several QiscusCore instances (one per app id): each keeps its own transport.
    func testEveryQiscusCoreInstanceKeepsItsOwnRealtimeConfig() {
        let mqttApp = QiscusCore()
        let phoenixApp = QiscusCore()
        XCTAssertFalse(mqttApp.realtimeConfig.fromServer)
        XCTAssertEqual(mqttApp.realtimeConfig.transport, .mqtt)

        phoenixApp.applyRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"phoenix\",\"realtime_url\":\"wss://realtime.qiscus.com\"}")))
        mqttApp.applyRealtimeConfig(AppConfigModel(json: JSON(parseJSON: "{\"realtime_transport\":\"mqtt\"}")))

        XCTAssertEqual(phoenixApp.realtimeConfig.transport, .phoenix)
        XCTAssertEqual(phoenixApp.realtimeConfig.url, "wss://realtime.qiscus.com")
        XCTAssertEqual(mqttApp.realtimeConfig.transport, .mqtt)
        XCTAssertEqual(mqttApp.realtimeConfig.url, "")
        // the server sends enable_realtime=false for phoenix apps: still realtime with a valid url
        phoenixApp.enableRealtime = false
        XCTAssertTrue(phoenixApp.isRealtimeEnabled)
        mqttApp.enableRealtime = false
        XCTAssertFalse(mqttApp.isRealtimeEnabled)
    }

    /// Each QiscusCore keeps one RealtimeManager (its realtime state) and does not retain it twice.
    func testRealtimeManagerIsOnePerQiscusCore() {
        let a = QiscusCore()
        let b = QiscusCore()
        XCTAssertTrue(a.realtime === a.realtime)
        XCTAssertFalse(a.realtime === b.realtime)
        XCTAssertTrue(a.realtime.qiscusCore === a)
    }
}

// MARK: - realtime token response parsing

class RealtimeTokenParserTests: XCTestCase {

    // exact sdk-api wire shapes (api/sdk/v2/realtime.go, httpOkResponse)
    private let socketTokenResponse = """
    {"status":200,"results":{"token":"socket-tkn","expires_at":"2026-12-02T10:05:00Z","url":"wss://realtime.qiscus.com/socket/websocket"}}
    """
    private let roomTokenResponse = """
    {"status":200,"results":{"token":"room-tkn","room_id":12345,"expires_at":"2026-12-02T10:05:00Z"}}
    """

    private func token(_ json: String) -> String? {
        return RealtimeTokenParser.parseToken(from: JSON(parseJSON: json))
    }

    func testSocketTokenWireShape() {
        XCTAssertEqual(token(socketTokenResponse), "socket-tkn")
    }

    func testRoomTokenWireShape() {
        XCTAssertEqual(token(roomTokenResponse), "room-tkn")
    }

    func testWireShapeFromData() {
        XCTAssertEqual(RealtimeTokenParser.parseToken(from: socketTokenResponse.data(using: .utf8)!), "socket-tkn")
        XCTAssertEqual(RealtimeTokenParser.parseToken(from: roomTokenResponse.data(using: .utf8)!), "room-tkn")
    }

    func testResultsTokenWinsOverTheFallbacks() {
        XCTAssertEqual(token("{\"token\":\"top\",\"data\":{\"token\":\"data\"},\"status\":200,\"results\":{\"token\":\"first\"}}"), "first")
        XCTAssertEqual(token("{\"token\":\"top\",\"data\":{\"token\":\"data\"}}"), "data")
        XCTAssertEqual(token("{\"token\":\"top\"}"), "top")
    }

    func testTokenIsTrimmed() {
        XCTAssertEqual(token("{\"status\":200,\"results\":{\"token\":\"  abc \\n\"}}"), "abc")
    }

    func testEmptyOrBlankTokenIsSkipped() {
        XCTAssertNil(token("{\"status\":200,\"results\":{\"token\":\"\",\"expires_at\":\"2026-12-02T10:05:00Z\"}}"))
        XCTAssertNil(token("{\"status\":200,\"results\":{\"token\":\"   \"}}"))
    }

    func testMissingTokenReturnsNil() {
        XCTAssertNil(token("{}"))
        XCTAssertNil(token("{\"status\":200,\"results\":{}}"))
        XCTAssertNil(token("{\"status\":200,\"results\":{\"room_id\":12345,\"expires_at\":\"2026-12-02T10:05:00Z\"}}"))
        XCTAssertNil(token("{\"status\":200}"))
        // 404 body when the app is not on phoenix/both
        XCTAssertNil(token("{\"status\":404,\"error\":{\"message\":\"realtime transport is not phoenix\"}}"))
    }

    func testNonStringTokenReturnsNil() {
        XCTAssertNil(token("{\"status\":200,\"results\":{\"token\":123}}"))
        XCTAssertNil(token("{\"status\":200,\"results\":{\"token\":null}}"))
        XCTAssertNil(token("{\"status\":200,\"results\":{\"token\":{\"value\":\"abc\"}}}"))
    }

    func testInvalidDataReturnsNil() {
        XCTAssertNil(RealtimeTokenParser.parseToken(from: "not json".data(using: .utf8)!))
        XCTAssertNil(RealtimeTokenParser.parseToken(from: Data()))
    }

    func testMissingTokenErrorDoesNotCarryTheResponse() {
        let error = RealtimeTokenError.tokenNotFound
        XCTAssertEqual(error.errorDescription, RealtimeTokenParser.tokenNotFoundMessage)
    }
}

// MARK: - endpoints

class RealtimeEndpointTests: XCTestCase {

    func testPathsAreRelativeToTheMobileBase() {
        // mobile keeps /api/v2/mobile (the /api/v2/sdk prefix is for the web SDK)
        XCTAssertEqual(RealtimeAPI.tokenPath, "/realtime_token")
        XCTAssertEqual(RealtimeAPI.roomTokenPath, "/realtime_room_token")
        // V3 builds every APIClient url from the BASEURL of its QiscusCore (Router.buildRequest)
        XCTAssertEqual(APIClient.realtimeToken.path, RealtimeAPI.tokenPath)
        XCTAssertEqual(APIClient.realtimeRoomToken(roomId: "1").path, RealtimeAPI.roomTokenPath)
    }

    func testBothEndpointsAreGet() {
        XCTAssertEqual(APIClient.realtimeToken.httpMethod, .get)
        XCTAssertEqual(APIClient.realtimeRoomToken(roomId: "1").httpMethod, .get)
    }

    func testRoomTokenSendsRoomIdAsQuery() {
        guard case .requestParameters(let body, _, let url) = APIClient.realtimeRoomToken(roomId: "777").task else {
            return XCTFail("expected requestParameters")
        }
        XCTAssertNil(body)
        XCTAssertEqual(url?["room_id"] as? String, "777")
    }

    func testSocketTokenHasNoParameters() {
        guard case .requestParameters(let body, _, let url) = APIClient.realtimeToken.task else {
            return XCTFail("expected requestParameters")
        }
        XCTAssertNil(body)
        XCTAssertNil(url)
    }

    func testTokenURLDetectionForLogRedaction() {
        XCTAssertTrue(RealtimeAPI.isTokenURL(URL(string: "https://api.qiscus.com/api/v2/mobile/realtime_token")))
        XCTAssertTrue(RealtimeAPI.isTokenURL(URL(string: "https://api.qiscus.com/api/v2/mobile/realtime_room_token?room_id=1")))
        XCTAssertFalse(RealtimeAPI.isTokenURL(URL(string: "https://api.qiscus.com/api/v2/mobile/mqtt_config")))
        XCTAssertFalse(RealtimeAPI.isTokenURL(nil))
    }
}

// MARK: - transport selector

class RealtimeTransportSelectorTests: XCTestCase {

    private let validURL = "wss://realtime.qiscus.com/socket/websocket"

    private func mode(_ configured: QiscusRealtimeTransportMode, _ url: String?, fellBack: Bool = false) -> QiscusRealtimeTransportMode {
        return RealtimeTransportSelector.effectiveMode(configured: configured, url: url, fellBack: fellBack)
    }

    private func enabled(_ serverEnable: Bool, _ configured: QiscusRealtimeTransportMode, _ url: String?) -> Bool {
        return RealtimeTransportSelector.isRealtimeEnabled(serverEnableRealtime: serverEnable, configured: configured, url: url)
    }

    private let invalidURLs: [String?] = [nil, "", "   ", "ws://realtime.qiscus.com", "https://realtime.qiscus.com", "wss://"]

    // MARK: effective mode

    func testMqttStaysMqtt() {
        XCTAssertEqual(mode(.mqtt, validURL), .mqtt)
        XCTAssertEqual(mode(.mqtt, nil), .mqtt)
    }

    func testBothAndPhoenixWithValidUrl() {
        XCTAssertEqual(mode(.both, validURL), .both)
        XCTAssertEqual(mode(.phoenix, validURL), .phoenix)
    }

    func testBothWithEmptyOrInvalidUrlUsesMqtt() {
        // the broker is live in `both`, so MQTT takes everything
        for url in invalidURLs {
            XCTAssertEqual(mode(.both, url), .mqtt, "url \(String(describing: url))")
        }
    }

    func testPhoenixWithEmptyOrInvalidUrlNeverUsesMqtt() {
        // the broker is disabled for phoenix apps: stay phoenix, realtime is off (polling)
        for url in invalidURLs {
            XCTAssertEqual(mode(.phoenix, url), .phoenix, "url \(String(describing: url))")
            XCTAssertFalse(RealtimeTransportSelector.capabilities(for: mode(.phoenix, url)).connectsMQTT)
            XCTAssertFalse(enabled(false, .phoenix, url))
            XCTAssertFalse(enabled(true, .phoenix, url))
        }
    }

    func testFallbackOnlyAppliesToBoth() {
        XCTAssertEqual(mode(.both, validURL, fellBack: true), .mqtt)
        XCTAssertEqual(mode(.mqtt, validURL, fellBack: true), .mqtt)
        // phoenix has no MQTT to fall back to
        XCTAssertEqual(mode(.phoenix, validURL, fellBack: true), .phoenix)
    }

    func testFallbackIsClearedByAFreshDecision() {
        // the manager resets the flag on config reload / logout; the selector is pure
        XCTAssertEqual(mode(.both, validURL, fellBack: true), .mqtt)
        XCTAssertEqual(mode(.both, validURL, fellBack: false), .both)
    }

    // MARK: realtime enabled rule

    func testPhoenixValidUrlIsEnabledEvenWhenTheServerSaysFalse() {
        // sdk-api forces enable_realtime=false for phoenix apps (so old SDKs poll)
        XCTAssertTrue(enabled(false, .phoenix, validURL))
        XCTAssertTrue(enabled(true, .phoenix, validURL))
    }

    func testPhoenixEmptyUrlIsDisabled() {
        XCTAssertFalse(enabled(false, .phoenix, ""))
        XCTAssertFalse(enabled(true, .phoenix, ""))
    }

    func testBothKeepsTheServerValue() {
        XCTAssertFalse(enabled(false, .both, validURL))
        XCTAssertTrue(enabled(true, .both, validURL))
    }

    func testMqttAndUnknownKeepTheServerValue() {
        XCTAssertFalse(enabled(false, .mqtt, ""))
        XCTAssertTrue(enabled(true, .mqtt, ""))
        // "unknown" maps to mqtt; the server sends enable_realtime=false for it
        let unknown = QiscusRealtimeTransportMode.from("unknown")
        XCTAssertFalse(enabled(false, unknown, ""))
    }

    // MARK: fallback decision

    func testFallbackAllowedOnlyInBoth() {
        XCTAssertTrue(RealtimeTransportSelector.allowsFallback(for: .both))
        XCTAssertFalse(RealtimeTransportSelector.allowsFallback(for: .phoenix))
        XCTAssertFalse(RealtimeTransportSelector.allowsFallback(for: .mqtt))
    }

    func testFallbackFromBothGivesTheMqttCapabilities() {
        let effective = mode(.both, validURL, fellBack: true)
        XCTAssertEqual(RealtimeTransportSelector.capabilities(for: effective),
                       RealtimeTransportSelector.capabilities(for: .mqtt))
    }

    // MARK: allowed operations

    func testMqttModeKeepsCurrentBehaviour() {
        let caps = RealtimeTransportSelector.capabilities(for: .mqtt)
        XCTAssertFalse(caps.connectsPhoenix)
        XCTAssertTrue(caps.connectsMQTT)
        XCTAssertTrue(caps.mqttReceivesMessages)
        XCTAssertTrue(caps.mqttReceivesChannelRooms)
        XCTAssertTrue(caps.presenceEnabled)
        XCTAssertTrue(caps.customEventsEnabled)
        XCTAssertTrue(caps.publishesTypingOnMQTT)
        XCTAssertFalse(caps.publishesTypingOnPhoenix)
    }

    func testPhoenixModeIsPhoenixOnly() {
        let caps = RealtimeTransportSelector.capabilities(for: .phoenix)
        XCTAssertTrue(caps.connectsPhoenix)
        XCTAssertFalse(caps.connectsMQTT)
        XCTAssertFalse(caps.mqttReceivesMessages)
        // channel room comments are not forwarded by the gateway: not realtime in phoenix
        XCTAssertFalse(caps.mqttReceivesChannelRooms)
        // presence and custom room events are no-ops
        XCTAssertFalse(caps.presenceEnabled)
        XCTAssertFalse(caps.customEventsEnabled)
        // typing goes over Phoenix only
        XCTAssertFalse(caps.publishesTypingOnMQTT)
        XCTAssertTrue(caps.publishesTypingOnPhoenix)
    }

    func testBothModeReceivesOnPhoenixAndKeepsMqttForPresenceEventsTypingAndChannels() {
        let caps = RealtimeTransportSelector.capabilities(for: .both)
        XCTAssertTrue(caps.connectsPhoenix)
        XCTAssertTrue(caps.connectsMQTT)
        // MQTT must not subscribe comment / notification / status / typing topics: no duplicates
        XCTAssertFalse(caps.mqttReceivesMessages)
        // except the channel room comment topic, which the gateway drops
        XCTAssertTrue(caps.mqttReceivesChannelRooms)
        XCTAssertTrue(caps.presenceEnabled)
        XCTAssertTrue(caps.customEventsEnabled)
        // typing is published on both transports
        XCTAssertTrue(caps.publishesTypingOnMQTT)
        XCTAssertTrue(caps.publishesTypingOnPhoenix)
    }

    func testOnlyOneTransportReceivesMessagesInEveryMode() {
        for m in [QiscusRealtimeTransportMode.mqtt, .both, .phoenix] {
            let caps = RealtimeTransportSelector.capabilities(for: m)
            XCTAssertNotEqual(caps.connectsPhoenix, caps.mqttReceivesMessages, "mode \(m.rawValue) would receive twice or never")
        }
    }

    func testChannelRoomsAreNeverJoinedOnPhoenix() {
        XCTAssertFalse(RealtimeTransportSelector.joinsPhoenixRoom(isChannel: true))
        XCTAssertTrue(RealtimeTransportSelector.joinsPhoenixRoom(isChannel: false))
    }

    // MARK: config -> selector

    func testParseConfigThenSelect() {
        let parsed = RealtimeTransportSelector.parseConfig(transport: "Phoenix", url: " \(validURL) ")
        XCTAssertEqual(parsed.transport, .phoenix)
        XCTAssertEqual(parsed.url, validURL)
        XCTAssertEqual(mode(parsed.transport, parsed.url), .phoenix)

        let bad = RealtimeTransportSelector.parseConfig(transport: "phoenix", url: "ws://x")
        XCTAssertEqual(bad.transport, .phoenix)
        XCTAssertEqual(bad.url, "")
        XCTAssertEqual(mode(bad.transport, bad.url), .phoenix)
        XCTAssertFalse(enabled(false, bad.transport, bad.url))

        let both = RealtimeTransportSelector.parseConfig(transport: "both", url: "")
        XCTAssertEqual(mode(both.transport, both.url), .mqtt)
    }

    func testParseConfigReportsWhetherTheTransportIsKnown() {
        XCTAssertTrue(RealtimeTransportSelector.parseConfig(transport: "Phoenix", url: validURL).known)
        XCTAssertTrue(RealtimeTransportSelector.parseConfig(transport: "mqtt", url: nil).known)
        // "unknown" still maps to mqtt (first load unchanged) but is flagged
        let unknown = RealtimeTransportSelector.parseConfig(transport: "unknown", url: "")
        XCTAssertEqual(unknown.transport, .mqtt)
        XCTAssertFalse(unknown.known)
        XCTAssertFalse(RealtimeTransportSelector.parseConfig(transport: nil, url: validURL).known)
        XCTAssertFalse(RealtimeTransportSelector.isKnownTransport(" "))
        XCTAssertTrue(RealtimeTransportSelector.isKnownTransport("\nboth\t"))
    }
}

// MARK: - manager rules (MQTT companion, Phoenix rooms)

class RealtimeManagerRulesTests: XCTestCase {

    func testMQTTCompanionRetryIsDueFirstThenAtMostOncePerInterval() {
        let interval = RealtimeManagerRules.mqttCompanionRetryInterval
        XCTAssertTrue(RealtimeManagerRules.companionRetryDue(now: 1000, lastRetry: nil))
        XCTAssertFalse(RealtimeManagerRules.companionRetryDue(now: 1000 + interval - 1, lastRetry: 1000))
        XCTAssertTrue(RealtimeManagerRules.companionRetryDue(now: 1000 + interval, lastRetry: 1000))
    }

    private func caps(_ mode: QiscusRealtimeTransportMode) -> RealtimeTransportCapabilities {
        return RealtimeTransportSelector.capabilities(for: mode)
    }

    // MARK: presence

    func testPresenceInBothFollowsTheMqttClientNotTheReportedState() {
        XCTAssertEqual(RealtimeManagerRules.presenceAction(capabilities: caps(.both), mqttConnected: { true }), .publish)
        // MQTT down (port 1885 blocked, wss fine): no publish and no reconnect from the heartbeat
        XCTAssertEqual(RealtimeManagerRules.presenceAction(capabilities: caps(.both), mqttConnected: { false }), .skip)
    }

    func testPresenceInMqttModeKeepsThePublishAndReconnectPath() {
        var asked = false
        let action = RealtimeManagerRules.presenceAction(capabilities: caps(.mqtt), mqttConnected: { asked = true; return false })
        XCTAssertEqual(action, .publishOrReconnect)
        // mqtt mode does not look at the MQTT status before publishing (unchanged)
        XCTAssertFalse(asked)
    }

    func testPresenceIsANoOpInPhoenixMode() {
        var asked = false
        XCTAssertEqual(RealtimeManagerRules.presenceAction(capabilities: caps(.phoenix), mqttConnected: { asked = true; return true }), .skip)
        XCTAssertFalse(asked)
    }

    func testPresenceAfterFallbackFromBothIsMqttMode() {
        let effective = RealtimeTransportSelector.effectiveMode(configured: .both,
                                                               url: "wss://realtime.qiscus.com/socket/websocket",
                                                               fellBack: true)
        XCTAssertEqual(RealtimeManagerRules.presenceAction(capabilities: caps(effective), mqttConnected: { false }), .publishOrReconnect)
    }

    // MARK: MQTT reconnect budget

    func testOnlyAnMqttConnectResetsTheMqttReconnectCounter() {
        XCTAssertTrue(RealtimeManagerRules.resetsMQTTReconnectCounter(connectedByMQTT: true))
        // Phoenix connected must not restart the MQTT retries of `both`
        XCTAssertFalse(RealtimeManagerRules.resetsMQTTReconnectCounter(connectedByMQTT: false))
    }

    func testMqttReconnectsAreBounded() {
        XCTAssertEqual(RealtimeManagerRules.maxMQTTReconnectAttempts, 20)
        XCTAssertTrue(RealtimeManagerRules.mayReconnectMQTT(attempts: 0))
        XCTAssertTrue(RealtimeManagerRules.mayReconnectMQTT(attempts: 19))
        XCTAssertFalse(RealtimeManagerRules.mayReconnectMQTT(attempts: 20))
        XCTAssertFalse(RealtimeManagerRules.mayReconnectMQTT(attempts: 21))
    }

    func testMqttReconnectBacksOffLinearly() {
        XCTAssertEqual(RealtimeManagerRules.mqttReconnectDelaySeconds(attempts: 0), 0)
        XCTAssertEqual(RealtimeManagerRules.mqttReconnectDelaySeconds(attempts: 1), 10)
        XCTAssertEqual(RealtimeManagerRules.mqttReconnectDelaySeconds(attempts: 19), 190)
        XCTAssertEqual(RealtimeManagerRules.mqttReconnectDelaySeconds(attempts: -1), 0)
    }

    // MARK: resubscribe on MQTT connect

    func testOnlyTheMqttCompanionOfBothResubscribesOnConnect() {
        XCTAssertTrue(RealtimeManagerRules.resubscribesTrackedTopicsOnMQTTConnect(capabilities: caps(.both)))
        // mqtt mode: the app resubscribes on onConnected (unchanged)
        XCTAssertFalse(RealtimeManagerRules.resubscribesTrackedTopicsOnMQTTConnect(capabilities: caps(.mqtt)))
        XCTAssertFalse(RealtimeManagerRules.resubscribesTrackedTopicsOnMQTTConnect(capabilities: caps(.phoenix)))
    }

    // MARK: Phoenix room joins

    func testEveryNonChannelRoomIsJoinedOnEverySubscribeCall() {
        let rooms: [(id: String, isChannel: Bool)] = [(id: "1", isChannel: false), (id: "2", isChannel: false)]
        // the same rooms again (already tracked): joined again, joinRoom retries a refused room
        XCTAssertEqual(RealtimeManagerRules.phoenixRoomsToJoin(subscribing: rooms, typingOnlyRooms: []), ["1", "2"])
        XCTAssertEqual(RealtimeManagerRules.phoenixRoomsToJoin(subscribing: rooms, typingOnlyRooms: ["1"]), ["1", "2"])
    }

    func testChannelRoomsAndEmptyIdsAreNotJoined() {
        let rooms: [(id: String, isChannel: Bool)] = [(id: "c", isChannel: true), (id: "", isChannel: false), (id: "3", isChannel: false)]
        XCTAssertEqual(RealtimeManagerRules.phoenixRoomsToJoin(subscribing: rooms, typingOnlyRooms: []), ["3"])
    }

    func testChannelRoomWithATypingSubscriptionStaysJoined() {
        let rooms: [(id: String, isChannel: Bool)] = [(id: "c", isChannel: true)]
        XCTAssertEqual(RealtimeManagerRules.phoenixRoomsToJoin(subscribing: rooms, typingOnlyRooms: ["c"]), ["c"])
    }

    func testDuplicateRoomsInOneCallAreJoinedOnce() {
        let rooms: [(id: String, isChannel: Bool)] = [(id: "1", isChannel: false), (id: "1", isChannel: false)]
        XCTAssertEqual(RealtimeManagerRules.phoenixRoomsToJoin(subscribing: rooms, typingOnlyRooms: []), ["1"])
    }

    // MARK: Phoenix client identity (user token refresh)

    private let url = "wss://realtime.example.com/socket"

    func testSameUrlUserAndTokenKeepTheClient() {
        XCTAssertEqual(RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "tok-1"),
                       RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "tok-1"))
    }

    func testARefreshedUserTokenNeedsANewClient() {
        // user:me is bound to the token hash: a refresh must rebuild the socket
        XCTAssertNotEqual(RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "tok-1"),
                          RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "tok-2"))
    }

    func testAnotherUserOrUrlNeedsANewClient() {
        let key = RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "tok-1")
        XCTAssertNotEqual(key, RealtimeManagerRules.phoenixClientKey(url: url, email: "b@x.com", userToken: "tok-1"))
        XCTAssertNotEqual(key, RealtimeManagerRules.phoenixClientKey(url: "wss://other.example.com", email: "a@x.com", userToken: "tok-1"))
    }

    func testTheKeyNeverCarriesTheToken() {
        let token = "secret-user-token-value"
        let key = RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: token)
        XCTAssertFalse(key.contains(token))
        XCTAssertEqual(RealtimeManagerRules.tokenFingerprint(token).count, 32)
    }

    func testTheKeyStartsWithTheUrlForTheReconcileCheck() {
        // RealtimeManager.phoenixNeedsReconcileLocked compares the key's "url|" prefix
        XCTAssertTrue(RealtimeManagerRules.phoenixClientKey(url: url, email: "a@x.com", userToken: "t").hasPrefix(url + "|"))
    }

    // MARK: /config reload throttle

    private func decide(_ trigger: RealtimeManagerRules.ConfigReloadTrigger,
                        now: TimeInterval = 10_000,
                        last: TimeInterval? = nil,
                        inFlight: Bool = false,
                        mode: QiscusRealtimeTransportMode = .both,
                        fromServer: Bool = true) -> RealtimeManagerRules.ConfigReloadDecision {
        return RealtimeManagerRules.configReloadDecision(trigger: trigger, now: now, lastReloadAt: last,
                                                         inFlight: inFlight, configuredMode: mode,
                                                         configFromServer: fromServer)
    }

    func testFirstReloadStartsForEveryTrigger() {
        XCTAssertEqual(decide(.foreground), .start)
        XCTAssertEqual(decide(.socketTokenNotFound), .start)
        XCTAssertEqual(decide(.fallbackRetry), .start)
        XCTAssertEqual(decide(.transportChanged), .start)
    }

    func testThrottledTriggersRunAtMostOncePerMinInterval() {
        let interval = RealtimeManagerRules.configReloadMinInterval
        XCTAssertEqual(interval, 300)
        for trigger in [RealtimeManagerRules.ConfigReloadTrigger.foreground, .socketTokenNotFound, .fallbackRetry] {
            XCTAssertEqual(decide(trigger, now: 1000 + interval - 1, last: 1000), .skip)
            XCTAssertEqual(decide(trigger, now: 1000 + interval, last: 1000), .start)
        }
    }

    func testTransportChangedIsNotHeldBackByTheMinInterval() {
        XCTAssertEqual(decide(.transportChanged, now: 1001, last: 1000), .start)
    }

    func testARunningReloadIsNeverStartedTwice() {
        XCTAssertEqual(decide(.foreground, inFlight: true), .skip)
        XCTAssertEqual(decide(.socketTokenNotFound, inFlight: true), .skip)
        XCTAssertEqual(decide(.fallbackRetry, inFlight: true), .skip)
        // its answer may predate the change: one more reload right after it
        XCTAssertEqual(decide(.transportChanged, inFlight: true), .runAfterCurrent)
    }

    func testAClockMovedBackwardsDoesNotBlockTheReload() {
        XCTAssertEqual(decide(.foreground, now: 500, last: 1000), .start)
    }

    func testForegroundLeavesAnMqttAppAlone() {
        XCTAssertEqual(decide(.foreground, mode: .mqtt, fromServer: true), .skip)
        // no /config answer yet: still left alone (mqtt mode unchanged, same as Android)
        XCTAssertEqual(decide(.foreground, mode: .mqtt, fromServer: false), .skip)
        XCTAssertEqual(decide(.foreground, mode: .phoenix), .start)
    }

    func testAFailedReloadIsRetriedUpToTheMaxAttempts() {
        XCTAssertEqual(RealtimeManagerRules.configReloadMaxAttempts, 3)
        XCTAssertEqual(RealtimeManagerRules.configReloadRetryDelay, 15)
        XCTAssertTrue(RealtimeManagerRules.retriesConfigReload(succeeded: false, attempt: 1))
        XCTAssertTrue(RealtimeManagerRules.retriesConfigReload(succeeded: false, attempt: 2))
        XCTAssertFalse(RealtimeManagerRules.retriesConfigReload(succeeded: false, attempt: 3))
        XCTAssertFalse(RealtimeManagerRules.retriesConfigReload(succeeded: true, attempt: 1))
    }

    func testOnlyASocketToken404ReloadsTheConfig() {
        XCTAssertTrue(RealtimeManagerRules.socketTokenStatusNeedsConfigReload(404))
        XCTAssertFalse(RealtimeManagerRules.socketTokenStatusNeedsConfigReload(401))
        XCTAssertFalse(RealtimeManagerRules.socketTokenStatusNeedsConfigReload(500))
        XCTAssertFalse(RealtimeManagerRules.socketTokenStatusNeedsConfigReload(nil))
    }

    func testFallbackReloadStartsAtTenMinutes() {
        XCTAssertEqual(RealtimeManagerRules.fallbackConfigReloadInterval, 600)
        // longer than the throttle, so a tick is never skipped by its own previous reload
        XCTAssertGreaterThan(RealtimeManagerRules.fallbackConfigReloadInterval, RealtimeManagerRules.configReloadMinInterval)
    }

    // MARK: fallback retry backoff

    private func delay(_ fallbacks: Int) -> TimeInterval {
        return RealtimeManagerRules.fallbackConfigReloadDelay(fallbacks: fallbacks)
    }

    func testFallbackReloadBacksOffExponentiallyUpToAnHour() {
        XCTAssertEqual(delay(1), 600)
        XCTAssertEqual(delay(2), 1200)
        XCTAssertEqual(delay(3), 2400)
        XCTAssertEqual(delay(4), 3600)
        XCTAssertEqual(delay(5), 3600)
        XCTAssertEqual(RealtimeManagerRules.fallbackConfigReloadMaxInterval, 3600)
    }

    func testFallbackReloadDelayNeverGoesBelowTheFirstIntervalOrOverTheCap() {
        XCTAssertEqual(delay(0), 600)
        XCTAssertEqual(delay(-3), 600)
        XCTAssertEqual(delay(1_000), 3600)
        XCTAssertEqual(delay(Int.max), 3600)
        for n in 0...50 {
            XCTAssertGreaterThan(delay(n), RealtimeManagerRules.configReloadMinInterval, "fallbacks \(n)")
            XCTAssertLessThanOrEqual(delay(n), delay(n + 1), "fallbacks \(n)")
        }
    }

    func testFallbackBackoffStartsOverOnlyWhenTheAppLeavesBoth() {
        // a reload that keeps `both` (the fallback retry itself) must not reset the backoff
        XCTAssertFalse(RealtimeManagerRules.resetsFallbackBackoffOnConfig(configuredMode: .both))
        XCTAssertTrue(RealtimeManagerRules.resetsFallbackBackoffOnConfig(configuredMode: .mqtt))
        XCTAssertTrue(RealtimeManagerRules.resetsFallbackBackoffOnConfig(configuredMode: .phoenix))
    }

    // MARK: MQTT receiving topics on mqtt -> both

    private func onSwitch(_ old: QiscusRealtimeTransportMode, _ new: QiscusRealtimeTransportMode,
                          phoenixWillConnect: Bool = true) -> RealtimeManagerRules.MQTTMessageTopicsOnSwitch {
        return RealtimeManagerRules.mqttMessageTopicsOnSwitch(old: caps(old), new: caps(new),
                                                              phoenixWillConnect: phoenixWillConnect)
    }

    func testMqttToBothKeepsTheMqttTopicsUntilPhoenixJoins() {
        XCTAssertEqual(onSwitch(.mqtt, .both), .holdUntilPhoenixJoin)
    }

    func testTheFallbackRetryKeepsMqttReceivingUntilPhoenixJoins() {
        // fallen back: effective mode mqtt; the retry's reload clears the flag and selects both again
        let fallenBack = RealtimeTransportSelector.effectiveMode(configured: .both,
                                                                url: "wss://realtime.qiscus.com/socket/websocket",
                                                                fellBack: true)
        let retried = RealtimeTransportSelector.effectiveMode(configured: .both,
                                                             url: "wss://realtime.qiscus.com/socket/websocket",
                                                             fellBack: false)
        XCTAssertEqual(onSwitch(fallenBack, retried), .holdUntilPhoenixJoin)
    }

    func testMqttToBothWithoutPhoenixUnsubscribesRightAway() {
        // realtime off / switched off manually: no user:me join will ever come
        XCTAssertEqual(onSwitch(.mqtt, .both, phoenixWillConnect: false), .unsubscribeNow)
    }

    func testOtherSwitchesLeaveTheReceivingTopicsAlone() {
        XCTAssertEqual(onSwitch(.both, .mqtt), .unchanged)
        XCTAssertEqual(onSwitch(.both, .phoenix), .unchanged)
        XCTAssertEqual(onSwitch(.phoenix, .both), .unchanged)
        XCTAssertEqual(onSwitch(.mqtt, .mqtt), .unchanged)
        XCTAssertEqual(onSwitch(.both, .both), .unchanged)
        // not allowed by sdk-api; MQTT is released by connect() anyway
        XCTAssertEqual(onSwitch(.mqtt, .phoenix), .unchanged)
    }

    func testHeldTopicsOnlyStayHeldInBoth() {
        XCTAssertTrue(RealtimeManagerRules.keepsHeldMQTTMessageTopics(mode: .both))
        // fallen back to mqtt: MQTT owns them again; phoenix: MQTT is released
        XCTAssertFalse(RealtimeManagerRules.keepsHeldMQTTMessageTopics(mode: .mqtt))
        XCTAssertFalse(RealtimeManagerRules.keepsHeldMQTTMessageTopics(mode: .phoenix))
    }

    func testUserMeJoinUnsubscribesTheHeldTopicsOnlyInBoth() {
        XCTAssertTrue(RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: true, activeMode: .both))
        XCTAssertFalse(RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: false, activeMode: .both))
        XCTAssertFalse(RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: true, activeMode: .mqtt))
        XCTAssertFalse(RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: true, activeMode: .phoenix))
        // disconnect() / not connected
        XCTAssertFalse(RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: true, activeMode: nil))
    }

    // MARK: Phoenix event report cap

    func testPhoenixDisconnectReportIsCapped() {
        let interval = RealtimeManagerRules.phoenixEventReportInterval
        XCTAssertEqual(interval, 600)
        XCTAssertTrue(RealtimeManagerRules.phoenixEventReportDue(now: 1000, lastReport: nil))
        XCTAssertFalse(RealtimeManagerRules.phoenixEventReportDue(now: 1000 + interval - 1, lastReport: 1000))
        XCTAssertTrue(RealtimeManagerRules.phoenixEventReportDue(now: 1000 + interval, lastReport: 1000))
        XCTAssertTrue(RealtimeManagerRules.phoenixEventReportDue(now: 500, lastReport: 1000))
    }
}
