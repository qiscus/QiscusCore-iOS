 //
//  RealtimeManager.swift
//  QiscusCore
//
//  Created by Qiscus on 09/08/18.
//

import Foundation
import UIKit
import CryptoKit
import QiscusRealtime

typealias _roomEvent = (RoomEvent) -> Void
typealias _roomTyping = (RoomTyping) -> Void
 
class RealtimeManager {
    static var shared : RealtimeManager = RealtimeManager()
    private var client : QiscusRealtime? = nil
    // the id in the user topics (<id>/c, /n, /update) this client subscribed: what to unsubscribe,
    // also after realtime_id or the token changed; nil when none (transportLock)
    private var subscribedUserTopicId: String? = nil
    // the MQTT connect started last reached connected (transportLock): a per-user login that never
    // did was refused, so the next connect asks mqtt_config again
    private var mqttConnectedSinceConnect: Bool = true
    /// realtime_id and user token of the per-user login the MQTT client last connected with
    /// ("" = token topics / shared login), so the user topics always match that login
    private var connectionRealtimeId: String = ""
    private var connectionLoginToken: String = ""
    /// closes before ever reaching connected with the current per-user login, in a row
    private var failedConnectsWithLogin: Int = 0
    private var pendingSubscribeTopic : [RealtimeSubscribeEndpoint] = [RealtimeSubscribeEndpoint]()
    // Serializes all access to `pendingSubscribeTopic` to prevent concurrent
    // mutation crashes (e.g. resumePendingSubscribeTopic iterating while
    // another thread is appending from a subscribe call).
    private let pendingSubscribeTopicLock = NSRecursiveLock()
    var state : QiscusRealtimeConnectionState = QiscusRealtimeConnectionState.disconnected
    private var roomEvents : [String : _roomEvent] = [String : _roomEvent]()

    private func appendPendingSubscribeTopic(_ topic: RealtimeSubscribeEndpoint) {
        pendingSubscribeTopicLock.lock()
        defer { pendingSubscribeTopicLock.unlock() }
        pendingSubscribeTopic.append(topic)
    }

    private func removeAllPendingSubscribeTopic() {
        pendingSubscribeTopicLock.lock()
        defer { pendingSubscribeTopicLock.unlock() }
        pendingSubscribeTopic.removeAll()
    }

    // CocoaMQTT (underlying QiscusRealtime transport) processes inbound
    // packets — including SUBACK / PUBACK / UNSUBACK — on its delegate
    // queue (the main queue by default). Outbound calls that mutate the
    // same internal subscription/ack dictionaries (subscribe, unsubscribe,
    // publish, connect, disconnect) must run on that same queue, otherwise
    // concurrent dictionary mutation corrupts the storage and crashes in
    // `Dictionary.removeValue(forKey:)` during didReceive(suback:).
    //
    // These helpers marshal calls onto the main queue. When already on
    // main they execute inline to avoid deadlocks for reentrant paths
    // (e.g. QiscusRealtime delegate callbacks that call back into us on
    // main and then trigger more subscribe work).
    private func mqttSync<T>(_ block: () -> T) -> T {
        if Thread.isMainThread {
            return block()
        } else {
            return DispatchQueue.main.sync(execute: block)
        }
    }

    private func mqttAsync(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
    
    private var roomTypings : [String : _roomTyping] = [String : _roomTyping]()

    // MARK: Transport selection (mqtt | both | phoenix)

    private struct SubscribedRoom {
        let room: RoomModel
        let withOnlineStatus: Bool
    }

    /// MQTT receiving topics: comment / update comment / notification of the user token and
    /// delivery / read / typing / typing AI of the non channel rooms (and typing-only rooms).
    fileprivate struct MQTTMessageTopics {
        /// user tokens of the comment / update comment / notification topics (empty ones dropped)
        let tokens: Set<String>
        let roomIds: Set<String>
        let typingRoomIds: Set<String>

        func merged(with other: MQTTMessageTopics) -> MQTTMessageTopics {
            return MQTTMessageTopics(tokens: tokens.union(other.tokens),
                                     roomIds: roomIds.union(other.roomIds),
                                     typingRoomIds: typingRoomIds.union(other.typingRoomIds))
        }
    }

    /// Guards every field below. Recursive because the helpers call each other.
    private let transportLock = NSRecursiveLock()
    private var phoenix: QiscusPhoenix? = nil
    // phoenix.delegate / phoenixDelegate are weak, keep the forwarder alive here
    private var phoenixForwarder: PhoenixEventForwarder? = nil
    private var phoenixKey: String? = nil
    private var phoenixGeneration: Int = 0
    /// mode of the transports that connect() last brought up, nil while not connected
    private var activeMode: QiscusRealtimeTransportMode? = nil
    private var wantsConnection: Bool = false
    /// Set by disconnect() / resetForLogout(), cleared by connect(): while set, no retry or
    /// late async completion may bring a transport back up.
    private var isStopped: Bool = false
    /// Phoenix reported a fallback (`both` only): MQTT only until the next config reload / new login
    private var fellBackToMQTT: Bool = false
    /// a config reload cycle (attempts + retries) is running, see requestConfigReload
    private var isReloadingConfig: Bool = false
    /// start of the last config reload cycle (throttle), nil before the first one
    private var lastConfigReloadAt: TimeInterval?
    /// id of the reload attempt whose answer is still awaited; a late answer of an older one is dropped
    private var configReloadAttemptId: Int = 0
    /// a transport_changed came in while a reload was running: run one more after it
    private var reloadConfigAgain: Bool = false
    /// bumped (logout) to stop the periodic config reload that runs while fellBackToMQTT is set
    private var fallbackReloadGeneration: Int = 0
    /// a tick of that periodic reload is scheduled
    private var fallbackReloadPending: Bool = false
    /// Phoenix fallbacks since the last user:me join / logout / transport change: the periodic
    /// reload backs off with it (RealtimeManagerRules.fallbackConfigReloadDelay)
    private var fallbackCount: Int = 0
    /// mqtt -> both: the MQTT receiving topics that stay subscribed until Phoenix's user:me join
    /// proves it works (see reselectTransport / phoenixUserChannelJoined), nil when none are held
    private var heldMQTTMessageTopics: MQTTMessageTopics? = nil
    /// last Phoenix "DISCONNECTED" event_report (capped, Phoenix retries by itself)
    private var lastPhoenixEventReportAt: TimeInterval?
    private var foregroundObserver: NSObjectProtocol?
    /// rooms subscribed through the subscribeRooms* calls (channel rooms included, for the
    /// MQTT resubscribe after a switch), keyed by room id
    private var subscribedRooms: [String: SubscribedRoom] = [:]
    /// rooms that only have a typing subscription (subscribeTyping without subscribeRooms)
    private var typingOnlyRooms: Set<String> = Set<String>()
    /// users subscribed through subscribeUserOnlinePresence, resubscribed when the MQTT
    /// companion of `both` (re)connects
    private var presenceUsers: Set<String> = Set<String>()
    /// `both`: last time the presence heartbeat retried a down MQTT companion (guarded by `locked`)
    private var lastCompanionRetryAt: TimeInterval?

    private func locked<T>(_ block: () -> T) -> T {
        transportLock.lock()
        defer { transportLock.unlock() }
        return block()
    }

    /// Mode that applies right now: the one connect() brought up, or what the
    /// config says while not connected.
    private var currentMode: QiscusRealtimeTransportMode {
        return locked { activeMode ?? configuredEffectiveMode() }
    }

    private var currentCapabilities: RealtimeTransportCapabilities {
        return RealtimeTransportSelector.capabilities(for: currentMode)
    }

    private func configuredEffectiveMode() -> QiscusRealtimeTransportMode {
        let config = QiscusCore.realtimeConfig
        return RealtimeTransportSelector.effectiveMode(configured: config.transport,
                                                       url: config.url,
                                                       fellBack: fellBackToMQTT)
    }

    init() {
        // a transport_changed missed while in the background (socket closed) or a lasting
        // fallback is reconciled when the app comes back (throttled, see requestConfigReload)
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main) { [weak self] _ in
                self?.requestConfigReload(trigger: .foreground)
        }
    }

    deinit {
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func setup(appName: String) {
        // make sure realtime client still single object
       // if client != nil { return }
        
        var bundle = "0"
        if let bundleData = Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String{
            bundle = bundleData
        }
        
        let now = Int64(NSDate().timeIntervalSince1970 * 1000000000.0) // nano sec
        
        let clientID = "iosMQTT-\(bundle)-\(appName)-\(randomString(10))-\(now)"
        
        var config = QiscusRealtimeConfig(appName: appName, clientID: clientID)
        if let customServer = ConfigManager.shared.server?.realtimeURL {
            config.hostRealtimeServer = customServer
        }
        if let customPort = ConfigManager.shared.server?.realtimePort {
            config.port = customPort
        }
        
        client = QiscusRealtime.init(withConfig: config)
        QiscusRealtime.enableDebugPrint = QiscusCore.enableDebugPrint
    }
    
    func randomString(_ n: Int) -> String {
        let digits = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890"
        return String(Array(0..<n).map { _ in digits.randomElement()! })
    }
    
    func disconnect() {
        locked {
            wantsConnection = false
            isStopped = true
            activeMode = nil
        }
        // keep the Phoenix client (and its wanted rooms) for the next connect
        let p = locked { phoenix }
        if let p = p {
            // read before disconnect(): a live client reports .disconnected / disconnect(nil)
            // itself (it stays the current client), so the app is told once
            let clientReportsItself = p.isConnected
            p.disconnect()
            // Phoenix owns the state (phoenix / both); do not leave a connected state behind
            markPhoenixStateDisconnected(notifyApp: !clientReportsItself)
        }

        guard let c = client else {
            return
        }
        mqttAsync { c.disconnect() }
        self.removeAllPendingSubscribeTopic()
    }

    /// Call on logout / user switch, before the offline presence publish and disconnect().
    /// Stops every reconnect path, drops the Phoenix client with its rooms and forgets
    /// every subscribed room, typing / custom event / presence subscription and a previous
    /// fallback, so the next user's transports never resubscribe or join them. The app
    /// subscribes its rooms again after the next login. MQTT stays connected until
    /// disconnect() so the offline presence can still go out.
    func resetForLogout() {
        locked {
            wantsConnection = false
            isStopped = true
            subscribedRooms.removeAll()
            typingOnlyRooms.removeAll()
            presenceUsers.removeAll()
            fellBackToMQTT = false
            isReloadingConfig = false
            reloadConfigAgain = false
            lastConfigReloadAt = nil
            // late answers / retries of a reload started for the previous user are dropped
            configReloadAttemptId += 1
            resetFallbackBackoffLocked()
            // the next user's MQTT never had these topics
            heldMQTTMessageTopics = nil
            lastPhoenixEventReportAt = nil
            subscribedUserTopicId = nil
            connectionRealtimeId = ""
            connectionLoginToken = ""
            failedConnectsWithLogin = 0
        }
        // read on the main queue by the realtime callbacks
        mqttSync {
            roomTypings.removeAll()
            roomEvents.removeAll()
        }
        if tearDownPhoenix() {
            // the torn down client's .disconnected is dropped (generation bumped), so the
            // state Phoenix owned would otherwise stay connected after logout
            markPhoenixStateDisconnected()
        }
    }

    /// The reported state follows Phoenix (phoenix / both) and its client is gone.
    /// `notifyApp` false: the client still reports its own .disconnected to the app.
    private func markPhoenixStateDisconnected(notifyApp: Bool = true) {
        let wasConnected = state == .connected
        state = .disconnected
        ConfigManager.shared.isConnectedMqtt = false
        // the torn down client's own callbacks are dropped (generation check), so tell the app
        // here, like the MQTT disconnect does in mqtt mode
        if wasConnected && notifyApp {
            DispatchQueue.main.async {
                if let appState = QiscusConnectionState(rawValue: QiscusRealtimeConnectionState.disconnected.rawValue) {
                    QiscusEventManager.shared.connectionDelegate?.connectionState(change: appState)
                }
                QiscusEventManager.shared.connectionDelegate?.onDisconnected(withError: nil)
            }
        }
    }

    /// True after disconnect() / resetForLogout() until the next connect().
    private var stopped: Bool {
        return locked { isStopped }
    }

    /// Reachability: in a Phoenix mode the Phoenix client reconnects by itself and, in
    /// `both`, a connected MQTT client must not be replaced by retryConnect's setup.
    /// False in mqtt mode (the caller keeps the existing retryConnect path).
    var canReconnectWithoutNewMQTTClient: Bool {
        let caps = currentCapabilities
        guard caps.connectsPhoenix else { return false }
        guard caps.connectsMQTT else { return true }
        guard let c = client else { return false }
        return mqttSync({ c.isConnect })
    }

    /// Connects the transports of the effective mode: MQTT (unchanged behaviour),
    /// Phoenix, or both. Also the single place that reconciles after a mode change.
    func connect(username: String, password: String) {
        let mode: QiscusRealtimeTransportMode = locked {
            let mode = configuredEffectiveMode()
            activeMode = mode
            wantsConnection = true
            isStopped = false
            // held topics only matter in `both` (unsubscribed on the user:me join): in mqtt they
            // are MQTT's own topics again, in phoenix MQTT is released below
            if !RealtimeManagerRules.keepsHeldMQTTMessageTopics(mode: mode) {
                heldMQTTMessageTopics = nil
            }
            return mode
        }
        let caps = RealtimeTransportSelector.capabilities(for: mode)

        // release the transport this mode does not use
        if !caps.connectsPhoenix {
            tearDownPhoenix()
        }
        if !caps.connectsMQTT, let c = client {
            mqttAsync { c.disconnect() }
            self.removeAllPendingSubscribeTopic()
        }

        if caps.connectsPhoenix {
            // `password` is the user token (QiscusCore.connect passes user.token)
            connectPhoenix(username: username, userToken: password)
        }
        if caps.connectsMQTT {
            connectMQTT(username: username, password: password)
        }
        // a fallback that outlived a disconnect() keeps being retried
        if locked({ fellBackToMQTT }) {
            scheduleFallbackConfigReload()
        }
    }

    /// Call after the user token was refreshed. The gateway binds user:me to the token the socket
    /// token was signed for, so in phoenix / both the Phoenix client is rebuilt for the new token
    /// (its rooms are rejoined, and the user:me join runs a /sync). No-op in mqtt mode, while not
    /// connected, or when the token did not change.
    func userTokenChanged() {
        let active: Bool = locked {
            guard wantsConnection, !isStopped, let mode = activeMode else { return false }
            return RealtimeTransportSelector.capabilities(for: mode).connectsPhoenix
        }
        guard active, let user = QiscusCore.getUserData(), !user.token.isEmpty else { return }
        connectPhoenix(username: user.email, userToken: user.token)
    }

    /// Reconnect used by the MQTT retry paths: in `both` mode only MQTT is brought back,
    /// Phoenix reconnects by itself.
    func reconnectAfterDisconnect(username: String, password: String) {
        // a retry scheduled before disconnect() / logout must not bring anything back
        guard !stopped else { return }
        if currentCapabilities.connectsPhoenix {
            connectMQTT(username: username, password: password)
        } else {
            connect(username: username, password: password)
        }
    }

    private func connectMQTT(username: String, password: String) {
        // stale retry after the mode moved away from MQTT
        let caps = currentCapabilities
        guard caps.connectsMQTT else { return }
        // `both` with the realtime switch off: the broker is not used, do not wait for a client
        if caps.connectsPhoenix && QiscusCore.enableRealtime == false {
            return
        }
        guard let c = client else {
            DispatchQueue.main.asyncAfter(deadline: .now()) {
                self.connectMQTT(username: username, password: password)
                return
            }
            return
        }
        
        let (connectedRealtimeId, connectedLoginToken) = locked { (connectionRealtimeId, connectionLoginToken) }
        if RealtimeManagerRules.needsNewMQTTLogin(connectionRealtimeId: connectedRealtimeId, connectionLoginToken: connectedLoginToken, token: password)
            && mqttSync({ c.isConnect }) {
            // still logged in with the old token's per-user login: reconnect, which asks
            // mqtt_config again, instead of subscribing the new token on the old login
            reconnectMQTTWithNewLogin(client: c)
            return
        }
        if !QiscusCore.defaultRealtimeIdMqtt.isEmpty && QiscusCore.mqttLoginToken != password {
            // a per-user login belongs to one user token: a new token needs a new mqtt_config
            QiscusCore.clearPerUserMqttLogin()
        }
        if QiscusCore.defaultUserMqtt.isEmpty == true || QiscusCore.defaultPassMqtt.isEmpty == true {
            //active this code if api is ready
            QiscusCore.network.getMqtt { mqttData in
                // an answer asked for another token (logout then login of another user, or a
                // token refresh meanwhile) must never log in or subscribe for the current user
                guard self.mqttConfigAnswerIsCurrent(requestToken: password) else {
                    self.askMqttConfigAgainIfSameUser(username: username, staleToken: password)
                    return
                }
                QiscusCore.defaultUserMqtt = mqttData.usernameMQTT
                QiscusCore.defaultPassMqtt = mqttData.passwordMQTT
                QiscusCore.defaultRealtimeIdMqtt = mqttData.realtimeId
                QiscusCore.mqttLoginToken = mqttData.realtimeId.isEmpty ? "" : password
                self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: mqttData.usernameMQTT, passwordMQTT: mqttData.passwordMQTT, realtimeId: mqttData.realtimeId)
            } onError: { error in
                guard self.mqttConfigAnswerIsCurrent(requestToken: password) else {
                    self.askMqttConfigAgainIfSameUser(username: username, staleToken: password)
                    return
                }
                self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: QiscusCore.defaultUserMqtt, passwordMQTT: QiscusCore.defaultPassMqtt, realtimeId: QiscusCore.defaultRealtimeIdMqtt)
            }
        }else{
            self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: QiscusCore.defaultUserMqtt, passwordMQTT: QiscusCore.defaultPassMqtt, realtimeId: QiscusCore.defaultRealtimeIdMqtt)
        }
    }
    
    /// The /mqtt_config answer belongs to the signed-in user's current token.
    private func mqttConfigAnswerIsCurrent(requestToken: String) -> Bool {
        return RealtimeManagerRules.mqttConfigAnswerIsCurrent(stopped: stopped,
                                                              currentToken: QiscusCore.getUserData()?.token,
                                                              requestToken: requestToken)
    }

    /// A dropped /mqtt_config answer of the same user (its token was refreshed meanwhile): ask
    /// again with the current token, unless a newer answer already stored a login. Another
    /// user's connect() asks for its own login.
    private func askMqttConfigAgainIfSameUser(username: String, staleToken: String) {
        let user = QiscusCore.getUserData()
        guard !stopped,
              RealtimeManagerRules.askMqttConfigAgain(currentEmail: user?.email, currentToken: user?.token,
                                                      requestEmail: username, requestToken: staleToken,
                                                      loginStored: !QiscusCore.defaultUserMqtt.isEmpty),
              let user = user else { return }
        QiscusLogger.debugPrint("mqtt_config answered for an older user token: asking again")
        connectMQTT(username: user.email, password: user.token)
    }

    private func subsribeAndConnect(clientRealtime : QiscusRealtime, usernameSDK : String, passwordSDK : String, usernameMQTT : String, passwordMQTT : String, realtimeId: String){
        // late /mqtt_config answer after disconnect() / logout or after the mode left MQTT
        if stopped || !currentCapabilities.connectsMQTT {
            return
        }
        if QiscusCore.enableRealtime == true{
            // in `both` mode Phoenix receives these, MQTT only keeps presence and custom events
            if currentCapabilities.mqttReceivesMessages {
                // the topic id of this login (one mqtt_config answer); user topics queued for an
                // earlier id (another token, a refused login) are replaced
                let topicId = RealtimeManagerRules.userTopicId(realtimeId: realtimeId, token: passwordSDK)
                locked { subscribedUserTopicId = topicId }
                removePendingUserTopics()
                self.appendPendingSubscribeTopic(.comment(token: topicId))
                self.appendPendingSubscribeTopic(.updateComment(token: topicId))
                self.appendPendingSubscribeTopic(.notification(token: topicId))
            }

            if ConfigManager.shared.isEnableDisableRealtimeManually == true {
                mqttAsync {
                    if clientRealtime.isConnect == false {
                        self.locked {
                            self.mqttConnectedSinceConnect = false
                            let loginToken = realtimeId.isEmpty ? "" : passwordSDK
                            if self.connectionRealtimeId != realtimeId || self.connectionLoginToken != loginToken {
                                self.failedConnectsWithLogin = 0 // another login
                            }
                            self.connectionRealtimeId = realtimeId
                            self.connectionLoginToken = loginToken
                        }
                        clientRealtime.connect(usernameSDK: usernameSDK, passwordSDK: passwordSDK, usernameMQTT: usernameMQTT, passwordMQTT: passwordMQTT, delegate: self)
                    }
                }
            }
        } else if !currentCapabilities.connectsPhoenix {
            // in `both` the flag is the Phoenix state, MQTT must not clear it
            ConfigManager.shared.isConnectedMqtt = false
        }
    }
    
    func unsubcribeCommentUpdateComemntNotification(){
        guard let c = client else {
            return
        }
        guard currentCapabilities.mqttReceivesMessages else { return }

        if let user = QiscusCore.getUserData() {
            if ConfigManager.shared.isEnableDisableRealtimeManually == true {
                let topicId: String = locked {
                    let id = subscribedUserTopicId
                    subscribedUserTopicId = nil
                    return id
                } ?? userTopicId(token: user.token)
                mqttAsync {
                    c.unsubscribe(endpoint: .comment(token: topicId))
                    c.unsubscribe(endpoint: .updateComment(token: topicId))
                    c.unsubscribe(endpoint: .notification(token: topicId))
                }
            }
        }
    }

    /// The id in the user topics: realtime_id from mqtt_config (modes "both" and "new"), else the
    /// user token (mode "old", and when mqtt_config could not be read).
    private func userTopicId(token: String) -> String {
        return RealtimeManagerRules.userTopicId(realtimeId: locked { connectionRealtimeId }, token: token)
    }

    /// Drops the queued user topics (comment, update, notification), e.g. ones queued for an id
    /// that is no longer the login's.
    private func removePendingUserTopics() {
        pendingSubscribeTopicLock.lock()
        pendingSubscribeTopic.removeAll { topic in
            switch topic {
            case .comment, .updateComment, .notification: return true
            default: return false
            }
        }
        pendingSubscribeTopicLock.unlock()
    }

    /// The user token changed while MQTT is logged in (or logging in) with the old token's per-user
    /// login: the broker refuses that login and realtime_id is new. Disconnecting a connected or
    /// connecting client hands over to the reconnect in disconnect(withError:), whose connectMQTT
    /// asks mqtt_config again (the login is empty now); an already closed client connects again
    /// on the next connectMQTT.
    private func reconnectMQTTWithNewLogin(client c: QiscusRealtime) {
        QiscusLogger.debugPrint("New user token: connecting MQTT again with a new login")
        QiscusCore.clearPerUserMqttLogin()
        locked {
            subscribedUserTopicId = nil
            connectionRealtimeId = ""
            connectionLoginToken = ""
            failedConnectsWithLogin = 0
        }
        removePendingUserTopics()
        mqttAsync { c.disconnect() }
    }

    func subcribeCommentUpdateComemntNotification(){
        guard let c = client else {
            return
        }
        guard currentCapabilities.mqttReceivesMessages else { return }

        if let user = QiscusCore.getUserData() {
            if ConfigManager.shared.isEnableDisableRealtimeManually == true {
                let (connectedRealtimeId, connectedLoginToken) = locked { (connectionRealtimeId, connectionLoginToken) }
                if RealtimeManagerRules.needsNewMQTTLogin(connectionRealtimeId: connectedRealtimeId, connectionLoginToken: connectedLoginToken, token: user.token) {
                    // the client is logged in with the old token's per-user login
                    reconnectMQTTWithNewLogin(client: c)
                    return
                }
                let topicId = userTopicId(token: user.token)
                locked { subscribedUserTopicId = topicId }
                if !mqttSync({ c.subscribe(endpoint: .comment(token: topicId)) }) {
                    self.appendPendingSubscribeTopic(.comment(token: topicId))
                }

                if !mqttSync({ c.subscribe(endpoint: .updateComment(token: topicId)) }) {
                    self.appendPendingSubscribeTopic(.updateComment(token: topicId))
                }

                if !mqttSync({ c.subscribe(endpoint: .notification(token: topicId)) }) {
                    self.appendPendingSubscribeTopic(.notification(token: topicId))
                }
            }
        }
    }
    
    /// Subscribe comment(deliverd and read), typing by member in the room, and online status
    ///
    /// - Parameter rooms: array of rooms
    // MARK: TODO optimize, check already subscribe?
    func subscribeRooms(rooms: [RoomModel]) {
        trackAndJoinRooms(rooms, withOnlineStatus: true)
        mqttSubscribeRooms(rooms: rooms, withOnlineStatus: true)
    }

    /// MQTT side of subscribeRooms / subscribeRoomsWithoutOnlineStatus. In `both` mode Phoenix
    /// receives messages, status and typing, so only presence and the channel room comment
    /// topic (not forwarded by the gateway) are subscribed here; in `phoenix` mode MQTT is not
    /// used at all and channel room comments only arrive through /sync.
    private func mqttSubscribeRooms(rooms: [RoomModel], withOnlineStatus: Bool) {
        guard let c = client else {
            return
        }
        let caps = currentCapabilities
        guard caps.connectsMQTT else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            for room in rooms {
                if room.type == .channel{
                    if caps.mqttReceivesChannelRooms, let appId = ConfigManager.shared.appID {
                        if !mqttSync({ c.subscribe(endpoint: .roomChannel(AppId: appId, roomUniqueId: room.uniqueId)) }) {
                             self.appendPendingSubscribeTopic(.roomChannel(AppId: appId, roomUniqueId: room.uniqueId))
                             QiscusLogger.errorPrint("failed to subscribe room channel \(room.name), then queue in pending")
                        }
                    }
                }else{
                    if caps.mqttReceivesMessages {
                        // subscribe comment deliverd receipt
                        if !mqttSync({ c.subscribe(endpoint: .delivery(roomID: room.id)) }) {
                            self.appendPendingSubscribeTopic(.delivery(roomID: room.id))
                            QiscusLogger.errorPrint("failed to subscribe event deliver event from room \(room.name), then queue in pending")
                        }
                        // subscribe comment read
                        if !mqttSync({ c.subscribe(endpoint: .read(roomID: room.id)) }) {
                            self.appendPendingSubscribeTopic(.read(roomID: room.id))
                            QiscusLogger.errorPrint("failed to subscribe event read from room \(room.name), then queue in pending")
                        }
                        if !mqttSync({ c.subscribe(endpoint: .typing(roomID: room.id)) }) {
                            self.appendPendingSubscribeTopic(.typing(roomID: room.id))
                            QiscusLogger.errorPrint("failed to subscribe event typing from room \(room.name), then queue in pending")
                        }

                        if !mqttSync({ c.subscribe(endpoint: .typingAI(roomID: room.id)) }) {
                            self.appendPendingSubscribeTopic(.typingAI(roomID: room.id))
                            QiscusLogger.errorPrint("failed to subscribe event typingAI from room \(room.name), then queue in pending")
                        }
                    }

                    if withOnlineStatus && caps.presenceEnabled {
                        guard let participants = room.participants else { return }
                        for u in participants {
                            if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: u.email)) }) {
                                self.appendPendingSubscribeTopic(.onlineStatus(user: u.email))
                                QiscusLogger.errorPrint("failed to subscribe online status user \(u.email), then queue in pending")
                            }
                        }
                    }
                }


            }

            self.resumePendingSubscribeTopic()
        }
    }

    // MARK: Phoenix room tracking

    /// Room ids that must be joined on Phoenix: tracked non channel rooms and typing-only rooms.
    private func phoenixRoomIdsLocked() -> Set<String> {
        var ids = typingOnlyRooms
        for (roomId, entry) in subscribedRooms
            where RealtimeTransportSelector.joinsPhoenixRoom(isChannel: entry.room.type == .channel) {
            ids.insert(roomId)
        }
        return ids
    }

    private func isPhoenixRoomWantedLocked(_ roomId: String) -> Bool {
        if typingOnlyRooms.contains(roomId) { return true }
        guard let entry = subscribedRooms[roomId] else { return false }
        return RealtimeTransportSelector.joinsPhoenixRoom(isChannel: entry.room.type == .channel)
    }

    /// Remembers the rooms (needed to resubscribe after a transport switch / fallback)
    /// and joins the non channel ones on Phoenix when Phoenix is active.
    private func trackAndJoinRooms(_ rooms: [RoomModel], withOnlineStatus: Bool) {
        guard ConfigManager.shared.isEnableDisableRealtimeManually == true else { return }
        let toJoin: [String] = locked {
            for room in rooms where !room.id.isEmpty {
                subscribedRooms[room.id] = SubscribedRoom(room: room, withOnlineStatus: withOnlineStatus)
            }
            return RealtimeManagerRules.phoenixRoomsToJoin(
                subscribing: rooms.map { (id: $0.id, isChannel: $0.type == .channel) },
                typingOnlyRooms: typingOnlyRooms)
        }
        joinPhoenixRooms(toJoin)
    }

    private func untrackAndLeaveRooms(_ rooms: [RoomModel]) {
        var toLeave = [String]()
        locked {
            for room in rooms where !room.id.isEmpty {
                let wasWanted = isPhoenixRoomWantedLocked(room.id)
                subscribedRooms.removeValue(forKey: room.id)
                if wasWanted && !isPhoenixRoomWantedLocked(room.id) {
                    toLeave.append(room.id)
                }
            }
        }
        leavePhoenixRooms(toLeave)
    }

    private func joinPhoenixRooms(_ roomIds: [String]) {
        guard !roomIds.isEmpty, currentCapabilities.connectsPhoenix, let p = locked({ phoenix }) else { return }
        for roomId in roomIds {
            if !p.joinRoom(roomId: roomId) {
                QiscusLogger.errorPrint("failed to join Phoenix room \(roomId), room limit reached")
            }
        }
    }

    private func leavePhoenixRooms(_ roomIds: [String]) {
        guard !roomIds.isEmpty, let p = locked({ phoenix }) else { return }
        for roomId in roomIds {
            p.leaveRoom(roomId: roomId)
        }
    }

    /// subscribe user online presence / online status
    ///
    /// - Parameter userId: userId
    func subscribeUserOnlinePresence(userId : String){
        guard let c = client else {
            return
        }
        // presence is MQTT only, no-op in phoenix mode
        guard currentCapabilities.presenceEnabled else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            locked { _ = presenceUsers.insert(userId) }
            if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: userId)) }) {
                self.appendPendingSubscribeTopic(.onlineStatus(user: userId))
                QiscusLogger.errorPrint("failed to subscribe online status user \(userId), then queue in pending")
            }
        }
    }

    /// subscribe user online presence / online status
    ///
    /// - Parameter userIds: array of userIds
    func subscribeUserOnlinePresence(userIds : [String]){
        guard let c = client else {
            return
        }
        guard currentCapabilities.presenceEnabled else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            locked { presenceUsers.formUnion(userIds) }
            for userId in userIds {
                if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: userId)) }) {
                    self.appendPendingSubscribeTopic(.onlineStatus(user: userId))
                    QiscusLogger.errorPrint("failed to subscribe online status user \(userId), then queue in pending")
                }
            }
        }
    }

    func unsubscribeUserOnlinePresence(userId : String){
        locked { _ = presenceUsers.remove(userId) }
        guard let c = client else {
            return
        }
        guard currentCapabilities.presenceEnabled else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            mqttAsync { c.unsubscribe(endpoint: .onlineStatus(user: userId)) }
        }
    }

    func unsubscribeUserOnlinePresence(userIds : [String]){
        locked { presenceUsers.subtract(userIds) }
        guard let c = client else {
            return
        }
        guard currentCapabilities.presenceEnabled else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for userId in userIds {
                    c.unsubscribe(endpoint: .onlineStatus(user: userId))
                }
            }
        }
    }
    
    /// Subscribe comment(deliverd and read), typing by member in the room, and online status
    ///
    /// - Parameter rooms: array of rooms
    // MARK: TODO optimize, check already subscribe?
    func subscribeRoomsWithoutOnlineStatus(rooms: [RoomModel]) {
        trackAndJoinRooms(rooms, withOnlineStatus: false)
        mqttSubscribeRooms(rooms: rooms, withOnlineStatus: false)
    }

    func unsubscribeRooms(rooms: [RoomModel]) {
        untrackAndLeaveRooms(rooms.filter { $0.type != .channel })

        guard let c = client else {
            return
        }
        let caps = currentCapabilities
        guard caps.connectsMQTT else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for room in rooms {
                    if room.type != .channel {
                        if caps.mqttReceivesMessages {
                            // unsubcribe room event
                            c.unsubscribe(endpoint: .delivery(roomID: room.id))
                            c.unsubscribe(endpoint: .read(roomID: room.id))
                            c.unsubscribe(endpoint: .typing(roomID: room.id))
                            c.unsubscribe(endpoint: .typingAI(roomID: room.id))
                        }
                        if caps.presenceEnabled {
                            guard let participants = room.participants else { return }
                            for u in participants {
                                c.unsubscribe(endpoint: .onlineStatus(user: u.email))
                            }
                        }
                    }
                }
            }
        }
    }

    func unsubscribeRoomsChannel(rooms: [RoomModel]) {
        untrackAndLeaveRooms(rooms.filter { $0.type == .channel })

        guard let c = client else {
            return
        }
        let caps = currentCapabilities
        // the channel topic stays on MQTT in `both` (the gateway does not forward it)
        guard caps.connectsMQTT, caps.mqttReceivesChannelRooms else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for room in rooms {
                    if room.type == .channel {
                        if let appId = ConfigManager.shared.appID {
                            c.unsubscribe(endpoint: .roomChannel(AppId: appId, roomUniqueId: room.uniqueId))
                        }
                    }
                }
            }
        }

    }

    func unsubscribeRoomsWithoutOnlineStatus(rooms: [RoomModel]) {
        untrackAndLeaveRooms(rooms.filter { $0.type != .channel })

        guard let c = client else {
            return
        }
        let caps = currentCapabilities
        guard caps.connectsMQTT, caps.mqttReceivesMessages else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for room in rooms {
                    if room.type != .channel {
                        // unsubcribe room event
                        c.unsubscribe(endpoint: .delivery(roomID: room.id))
                        c.unsubscribe(endpoint: .read(roomID: room.id))
                        c.unsubscribe(endpoint: .typing(roomID: room.id))
                        c.unsubscribe(endpoint: .typingAI(roomID: room.id))
                    }
                }
            }
        }
    }


    func isTyping(_ value: Bool, roomID: String){
        guard ConfigManager.shared.isEnableDisableRealtimeManually == true else {
            return
        }
        let caps = currentCapabilities

        // phoenix mode: Phoenix only, both mode: Phoenix and MQTT
        if caps.publishesTypingOnPhoenix, let p = locked({ phoenix }) {
            if !p.publishTyping(roomId: roomID, isTyping: value) {
                QiscusLogger.errorPrint("failed to send typing over Phoenix to roomID \(roomID)")
            }
        }

        guard caps.publishesTypingOnMQTT, let c = client else {
            return
        }
        if !mqttSync({ c.publish(endpoint: .isTyping(value: value, roomID: roomID)) }) {
            QiscusLogger.errorPrint("failed to send typing to roomID \(roomID)")
        }
    }

    func isOnline(_ value: Bool) {
        guard let c = client else {
            return
        }
        // presence is MQTT only: no-op in phoenix mode. In `both` the caller's `state` is the
        // Phoenix state, so the MQTT client's own status decides, and a down MQTT is not
        // reconnected from here (the bounded MQTT disconnect retry owns that).
        let action = RealtimeManagerRules.presenceAction(capabilities: currentCapabilities,
                                                         mqttConnected: { self.mqttSync({ c.isConnect }) })
        switch action {
        case .skip:
            retryMQTTCompanionIfDue(c)
            return
        case .publish:
            if ConfigManager.shared.isEnableDisableRealtimeManually == true,
               !mqttSync({ c.publish(endpoint: .onlineStatus(value: value)) }) {
                QiscusLogger.errorPrint("failed to send Online status")
            }
            return
        case .publishOrReconnect:
            break
        }

        // mqtt mode, unchanged
        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            if !mqttSync({ c.publish(endpoint: .onlineStatus(value: value)) }) {
                // after disconnect() / logout a failed (offline) publish must not reconnect
                if mqttSync({ c.isConnect }) == false && !stopped {
                    QiscusCore.retryConnect { (success) in
                        if success == true{
                            if let user = QiscusCore.getProfile() {
                                // connect qiscus realtime server
                                QiscusCore.realtime.reconnectAfterDisconnect(username: user.email, password: user.token)
                                QiscusLogger.debugPrint("try reconnect Qiscus realtime with server realtime from lb")
                            }
                        }else{
                            QiscusLogger.errorPrint("failed to send Online status")
                        }
                    }
                }
            }
        }
       
    }
    
    /// `both`: once the bounded MQTT retries are used up while Phoenix stays connected, nothing
    /// else would try the broker again (reachability only fires when the reported, Phoenix owned,
    /// state is down). Presence, custom events and channel rooms would stay off for the session,
    /// so the heartbeat tries again, at most once per `RealtimeManagerRules.mqttCompanionRetryInterval`.
    private func retryMQTTCompanionIfDue(_ c: QiscusRealtime) {
        let caps = currentCapabilities
        guard caps.connectsMQTT, caps.connectsPhoenix, !stopped,
              ConfigManager.shared.isEnableDisableRealtimeManually == true,
              QiscusCore.enableRealtime,
              !RealtimeManagerRules.mayReconnectMQTT(attempts: QiscusCore.reconnectCounter),
              mqttSync({ c.isConnect }) == false else { return }
        let now = Date().timeIntervalSince1970
        let due: Bool = locked {
            guard RealtimeManagerRules.companionRetryDue(now: now, lastRetry: lastCompanionRetryAt) else { return false }
            lastCompanionRetryAt = now
            return true
        }
        guard due else { return }
        QiscusCore.reconnectCounter = 0
        QiscusCore.retryConnect { success in
            guard success, let user = QiscusCore.getProfile() else { return }
            QiscusCore.realtime.reconnectAfterDisconnect(username: user.email, password: user.token)
        }
    }

    func resumePendingSubscribeTopic() {
        // Always drain on the MQTT delegate queue (main). Doing the whole
        // iterate-and-remove on main means we never hold
        // pendingSubscribeTopicLock while blocking on main queue, which
        // would deadlock against main calls that try to briefly acquire
        // the same lock via appendPendingSubscribeTopic().
        mqttAsync { [weak self] in
            self?.drainPendingSubscribeTopicOnMainQueue()
        }
    }

    private func drainPendingSubscribeTopicOnMainQueue() {
        // Precondition: executing on the main queue.
        guard let client = client else {
            return
        }
        guard ConfigManager.shared.isEnableDisableRealtimeManually == true else {
            return
        }

        QiscusLogger.debugPrint("Resume pending subscribe")
        pendingSubscribeTopicLock.lock()
        defer { pendingSubscribeTopicLock.unlock() }

        if !pendingSubscribeTopic.isEmpty {
            for (i,t) in pendingSubscribeTopic.enumerated().reversed() {
                if client.subscribe(endpoint: t) {
                    self.pendingSubscribeTopic.remove(at: i)
                }
            }
        }

        QiscusLogger.debugPrint("pendingSubscribeTopic count = \(pendingSubscribeTopic.count)")
    }
    
    // MARK : Typing event
    func subscribeTyping(roomID: String, onTyping: @escaping (RoomTyping) -> Void) {
        if let roomUser = QiscusCore.database.room.find(id: roomID){
            if roomUser.type == RoomType.channel {
                return
            }
        }
        
        if currentCapabilities.connectsPhoenix {
            // typing is received over Phoenix (didReceiveUser(typing:) -> roomTypings),
            // MQTT does not subscribe the typing topic in this mode
            guard ConfigManager.shared.isEnableDisableRealtimeManually == true else { return }
            roomTypings[roomID] = onTyping
            locked { _ = typingOnlyRooms.insert(roomID) }
            // on every call, also for a room that is already wanted: joinRoom is a no-op for a
            // joined room and the documented retry of a refused / given up / closed one
            joinPhoenixRooms([roomID])
            return
        }

        guard let c = client else { return }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            if mqttSync({ c.isConnect }) {
                if !mqttSync({ c.subscribe(endpoint: .typing(roomID: roomID)) }) {
                    self.appendPendingSubscribeTopic(.typing(roomID: roomID))
                    QiscusLogger.errorPrint("failed to subscribe event typing from room \(roomID), then queue in pending")
                }else{
                    self.roomTypings[roomID] = onTyping
                }
            }else{
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                    self.subscribeTyping(roomID: roomID) { (roomTyping) in
                        self.roomTypings[roomID] = onTyping
                    }
                }
                
            }
        }
       
    }
    
    func unsubscribeTyping(roomID: String) {
        if let roomUser = QiscusCore.database.room.find(id: roomID){
            if roomUser.type == RoomType.channel {
                return
            }
        }
        
        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            roomTypings.removeValue(forKey: roomID)
            let toLeave: [String] = locked {
                if typingOnlyRooms.remove(roomID) != nil && !isPhoenixRoomWantedLocked(roomID) {
                    return [roomID]
                }
                return []
            }
            leavePhoenixRooms(toLeave)
            guard let c = client else {
                return
            }
            // Phoenix receives typing in this mode, MQTT never subscribed the typing topic
            guard currentCapabilities.mqttReceivesMessages else { return }
            // unsubcribe room event
            mqttAsync { c.unsubscribe(endpoint: .typing(roomID: roomID)) }
        }
       
    }
    
    // MARK : Custom Event
    func subscribeEvent(roomID: String, onEvent: @escaping (RoomEvent) -> Void) {
        // custom room events are MQTT only, no-op in phoenix mode
        guard currentCapabilities.customEventsEnabled else { return }
        guard let c = client else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.subscribeEvent(roomID: roomID, onEvent: onEvent)
                return
            }
            return
        }
        
        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            if mqttSync({ c.isConnect }) {
                // subcribe user token to get new comment
                if !mqttSync({ c.subscribe(endpoint: .roomEvent(roomID: roomID)) }) {
                    self.appendPendingSubscribeTopic(.roomEvent(roomID: roomID))
                    QiscusLogger.errorPrint("failed to subscribe room Event, then queue in pending")
                }else {
                    self.roomEvents[roomID] = onEvent
                }
            }else{
                DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                    self.subscribeEvent(roomID: roomID, onEvent: { (roomEvent) in
                        self.roomEvents[roomID] = onEvent
                    })
                }
            }
        }
        
    }
    
    func unsubscribeEvent(roomID: String) {
        guard currentCapabilities.customEventsEnabled else { return }
        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if self.roomEvents.count == 0 {
                    return
                }
                
                guard let c = self.client else {
                    return
                }
                
                if self.roomEvents.removeValue(forKey: roomID) != nil{
                    // unsubcribe room event
                    self.mqttAsync { c.unsubscribe(endpoint: .roomEvent(roomID: roomID)) }
                }
            }
        }
       
    }
    
    func publishEvent(roomID: String, payload: [String : Any]) -> Bool {
        guard currentCapabilities.customEventsEnabled else { return false }
        guard let c = client else {
            return false
        }

        if ConfigManager.shared.isEnableDisableRealtimeManually == true {
            if mqttSync({ c.publish(endpoint: .roomEvent(roomID: roomID, payload: payload.dict2json())) }) {
                return true //
            }else {
                return false
            }
        }else{
            return false
        }


    }
    
    // util
    func toDictionary(text : String) -> [String: Any]? {
        if let data = text.data(using: .utf8) {
            do {
                return try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
            } catch {
                print("error parsing \(error.localizedDescription)")
            }
        }
        return nil
    }
}

extension RealtimeManager: QiscusRealtimeDelegate {
    func didReceiveRoomDelete(roomID: String, data: String){
        guard let payload = toDictionary(text: data) else { return }
        if let room = QiscusCore.database.room.find(id: roomID) {
            _ = QiscusCore.database.comment.clear(inRoom: room.id, timestamp: nil)
        }
    }
    func didReceiveRoomEvent(roomID: String, data: String) {
        guard let payload = toDictionary(text: data) else { return }
        guard let postEvent = roomEvents[roomID] else { return }
        let event = RoomEvent(sender: payload["sender"] as? String ?? "", data: payload["data"] as? [String : Any] ?? ["":""])
        postEvent(event)
    }
    
    func didReceiveUser(userEmail: String, isOnline: Bool, timestamp: String) {
        QiscusEventManager.shared.gotEvent(email: userEmail, isOnline: isOnline, timestamp: timestamp)
    }

    func didReceiveMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String) {
        self.updateMessageStatus(roomId: roomId, commentId: commentId, commentUniqueId: commentUniqueId, Status: Status, userEmail: userEmail, sourceMqtt: true)
    }
    
    func updateMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String, sourceMqtt: Bool = true) {
        guard let _comment = QiscusCore.database.comment.find(uniqueId: commentUniqueId) else { return }
        var _status : CommentStatus? = nil
        switch Status {
        case .deleted:
            _status  = .deleted
            // delete from local
            _comment.status = .deleted
            _comment.isDeleted  = true
            _ = QiscusCore.database.comment.delete(_comment)
            break
        case .delivered:
            _status  = .delivered
            break
        case .read:
            _status  = .read
            break
        }
        // check convert status
        guard let status = _status else { return }
        if status == .deleted { return }
        if let room = QiscusCore.database.room.find(id: roomId) {
            // very tricky, need to review v3, calculating comment status in backend for group rooms
            if let comments = QiscusCore.database.comment.find(roomId: roomId) {
                guard let user = QiscusCore.getProfile() else {
                    return
                }
                
                guard let comment = QiscusCore.database.comment.find(id: commentId) else{
                    return
                }
                
                if room.type == .single {
                    if user.email.lowercased() == userEmail.lowercased(){
                        return
                    }
                    // compare current status
                    if comment.status.intValue < status.intValue {
                        // update all my comment status
                        comments.forEach { (c) in
                            // check lastStatus and compare
                            if c.status.intValue < status.intValue {
                                let new = c
                                // update comment
                                new.status = status
                                QiscusCore.database.comment.save([new])
                                QiscusCore.eventManager.gotMessageStatus(comment: new) // patch hard update
                            }
                            
                        }
                    }
                }else if room.type == .group {
                    guard let participants = room.participants else {
                        QiscusCore.network.getRoomById(roomId: room.id, onSuccess: { (room, comments) in
                            // save room
                            if let comments = comments {
                                room.lastComment = comments.first
                            }
                            
                            QiscusCore.database.room.save([room])
                            
                            // save comments
                            var c = [CommentModel]()
                            if let _comments = comments {
                                // save comments
                                QiscusCore.database.comment.save(_comments)
                                c = _comments
                            }
                            
                            return
                        }) { (error) in
                            return
                        }
                        
                        return
                    }
                    
                    switch Status {
                    case .delivered:
                        if let commentID = Int(commentId){
                            if userEmail != user.email {
                                // check if userEmail not me, update all
                                for participant in participants{
                                    participant.lastCommentReceivedId = commentID
                                    QiscusCore.database.member.save([participant], roomID: roomId)
                                }
                            }else{
                                // else userEmail is me, just update participant me
                                for participant in participants{
                                    if participant.email == user.email {
                                        participant.lastCommentReceivedId = commentID
                                        QiscusCore.database.member.save([participant], roomID: roomId)
                                    }
                                }
                            }
                        }
                        break
                    case .read:
                        if let commentID = Int(commentId){
                            if sourceMqtt == true {
                                if userEmail != user.email {
                                    // check if userEmail not me, update all
                                    for participant in participants{
                                        participant.lastCommentReadId = commentID
                                        participant.lastCommentReceivedId = commentID
                                        QiscusCore.database.member.save([participant], roomID: roomId)
                                    }
                                }else{
                                   // else userEmail is me, just update participant me
                                    for participant in participants{
                                        if participant.email == user.email {
                                            participant.lastCommentReadId = commentID
                                            participant.lastCommentReceivedId = commentID
                                            QiscusCore.database.member.save([participant], roomID: roomId)
                                        }
                                    }
                                }
                            }else{
                                if userEmail != comment.userEmail {
                                    // check if userEmail not same with sender
                                    for participant in participants{
                                        participant.lastCommentReadId = commentID
                                        participant.lastCommentReceivedId = commentID
                                        QiscusCore.database.member.save([participant], roomID: roomId)
                                    }

                                }else if user.email == comment.userEmail {
                                    // check if sender is me
                                    for participant in participants{
                                        if participant.email == userEmail {
                                            participant.lastCommentReadId = commentID
                                            participant.lastCommentReceivedId = commentID
                                            QiscusCore.database.member.save([participant], roomID: roomId)
                                        }
                                    }
                                } else if userEmail != comment.userEmail {
                                    //check if userEmail not same with comment sender
                                    for participant in participants{
                                        participant.lastCommentReadId = commentID
                                        participant.lastCommentReceivedId = commentID
                                        QiscusCore.database.member.save([participant], roomID: roomId)
                                    }
                                }
                            }
                        }
                        break
                    case .deleted:
                        break
                    }
                    
                    var readUser = [MemberModel]()
                    var deliveredUser = [MemberModel]()
                    var sentUser = [MemberModel]()
                    
                    if let room = QiscusCore.database.room.find(id: roomId){
                        for participant in room.participants!{
                            if let commentID = Int(commentId){
                                if participant.lastCommentReadId == commentID{
                                    readUser.append(participant)
                                }else if (participant.lastCommentReceivedId == commentID){
                                    deliveredUser.append(participant)
                                }else{
                                    sentUser.append(participant)
                                }
                            }
                            
                        }
                    
                        if(readUser.count == room.participants?.count){
                            if comment.status.intValue < status.intValue {
                                // update all my comment status
                                comments.forEach { (c) in
                                    // check lastStatus and compare
                                    if c.status.intValue < status.intValue {
                                        let new = c
                                        // update comment
                                        new.status = .read
                                        QiscusCore.database.comment.save([new])
                                        QiscusCore.eventManager.gotMessageStatus(comment: new)
                                    }
                                    
                                }
                            }

                        }else{
                            if comment.status.intValue < status.intValue && userEmail.lowercased() !=  user.email.lowercased(){
                                // update all my comment status
                                comments.forEach { (c) in
                                    // check lastStatus and compare
                                    if c.status.intValue < status.intValue {
                                        let new = c
                                        // update comment
                                        new.status = .delivered
                                        QiscusCore.database.comment.save([new])
                                        QiscusCore.eventManager.gotMessageStatus(comment: new)
                                    }
                                    
                                }
                            }

                        }
                    }
                }else {
                    // ignore for channel
                }
            }
        }
    }
    
    func didReceiveMessage(data: String) {
        let json = ApiResponse.decode(string: data)
        let comment = CommentModel(json: json)
        
        //check comment in db
        if let commentDB = QiscusCore.database.comment.find(id: comment.roomId){
            //ignored for status sent from my self / after postComment
        }else{
            DispatchQueue.global(qos: .background).sync {
                QiscusCore.database.comment.save([comment])
            }
        }
        
        
    }
    
    func didReceiveUpdatedMessage(data: String) {
        let json = ApiResponse.decode(string: data)
        let comment = CommentModel(json: json)
        
        //check comment in db
        QiscusCore.database.comment.save([comment], publishEvent: true, isUpdateMessage: true)

    }
    
    func didReceiveUser(typing: Bool, roomId: String, userEmail: String) {
        QiscusEventManager.shared.gotTyping(roomID: roomId, user: userEmail, value: typing)
        
       //typing event from outside room
        if let room = QiscusCore.database.room.find(id: roomId) {
            guard let member = QiscusCore.database.member.find(byEmail: userEmail) else { return }
            guard let postTyping = roomTypings[roomId] else { return }
            let typing = RoomTyping(roomID: roomId, user: member, typing: typing)
            postTyping(typing)
        }
        
    }
    
    
    func didReceiveUserAI(roomId: String, data: String) {
        let json = ApiResponse.decode(string: data)
        
        let userID = json["sender_id"].string ?? ""
        let senderName = json["sender_name"].string ?? ""
        let textMessage = json["text"].string ?? ""
        let statusTyping = json["status"].string ?? "0"
        var boolTyping = false
        if statusTyping == "0" {
            boolTyping = false
        }else{
            boolTyping = true
        }
        QiscusEventManager.shared.gotTypingAI(roomID: roomId, user: userID, value: boolTyping, textMessage: textMessage, senderName : senderName)
        
       //typing event from outside room
        if let room = QiscusCore.database.room.find(id: roomId) {
            guard let member = QiscusCore.database.member.find(byEmail: userID) else { return }
            guard let postTyping = roomTypings[roomId] else { return }
            let typing = RoomTyping(roomID: roomId, user: member, typing: boolTyping)
            postTyping(typing)
        }
    }
    
    
    func connectionState(change state: QiscusRealtimeConnectionState) {
        let caps = currentCapabilities
        // stale callback from MQTT after the mode moved to phoenix only
        guard caps.connectsMQTT else { return }
        if state == .connected {
            locked {
                mqttConnectedSinceConnect = true
                failedConnectsWithLogin = 0
            }
        }
        if caps.connectsPhoenix {
            // `both`: Phoenix owns the reported connection state, MQTT only keeps presence and custom events
            QiscusLogger.debugPrint("Qiscus MQTT (presence/events) connection state \(state.rawValue)")
            if state == .connected {
                // the MQTT retry budget is MQTT's own: only an MQTT connect resets it
                QiscusCore.reconnectCounter = 0
                // a new client (retryConnect -> setup) or a clean session reconnect has none of
                // the old subscriptions, and the app gets no onConnected here (Phoenix owns it)
                if RealtimeManagerRules.resubscribesTrackedTopicsOnMQTTConnect(capabilities: caps) {
                    mqttResubscribeAfterCompanionConnect()
                }
                publishPresenceIfActive()
                resumePendingSubscribeTopic()
            }
            return
        }
        handleConnectionState(change: state, fromMQTT: true)
    }

    /// `both`: the MQTT companion (re)connected. Subscribes again what it carries: the
    /// channel room comment topics and room participants' presence (tracked rooms), the
    /// presence subscriptions and the custom room event subscriptions, plus the receiving topics
    /// still held for a Phoenix that has not joined user:me yet (a new MQTT client or a clean
    /// session lost them). Re-subscribing a topic that is still subscribed is harmless.
    private func mqttResubscribeAfterCompanionConnect() {
        guard ConfigManager.shared.isEnableDisableRealtimeManually == true else { return }
        // a late .connected of a replaced client: the current one is not connected yet and
        // subscribes again on its own .connected
        guard let c = client, mqttSync({ c.isConnect }) else { return }
        if let held = locked({ heldMQTTMessageTopics }) {
            mqttSubscribeMessageTopics(held, client: c)
        }
        let caps = currentCapabilities
        if caps.presenceEnabled {
            let users: [String] = locked { Array(presenceUsers) }
            for userId in users {
                if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: userId)) }) {
                    appendPendingSubscribeTopic(.onlineStatus(user: userId))
                }
            }
        }
        if caps.customEventsEnabled {
            let eventRooms: [String] = mqttSync { Array(roomEvents.keys) }
            for roomId in eventRooms {
                if !mqttSync({ c.subscribe(endpoint: .roomEvent(roomID: roomId)) }) {
                    appendPendingSubscribeTopic(.roomEvent(roomID: roomId))
                }
            }
        }
        // also drains the pending queue
        mqttResubscribeTrackedRooms()
    }

    private func publishPresenceIfActive() {
        DispatchQueue.main.async {
            let stateApp = UIApplication.value(forKeyPath: #keyPath(UIApplication.shared)) as! UIApplication
            let state = stateApp.applicationState

            if state == .active {
                // foreground
                QiscusCore.shared.publishOnlinePresence(isOnline: true)
            }
        }
    }

    /// The reported connection state of the primary transport (MQTT in mqtt mode, Phoenix otherwise).
    /// `fromMQTT`: the report comes from the MQTT client (only then the MQTT retry budget resets).
    fileprivate func handleConnectionState(change state: QiscusRealtimeConnectionState, fromMQTT: Bool) {
        QiscusLogger.debugPrint("Qiscus realtime connection state \(state.rawValue)")

        if state == .connecting {
            QiscusEventManager.shared.connectionDelegate?.onReconnecting()
        }
        
        self.state = state
        if let state : QiscusConnectionState = QiscusConnectionState(rawValue: state.rawValue) {
            QiscusEventManager.shared.connectionDelegate?.connectionState(change: state)
        }
        
        switch state {
        case .connected:
            // Phoenix connecting says nothing about the MQTT broker: in `both` the MQTT retries
            // must stay bounded while Phoenix is up
            if RealtimeManagerRules.resetsMQTTReconnectCounter(connectedByMQTT: fromMQTT) {
                QiscusCore.reconnectCounter = 0
            }
            ConfigManager.shared.isConnectedMqtt = true
            QiscusLogger.debugPrint("Qiscus realtime connected")
            // presence is MQTT only: published here when MQTT is the primary transport,
            // in `both` mode when the MQTT companion connects, never in phoenix mode
            if !currentCapabilities.connectsPhoenix {
                publishPresenceIfActive()
            }
            resumePendingSubscribeTopic()
            QiscusEventManager.shared.connectionDelegate?.onConnected()
            
            break
        case .disconnected:
            QiscusLogger.debugPrint("Qiscus realtime disconnected")
            QiscusCore.heartBeat?.resume()
            break
        default:
            break
        }
    }
    
    
    /// Shared by MQTT and Phoenix: records the disconnect and tells the connection delegate.
    fileprivate func notifyDisconnected(withError err: Error?, module: String) {
        ConfigManager.shared.isConnectedMqtt = false
        if let error = err{
            QiscusEventManager.shared.connectionDelegate?.onDisconnected(withError: QError(message: error.localizedDescription))
            if QiscusCore.hasSetupUser(){
                if QiscusCore.enableEventReport == true && eventReportDue(module: module) {
                    QiscusCore.network.event_report(moduleName: module, event: "DISCONNECTED", message: error.localizedDescription, onSuccess: { (success) in
                        //success send report
                    }) { (error) in
                        QiscusLogger.debugPrint(error.message)
                    }
                }
            }
        }else{
             QiscusEventManager.shared.connectionDelegate?.onDisconnected(withError: nil)
        }
    }

    /// MQTT reports are unchanged (its retries are bounded); Phoenix retries without a cap in
    /// phoenix mode, so its reports are capped (RealtimeManagerRules.phoenixEventReportInterval).
    private func eventReportDue(module: String) -> Bool {
        guard module == "Phoenix" else { return true }
        let now = Date().timeIntervalSince1970
        return locked {
            guard RealtimeManagerRules.phoenixEventReportDue(now: now, lastReport: lastPhoenixEventReportAt) else { return false }
            lastPhoenixEventReportAt = now
            return true
        }
    }

    func disconnect(withError err: Error?){
        let caps = currentCapabilities
        // stale callback from MQTT after the mode moved to phoenix only
        guard caps.connectsMQTT else { return }
        let (neverConnected, failedConnects): (Bool, Int) = locked {
            let never = !mqttConnectedSinceConnect
            mqttConnectedSinceConnect = true
            if never { failedConnectsWithLogin += 1 }
            return (never, failedConnectsWithLogin)
        }
        if RealtimeManagerRules.mqttLoginRefused(neverConnected: neverConnected, error: err, failedConnects: failedConnects)
            && QiscusCore.clearPerUserMqttLogin() {
            // the broker refused the per-user login (token reset, login revoked): the reconnect
            // below asks mqtt_config for a new one
            locked { failedConnectsWithLogin = 0 }
            QiscusLogger.debugPrint("MQTT login refused: asking mqtt_config again on the next connect")
        }
        // in `both` mode Phoenix owns the reported state, MQTT only retries its own connection
        if !caps.connectsPhoenix {
            notifyDisconnected(withError: err, module: "MQTT")
        }

        if QiscusCore.hasSetupUser(){
            if QiscusCore.enableRealtime == true && ConfigManager.shared.isEnableDisableRealtimeManually == true{
                
                // bounded in every mode: in `both` only an MQTT connect resets the counter
                if !RealtimeManagerRules.mayReconnectMQTT(attempts: QiscusCore.reconnectCounter) {
                    //stop call reconnect
                    return
                }else{
                    QiscusCore.retryConnect { (success) in
                        if success == true{
                            if let user = QiscusCore.getProfile() {
                                let periode = RealtimeManagerRules.mqttReconnectDelaySeconds(attempts: QiscusCore.reconnectCounter)
                               
                                let when = DispatchTime.now() + DispatchTimeInterval.seconds(periode)
                                
                                DispatchQueue.main.asyncAfter(deadline: when, execute: {
                                    // connect qiscus realtime server
                                    QiscusCore.reconnectCounter += 1
                                    QiscusCore.realtime.reconnectAfterDisconnect(username: user.email, password: user.token)
                                    QiscusLogger.debugPrint("try reconnect Qiscus realtime with server realtime from lb \(QiscusLogger.getDateTime())")
                
                                })
                            }
                        }
                    }
                }
            }
        }
    }

}


// MARK: - Phoenix transport (mqtt | both | phoenix)

extension RealtimeManager {

    /// True while `generation` is the live Phoenix client; events of a torn down client are dropped.
    fileprivate func isCurrentPhoenixGeneration(_ generation: Int) -> Bool {
        return locked { phoenixGeneration == generation && phoenix != nil }
    }

    // MARK: connect / tear down

    fileprivate func connectPhoenix(username: String, userToken: String) {
        guard ConfigManager.shared.isEnableDisableRealtimeManually == true else {
            ConfigManager.shared.isConnectedMqtt = false
            return
        }
        // effective switch, not the raw enable_realtime: the server sends false for every
        // "phoenix" app, which must not block Phoenix (QiscusCore.isRealtimeEnabled)
        let urlString = QiscusCore.realtimeURL
        guard QiscusCore.isRealtimeEnabled,
              QiscusRealtimeTransportMode.isValidRealtimeURL(urlString),
              let url = URL(string: urlString) else {
            // phoenix with an empty/invalid url, or both with realtime off: no realtime, the
            // heartbeat /sync polls. Never MQTT here (the broker is disabled for phoenix apps).
            QiscusLogger.errorPrint("realtime is off or the realtime url is invalid, Phoenix not connected")
            if tearDownPhoenix() {
                markPhoenixStateDisconnected()
            }
            ConfigManager.shared.isConnectedMqtt = false
            QiscusCore.heartBeat?.resume()
            return
        }
        // fallback to MQTT only where the broker is live (`both`); in `phoenix` keep
        // reconnecting with backoff while the heartbeat /sync covers the gap
        let allowsFallback = RealtimeTransportSelector.allowsFallback(for: currentMode)

        // a new url, another user or a refreshed user token needs a new client (user:me is bound
        // to the user token), rooms are rejoined below
        let key = RealtimeManagerRules.phoenixClientKey(url: urlString, email: username, userToken: userToken)
        let stale: QiscusPhoenix? = locked {
            guard phoenix != nil, phoenixKey != key else { return nil }
            let old = phoenix
            phoenix = nil
            phoenixForwarder = nil
            phoenixKey = nil
            phoenixGeneration += 1
            return old
        }
        if let stale = stale {
            stale.clearRooms()
            stale.disconnect()
            // the old client's .disconnected is dropped (generation bumped): report it here and
            // let the heartbeat /sync cover the gap until the new client's user:me join (which
            // runs a /sync, phoenixUserChannelJoined)
            markPhoenixStateDisconnected()
            QiscusCore.heartBeat?.resume()
        }

        var created = false
        let p: QiscusPhoenix = locked {
            if let existing = phoenix { return existing }
            phoenixGeneration += 1
            let forwarder = PhoenixEventForwarder(manager: self, generation: phoenixGeneration)
            let client = QiscusPhoenix(socketURL: url,
                                       userEmail: username,
                                       socketTokenProvider: RealtimeManager.socketTokenProvider(),
                                       roomTokenProvider: RealtimeManager.roomTokenProvider())
            // same handlers as MQTT (through the forwarder, which adds the stale-client check)
            client.delegate = forwarder
            client.phoenixDelegate = forwarder
            phoenix = client
            phoenixForwarder = forwarder
            phoenixKey = key
            created = true
            return client
        }
        // set on every connect: a both <-> phoenix switch keeps the same client
        p.allowsFallback = allowsFallback
        if created {
            rejoinPhoenixRooms(p)
        }
        p.connect()
    }

    /// Drops the Phoenix client with its rooms. The rooms stay known in `subscribedRooms`.
    /// Returns true when a client was dropped. Its later events (also its .disconnected)
    /// are dropped, so the caller sets the state when Phoenix owned it.
    @discardableResult
    fileprivate func tearDownPhoenix() -> Bool {
        let old: QiscusPhoenix? = locked {
            let old = phoenix
            phoenix = nil
            phoenixForwarder = nil
            phoenixKey = nil
            phoenixGeneration += 1
            return old
        }
        guard let p = old else { return false }
        p.clearRooms()
        p.disconnect()
        return true
    }

    private func rejoinPhoenixRooms(_ p: QiscusPhoenix) {
        // typing subscriptions made while MQTT was active also need their room on Phoenix
        let typingIds = Array(roomTypings.keys)
        let ids: [String] = locked {
            typingIds.forEach { typingOnlyRooms.insert($0) }
            // channel rooms are not joined (see RealtimeTransportSelector.joinsPhoenixRoom)
            return Array(phoenixRoomIdsLocked()).sorted()
        }
        for roomId in ids {
            if !p.joinRoom(roomId: roomId) {
                QiscusLogger.errorPrint("failed to join Phoenix room \(roomId), room limit reached")
            }
        }
    }

    // MARK: token providers (called by the Phoenix client for every connect / join)

    private static func socketTokenProvider() -> QiscusPhoenixSocketTokenProvider {
        return { completion in
            QiscusCore.network.getRealtimeToken(onSuccess: { token in
                completion(.success(token))
            }, onError: { error, statusCode in
                // 404: the app left phoenix / both, /config tells where to (throttled)
                if RealtimeManagerRules.socketTokenStatusNeedsConfigReload(statusCode) {
                    QiscusCore.realtime.requestConfigReload(trigger: .socketTokenNotFound)
                }
                completion(.failure(RealtimeTokenError.request(error.message)))
            })
        }
    }

    private static func roomTokenProvider() -> QiscusPhoenixRoomTokenProvider {
        return { roomId, completion in
            QiscusCore.network.getRealtimeRoomToken(roomId: roomId, onSuccess: { token in
                completion(.success(token))
            }, onError: { error in
                completion(.failure(RealtimeTokenError.request(error.message)))
            })
        }
    }

    // MARK: config reload / transport switch / fallback

    /// Call after /config was (re)loaded: forgets a previous fallback and moves the live
    /// connections to the mode the config asks for.
    func configReloaded() {
        locked {
            fellBackToMQTT = false
            // fallback (and its backoff) only exists in `both`: another transport starts it over
            if RealtimeManagerRules.resetsFallbackBackoffOnConfig(configuredMode: QiscusCore.realtimeTransport) {
                resetFallbackBackoffLocked()
            }
        }
        reselectTransport()
    }

    /// Fallback retry backoff back to its first interval; a scheduled tick is dropped
    /// (generation bump) so the next fallback schedules a fresh one. Call inside `locked`.
    private func resetFallbackBackoffLocked() {
        fallbackCount = 0
        fallbackReloadGeneration += 1
        fallbackReloadPending = false
    }

    /// Moves the live connections to the effective mode when it differs from what connect()
    /// brought up (or the Phoenix url changed). MQTT <-> Phoenix: the old transport is
    /// disconnected, the new one connected, and the rooms are rejoined / resubscribed.
    ///
    /// Transitions (sdk-api allows only mqtt <-> both <-> phoenix, plus the both -> mqtt fallback):
    /// - mqtt -> both: Phoenix connects; MQTT keeps its receiving topics until Phoenix's user:me
    ///   join and unsubscribes them then (not channel rooms). Right away when Phoenix will not
    ///   connect (realtime off).
    /// - both -> mqtt: Phoenix is torn down, the already connected MQTT explicitly subscribes
    ///   comment / update / notification and the topics of every tracked room.
    /// - both -> phoenix: MQTT is disconnected (connect() releases it).
    /// - phoenix -> both: a fresh MQTT client (the broker was disabled) for presence, custom
    ///   events, typing publish and channel rooms.
    /// A /sync runs after every switch.
    fileprivate func reselectTransport(mqttClientRefreshed: Bool = false) {
        let plan: (old: QiscusRealtimeTransportMode, new: QiscusRealtimeTransportMode)? = locked {
            guard wantsConnection, !isStopped, let old = activeMode else { return nil }
            let new = configuredEffectiveMode()
            if old == new && !phoenixNeedsReconcileLocked(for: new) { return nil }
            return (old, new)
        }
        guard let plan = plan, let user = QiscusCore.getProfile() else { return }

        let oldCaps = RealtimeTransportSelector.capabilities(for: plan.old)
        let newCaps = RealtimeTransportSelector.capabilities(for: plan.new)

        // MQTT was not used (phoenix): its client points at the disabled broker
        // ("realtime-disabled.invalid"). Refresh it like the MQTT reconnect path does
        // (load balancer + setup) before connecting, then come back here.
        if !mqttClientRefreshed && newCaps.connectsMQTT && !oldCaps.connectsMQTT && QiscusCore.enableRealtime {
            QiscusCore.retryConnect { [weak self] _ in
                DispatchQueue.main.async {
                    self?.reselectTransport(mqttClientRefreshed: true)
                }
            }
            return
        }
        QiscusLogger.debugPrint("realtime transport \(plan.old.rawValue) -> \(plan.new.rawValue)")

        // mqtt -> both: Phoenix takes over receiving. MQTT keeps those topics until Phoenix's
        // user:me join proves it works (phoenixUserChannelJoined unsubscribes them), so a network
        // that blocks websockets (fallback retry) is never left with polling only. A comment that
        // arrives on both in the short overlap is stored once (same unique id in the local db).
        switch RealtimeManagerRules.mqttMessageTopicsOnSwitch(old: oldCaps, new: newCaps,
                                                              phoenixWillConnect: phoenixWillConnect()) {
        case .holdUntilPhoenixJoin:
            let topics = currentMQTTMessageTopics()
            locked {
                heldMQTTMessageTopics = heldMQTTMessageTopics.map { $0.merged(with: topics) } ?? topics
            }
        case .unsubscribeNow:
            // Phoenix will not connect (realtime off / switched off manually): nothing to wait for
            mqttUnsubscribeMessageTopics(currentMQTTMessageTopics())
        case .unchanged:
            break
        }

        // brings the new mode up and releases the transport it does not use
        connect(username: user.email, password: user.token)

        if newCaps.connectsMQTT && newCaps.mqttReceivesMessages && !oldCaps.mqttReceivesMessages && oldCaps.connectsMQTT {
            // both -> mqtt (switch or fallback): MQTT is already connected, so connect() does not
            // run a fresh connect + pending drain. Subscribe the receiving topics explicitly
            // (queued in pending when the subscribe fails, drained below / on connect).
            subcribeCommentUpdateComemntNotification()
        }
        if newCaps.connectsMQTT {
            // topics MQTT newly owns (both -> mqtt), presence and channel rooms (phoenix -> both)
            mqttResubscribeTrackedRooms()
        }

        // the connected flag follows the transport that now owns the reported state
        if newCaps.connectsPhoenix {
            // Phoenix owns it, usually not connected yet right after a switch
            let current: QiscusPhoenix? = locked { phoenix }
            ConfigManager.shared.isConnectedMqtt = current?.isConnected ?? false
        } else if let c = client, mqttSync({ c.isConnect }) {
            // both -> mqtt: MQTT was already connected, its state was not reported while Phoenix owned it
            handleConnectionState(change: .connected, fromMQTT: true)
        } else {
            // MQTT still connecting: poll until its connected callback
            ConfigManager.shared.isConnectedMqtt = false
        }
        if !ConfigManager.shared.isConnectedMqtt {
            QiscusCore.heartBeat?.resume()
        }

        // nothing sent while switching is lost
        QiscusCore.worker.resyncNow()
    }

    /// Same mode, but the Phoenix client does not match what the config asks for: realtime
    /// was switched on/off, or the realtime url changed.
    private func phoenixNeedsReconcileLocked(for mode: QiscusRealtimeTransportMode) -> Bool {
        guard RealtimeTransportSelector.capabilities(for: mode).connectsPhoenix else { return false }
        let url = QiscusCore.realtimeURL
        let wanted = QiscusCore.isRealtimeEnabled && QiscusRealtimeTransportMode.isValidRealtimeURL(url)
        guard wanted else { return phoenix != nil }
        guard let key = phoenixKey else { return true }
        return !key.hasPrefix(url + "|")
    }

    /// Whether connectPhoenix would bring a Phoenix client up (same gates, url validity aside:
    /// `both` with an invalid url is already mqtt in the effective mode).
    private func phoenixWillConnect() -> Bool {
        return ConfigManager.shared.isEnableDisableRealtimeManually == true && QiscusCore.isRealtimeEnabled
    }

    /// The MQTT receiving topics of the current user and the tracked rooms. Main queue (roomTypings).
    private func currentMQTTMessageTopics() -> MQTTMessageTopics {
        let roomIds: Set<String> = locked {
            Set(subscribedRooms.values.filter { $0.room.type != .channel }.map { $0.room.id })
        }
        var tokens = Set<String>()
        if let token = QiscusCore.getUserData()?.token, !token.isEmpty {
            // the id the user topics use: realtime_id, or the token (mode "old")
            tokens.insert(locked { subscribedUserTopicId } ?? userTopicId(token: token))
        }
        return MQTTMessageTopics(tokens: tokens, roomIds: roomIds, typingRoomIds: Set(roomTypings.keys))
    }

    /// MQTT stops receiving messages (mqtt -> both, once Phoenix joined user:me): unsubscribe the
    /// comment / notification / room status / typing topics and drop them from the pending queue
    /// so they are not subscribed later. Channel room topics stay: the gateway does not forward
    /// them, MQTT keeps receiving them.
    private func mqttUnsubscribeMessageTopics(_ topics: MQTTMessageTopics) {
        pendingSubscribeTopicLock.lock()
        pendingSubscribeTopic.removeAll { topic in
            switch topic {
            case .comment, .updateComment, .notification, .delivery, .read, .typing, .typingAI:
                return true
            case .onlineStatus, .roomEvent, .roomChannel:
                return false
            }
        }
        pendingSubscribeTopicLock.unlock()

        guard let c = client else { return }
        mqttAsync {
            for token in topics.tokens {
                c.unsubscribe(endpoint: .comment(token: token))
                c.unsubscribe(endpoint: .updateComment(token: token))
                c.unsubscribe(endpoint: .notification(token: token))
            }
            for roomId in topics.roomIds {
                c.unsubscribe(endpoint: .delivery(roomID: roomId))
                c.unsubscribe(endpoint: .read(roomID: roomId))
                c.unsubscribe(endpoint: .typing(roomID: roomId))
                c.unsubscribe(endpoint: .typingAI(roomID: roomId))
            }
            for roomId in topics.typingRoomIds {
                c.unsubscribe(endpoint: .typing(roomID: roomId))
            }
        }
    }

    /// Subscribes held receiving topics again on a (re)connected MQTT companion of `both`;
    /// a failed subscribe is queued in pending (drained by the caller).
    private func mqttSubscribeMessageTopics(_ topics: MQTTMessageTopics, client c: QiscusRealtime) {
        var endpoints = [RealtimeSubscribeEndpoint]()
        for token in topics.tokens {
            endpoints.append(.comment(token: token))
            endpoints.append(.updateComment(token: token))
            endpoints.append(.notification(token: token))
        }
        for roomId in topics.roomIds {
            endpoints.append(.delivery(roomID: roomId))
            endpoints.append(.read(roomID: roomId))
            endpoints.append(.typing(roomID: roomId))
            endpoints.append(.typingAI(roomID: roomId))
        }
        for roomId in topics.typingRoomIds where !topics.roomIds.contains(roomId) {
            endpoints.append(.typing(roomID: roomId))
        }
        for endpoint in endpoints {
            if !mqttSync({ c.subscribe(endpoint: endpoint) }) {
                appendPendingSubscribeTopic(endpoint)
            }
        }
    }

    /// Subscribes the MQTT topics (as allowed by the current mode) for every known room.
    /// Re-subscribing a topic that is already subscribed is harmless.
    private func mqttResubscribeTrackedRooms() {
        let entries: [SubscribedRoom] = locked { Array(subscribedRooms.values) }
        // a room without participants has no presence to subscribe, and in mqttSubscribeRooms it
        // would end the loop early (guard ... return), skipping the rooms after it
        let hasPresence: (SubscribedRoom) -> Bool = { $0.withOnlineStatus && $0.room.participants != nil }
        let withStatus = entries.filter { hasPresence($0) }.map { $0.room }
        let withoutStatus = entries.filter { !hasPresence($0) }.map { $0.room }
        if !withStatus.isEmpty {
            mqttSubscribeRooms(rooms: withStatus, withOnlineStatus: true)
        }
        if !withoutStatus.isEmpty {
            mqttSubscribeRooms(rooms: withoutStatus, withOnlineStatus: false)
        }
        // typing subscriptions made while Phoenix received typing
        if currentCapabilities.mqttReceivesMessages,
           ConfigManager.shared.isEnableDisableRealtimeManually == true,
           let c = client {
            for roomId in Array(roomTypings.keys) {
                if !mqttSync({ c.subscribe(endpoint: .typing(roomID: roomId)) }) {
                    appendPendingSubscribeTopic(.typing(roomID: roomId))
                }
            }
        }
        resumePendingSubscribeTopic()
    }

    // MARK: Phoenix events (always on the main queue, already checked against the live client)

    fileprivate func phoenixConnectionStateChanged(_ state: QiscusRealtimeConnectionState) {
        if state == .disconnected {
            ConfigManager.shared.isConnectedMqtt = false
        }
        handleConnectionState(change: state, fromMQTT: false)
    }

    fileprivate func phoenixDisconnected(withError err: Error?) {
        // no manual reconnect here: the Phoenix client reconnects by itself
        notifyDisconnected(withError: err, module: "Phoenix")
    }

    fileprivate func phoenixUserChannelJoined() {
        // Phoenix works: the fallback retry starts again from its first interval, and MQTT
        // leaves the receiving topics it kept since mqtt -> both (see reselectTransport)
        let toUnsubscribe: MQTTMessageTopics? = locked {
            resetFallbackBackoffLocked()
            let current = heldMQTTMessageTopics
            heldMQTTMessageTopics = nil
            guard RealtimeManagerRules.unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: current != nil,
                                                                               activeMode: activeMode) else { return nil }
            return current
        }
        if let topics = toUnsubscribe {
            // also rooms / typing subscribed during the overlap: unsubscribing a topic MQTT does
            // not have is harmless
            mqttUnsubscribeMessageTopics(topics.merged(with: currentMQTTMessageTopics()))
        }
        QiscusCore.worker.resyncNow()
    }

    fileprivate func phoenixResyncRequested() {
        QiscusCore.worker.resyncNow()
    }

    fileprivate func phoenixTransportChanged(transport: String?) {
        // the payload value is only a hint, /config is the source of truth
        requestConfigReload(trigger: .transportChanged)
    }

    /// Single entry point of every /config reload (transport_changed, foreground, socket token
    /// 404, periodic while fallen back), throttled by RealtimeManagerRules.configReloadDecision.
    /// A cycle makes up to `configReloadMaxAttempts` attempts `configReloadRetryDelay` apart. A
    /// failed attempt keeps the current config and connections (QiscusCore.reloadRealtimeConfig
    /// only applies a successful answer); a successful one applies it and calls configReloaded(),
    /// which clears a fallback and moves the connections only when the mode / url changed.
    /// Thread safe.
    func requestConfigReload(trigger: RealtimeManagerRules.ConfigReloadTrigger) {
        let now = Date().timeIntervalSince1970
        let config = QiscusCore.realtimeConfig
        let attemptId: Int? = locked {
            // not connected (or logged out): connect() reads the config anyway
            guard wantsConnection, !isStopped else { return nil }
            let decision = RealtimeManagerRules.configReloadDecision(
                trigger: trigger,
                now: now,
                lastReloadAt: lastConfigReloadAt,
                inFlight: isReloadingConfig,
                configuredMode: config.transport,
                configFromServer: config.fromServer)
            switch decision {
            case .skip:
                return nil
            case .runAfterCurrent:
                reloadConfigAgain = true
                return nil
            case .start:
                isReloadingConfig = true
                lastConfigReloadAt = now
                configReloadAttemptId += 1
                return configReloadAttemptId
            }
        }
        guard let id = attemptId else { return }
        QiscusLogger.debugPrint("reload realtime config (\(trigger))")
        runConfigReloadAttempt(id: id, attempt: 1)
    }

    private func runConfigReloadAttempt(id: Int, attempt: Int) {
        QiscusCore.reloadRealtimeConfig { [weak self] succeeded in
            self?.configReloadAttemptFinished(id: id, attempt: attempt, succeeded: succeeded)
        }
        // an attempt whose request never answers counts as failed
        DispatchQueue.main.asyncAfter(deadline: .now() + RealtimeManagerRules.configReloadAttemptTimeout) { [weak self] in
            self?.configReloadAttemptFinished(id: id, attempt: attempt, succeeded: false)
        }
    }

    private func configReloadAttemptFinished(id: Int, attempt: Int, succeeded: Bool) {
        enum Next { case retry(Int), again, done }
        let next: Next? = locked {
            // a late answer (after the timeout) or one of a cycle reset by logout
            guard isReloadingConfig, configReloadAttemptId == id else { return nil }
            configReloadAttemptId += 1
            if RealtimeManagerRules.retriesConfigReload(succeeded: succeeded, attempt: attempt) {
                return .retry(configReloadAttemptId)
            }
            isReloadingConfig = false
            if reloadConfigAgain {
                reloadConfigAgain = false
                return .again
            }
            return .done
        }
        switch next {
        case .retry(let nextId)?:
            DispatchQueue.main.asyncAfter(deadline: .now() + RealtimeManagerRules.configReloadRetryDelay) { [weak self] in
                guard let self = self else { return }
                // logout / disconnect while waiting: drop the cycle
                let current: Bool = self.locked {
                    guard self.configReloadAttemptId == nextId, self.isReloadingConfig else { return false }
                    if self.wantsConnection && !self.isStopped { return true }
                    self.isReloadingConfig = false
                    self.reloadConfigAgain = false
                    return false
                }
                guard current else { return }
                self.runConfigReloadAttempt(id: nextId, attempt: attempt + 1)
            }
        case .again?:
            requestConfigReload(trigger: .transportChanged)
        case .done?:
            if !succeeded {
                QiscusLogger.errorPrint("reload realtime config failed \(attempt) times, keeping the current transport")
            }
        case nil:
            break
        }
    }

    /// While `both` fell back to MQTT, reload /config so Phoenix is tried again (a successful
    /// reload clears the fallback), backing off with every fallback:
    /// RealtimeManagerRules.fallbackConfigReloadDelay (10, 20, 40, then 60 min). One tick pending
    /// at a time; logout, a user:me join and a move away from `both` reset it.
    private func scheduleFallbackConfigReload() {
        let tick: (generation: Int, delay: TimeInterval)? = locked {
            guard fellBackToMQTT, !fallbackReloadPending else { return nil }
            fallbackReloadPending = true
            return (fallbackReloadGeneration, RealtimeManagerRules.fallbackConfigReloadDelay(fallbacks: fallbackCount))
        }
        guard let tick = tick else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + tick.delay) { [weak self] in
            self?.fallbackConfigReloadFired(generation: tick.generation)
        }
    }

    private func fallbackConfigReloadFired(generation: Int) {
        let reload: Bool? = locked {
            guard generation == fallbackReloadGeneration else { return nil }
            fallbackReloadPending = false
            guard fellBackToMQTT else { return nil }
            return wantsConnection && !isStopped
        }
        guard let shouldReload = reload else { return }
        if shouldReload {
            requestConfigReload(trigger: .fallbackRetry)
        }
        // still fallen back (reload throttled, failed, or not connected right now): next tick
        scheduleFallbackConfigReload()
    }

    fileprivate func phoenixDidFallback(reason: String) {
        // only `both` has a live MQTT broker to fall back to; in `phoenix` the client is created
        // with allowsFallback = false, so this is a stale event and Phoenix keeps reconnecting
        let shouldFallBack: Bool = locked {
            guard activeMode == .both,
                  RealtimeTransportSelector.allowsFallback(for: QiscusCore.realtimeTransport),
                  !fellBackToMQTT else { return false }
            fellBackToMQTT = true
            fallbackCount += 1
            // the tick a retry left scheduled still has the previous (shorter) delay: drop it so
            // the one scheduled below uses the backed off delay
            fallbackReloadGeneration += 1
            fallbackReloadPending = false
            return true
        }
        guard shouldFallBack else {
            QiscusLogger.errorPrint("Phoenix fallback ignored (mode is not both): \(reason)")
            return
        }
        QiscusLogger.errorPrint("Phoenix fallback to MQTT: \(reason)")
        // effective mode is now mqtt: tears Phoenix down, subscribes the receiving topics on the
        // already connected MQTT and resubscribes the rooms (see reselectTransport)
        reselectTransport()
        // Phoenix is torn down, so no transport_changed can end the fallback: retry it periodically
        scheduleFallbackConfigReload()
    }
}

/// Receives every callback of one Phoenix client. Events are handed to RealtimeManager on the
/// main queue (where the MQTT callbacks arrive) and dropped once that client was torn down,
/// so a late event of an old client cannot disturb the new transport.
final class PhoenixEventForwarder: QiscusRealtimeDelegate, QiscusPhoenixDelegate {
    private weak var manager: RealtimeManager?
    private let generation: Int

    init(manager: RealtimeManager, generation: Int) {
        self.manager = manager
        self.generation = generation
    }

    private func deliver(_ block: @escaping (RealtimeManager) -> Void) {
        let work: () -> Void = { [weak self] in
            guard let self = self, let manager = self.manager,
                  manager.isCurrentPhoenixGeneration(self.generation) else { return }
            block(manager)
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    // MARK: QiscusRealtimeDelegate

    func connectionState(change state: QiscusRealtimeConnectionState) {
        deliver { $0.phoenixConnectionStateChanged(state) }
    }

    func disconnect(withError err: Error?) {
        deliver { $0.phoenixDisconnected(withError: err) }
    }

    func didReceiveUser(userEmail: String, isOnline: Bool, timestamp: String) {
        deliver { $0.didReceiveUser(userEmail: userEmail, isOnline: isOnline, timestamp: timestamp) }
    }

    func didReceiveMessage(data: String) {
        deliver { $0.didReceiveMessage(data: data) }
    }

    func didReceiveUpdatedMessage(data: String) {
        deliver { $0.didReceiveUpdatedMessage(data: data) }
    }

    func didReceiveMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String) {
        deliver { $0.didReceiveMessageStatus(roomId: roomId, commentId: commentId, commentUniqueId: commentUniqueId, Status: Status, userEmail: userEmail) }
    }

    func didReceiveUser(typing: Bool, roomId: String, userEmail: String) {
        deliver { $0.didReceiveUser(typing: typing, roomId: roomId, userEmail: userEmail) }
    }

    func didReceiveUserAI(roomId: String, data: String) {
        deliver { $0.didReceiveUserAI(roomId: roomId, data: data) }
    }

    func didReceiveRoomEvent(roomID: String, data: String) {
        deliver { $0.didReceiveRoomEvent(roomID: roomID, data: data) }
    }

    func didReceiveRoomDelete(roomID: String, data: String) {
        deliver { $0.didReceiveRoomDelete(roomID: roomID, data: data) }
    }

    // MARK: QiscusPhoenixDelegate

    func phoenixUserChannelJoined() {
        deliver { $0.phoenixUserChannelJoined() }
    }

    func phoenixResyncRequested() {
        deliver { $0.phoenixResyncRequested() }
    }

    func phoenixTransportChanged(transport: String?) {
        deliver { $0.phoenixTransportChanged(transport: transport) }
    }

    func phoenixDidFallback(reason: String) {
        deliver { $0.phoenixDidFallback(reason: reason) }
    }
}

/// Pure (network free) decisions of RealtimeManager about the MQTT client and the Phoenix
/// rooms, kept here so they can be unit tested without a connection.
enum RealtimeManagerRules {

    /// MQTT reconnect attempts after a disconnect before giving up (unchanged from mqtt mode).
    static let maxMQTTReconnectAttempts = 20

    /// A /mqtt_config answer may be used only while realtime is running for the token it was
    /// asked with (an answer for user A that lands after logout and login of user B is dropped).
    static func mqttConfigAnswerIsCurrent(stopped: Bool, currentToken: String?, requestToken: String) -> Bool {
        guard !stopped, let currentToken = currentToken, !currentToken.isEmpty else { return false }
        return currentToken == requestToken
    }

    /// After dropping an answer: ask again only for the same user with a new token, and only if
    /// no newer answer stored a login yet.
    static func askMqttConfigAgain(currentEmail: String?, currentToken: String?, requestEmail: String,
                                   requestToken: String, loginStored: Bool) -> Bool {
        guard let email = currentEmail, let token = currentToken, !token.isEmpty else { return false }
        return email == requestEmail && token != requestToken && !loginStored
    }

    /// The id in the user topics (comment, update, notification): the login's realtime_id, else
    /// the user token (mode "old", or a login without realtime_id).
    static func userTopicId(realtimeId: String, token: String) -> String {
        return realtimeId.isEmpty ? token : realtimeId
    }

    /// The MQTT client is logged in with a per-user login of another user token: it must connect
    /// again with a new mqtt_config login before the user topics are subscribed.
    static func needsNewMQTTLogin(connectionRealtimeId: String, connectionLoginToken: String, token: String) -> Bool {
        return !connectionRealtimeId.isEmpty && connectionLoginToken != token
    }

    /// The broker refused the login: the client never reached connected since its last connect,
    /// and the socket was closed on a refused CONNACK (CocoaMQTT closes locally without an error,
    /// or, over TLS, the broker's close can arrive first as "closed by remote peer"), or the same
    /// login failed before connected twice in a row. A single network / TLS / DNS failure
    /// (timeout, unreachable, refused port) keeps the login.
    static func mqttLoginRefused(neverConnected: Bool, error: Error?, failedConnects: Int) -> Bool {
        guard neverConnected else { return false }
        guard let error = error else { return true }
        return isClosedByRemotePeer(error) || failedConnects >= 2
    }

    /// GCDAsyncSocket's ClosedError (code 7, "Socket closed by remote peer"), in the domain of the
    /// socket fork CocoaMQTT uses (GCDAsyncSocketErrorDomain / MGCDAsyncSocketErrorDomain).
    static func isClosedByRemotePeer(_ error: Error) -> Bool {
        let e = error as NSError
        return e.code == 7 && e.domain.hasSuffix("AsyncSocketErrorDomain")
    }

    /// What isOnline does with a presence publish.
    enum PresenceAction: Equatable {
        /// presence is not available (phoenix), or the MQTT companion of `both` is not connected
        case skip
        /// publish on the connected MQTT companion (`both`); a failure is only logged
        case publish
        /// mqtt mode, unchanged: publish, and reconnect through retryConnect when it fails
        /// while MQTT is down
        case publishOrReconnect
    }

    /// In `both` the reported state (`RealtimeManager.state`) follows Phoenix, so it cannot gate
    /// MQTT presence: the MQTT client's own status does, and a down MQTT is never reconnected
    /// from the presence path (the heartbeat would otherwise make a new client every tick).
    /// `mqttConnected` is only asked in `both`.
    static func presenceAction(capabilities caps: RealtimeTransportCapabilities,
                               mqttConnected: () -> Bool) -> PresenceAction {
        guard caps.presenceEnabled, caps.connectsMQTT else { return .skip }
        if caps.connectsPhoenix {
            return mqttConnected() ? .publish : .skip
        }
        return .publishOrReconnect
    }

    /// Only MQTT's own connect resets the MQTT reconnect counter. A Phoenix connect says nothing
    /// about the broker, and resetting on it would make the MQTT retries of `both` unbounded.
    static func resetsMQTTReconnectCounter(connectedByMQTT: Bool) -> Bool {
        return connectedByMQTT
    }

    static func mayReconnectMQTT(attempts: Int) -> Bool {
        return attempts < maxMQTTReconnectAttempts
    }

    /// `both`: after the bounded retries are used up, the MQTT companion is tried again at most
    /// this often (seconds) from the presence heartbeat.
    static let mqttCompanionRetryInterval: TimeInterval = 300

    static func companionRetryDue(now: TimeInterval, lastRetry: TimeInterval?) -> Bool {
        guard let last = lastRetry else { return true }
        return now - last >= mqttCompanionRetryInterval
    }

    /// Linear backoff before the reconnect after `attempts` earlier attempts (unchanged).
    static func mqttReconnectDelaySeconds(attempts: Int) -> Int {
        return max(0, attempts) * 10
    }

    /// In `both` the app gets no onConnected for MQTT (Phoenix owns the state), so the manager
    /// subscribes the MQTT topics it tracks again whenever the MQTT client (re)connects. In mqtt
    /// mode the app resubscribes on onConnected (unchanged); phoenix mode has no MQTT.
    static func resubscribesTrackedTopicsOnMQTTConnect(capabilities caps: RealtimeTransportCapabilities) -> Bool {
        return caps.connectsMQTT && caps.connectsPhoenix
    }

    /// Room ids to (re)join on Phoenix for one subscribeRooms call: every non channel room of the
    /// call (and a channel room that also has a typing subscription), whether it was tracked
    /// before or not. QiscusPhoenix.joinRoom is a no-op for a wanted room and the documented
    /// retry of a refused / given up room or one the gateway closed, so it is called every time.
    static func phoenixRoomsToJoin(subscribing rooms: [(id: String, isChannel: Bool)],
                                   typingOnlyRooms: Set<String>) -> [String] {
        var seen = Set<String>()
        var ids = [String]()
        for room in rooms where !room.id.isEmpty {
            guard typingOnlyRooms.contains(room.id)
                    || RealtimeTransportSelector.joinsPhoenixRoom(isChannel: room.isChannel) else { continue }
            if seen.insert(room.id).inserted {
                ids.append(room.id)
            }
        }
        return ids
    }

    // MARK: Phoenix client identity

    /// Identity of a Phoenix client: a new url, another user or a new user token needs a new
    /// client. The gateway binds user:me to the hash of the user token the socket token was
    /// signed for, so a client kept across a token refresh stays bound to the old token and
    /// receives nothing. The token only enters as a SHA-256 fingerprint; the key is never logged.
    static func phoenixClientKey(url: String, email: String, userToken: String) -> String {
        return "\(url)|\(email)|\(tokenFingerprint(userToken))"
    }

    static func tokenFingerprint(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: /config reload (transport reconciliation)

    /// Why the realtime config is reloaded.
    enum ConfigReloadTrigger: Equatable {
        /// Phoenix pushed transport_changed: explicit, not held back by the min interval
        case transportChanged
        /// the app came back to the foreground (a transport_changed may have been missed)
        case foreground
        /// GET realtime_token answered 404: the app is no longer on phoenix / both
        case socketTokenNotFound
        /// periodic while `both` fell back to MQTT, so Phoenix is tried again
        case fallbackRetry
    }

    enum ConfigReloadDecision: Equatable {
        case start
        case skip
        /// a reload is running: run one more right after it (its answer may predate the change)
        case runAfterCurrent
    }

    /// At most one throttled reload per this many seconds (failed cycles count too).
    static let configReloadMinInterval: TimeInterval = 300
    /// While `both` fell back to MQTT, the config is reloaded after this many seconds the first
    /// time, then doubled with every further fallback (see fallbackConfigReloadDelay).
    static let fallbackConfigReloadInterval: TimeInterval = 600
    /// Upper bound of the fallback reload delay (seconds).
    static let fallbackConfigReloadMaxInterval: TimeInterval = 3600

    /// Delay before the fallback reload after `fallbacks` Phoenix fallbacks since the last
    /// user:me join / logout / transport change: 10, 20, 40, then 60 min. Each retry that fails
    /// again costs a /config, the socket token requests and the /sync of two switches, and
    /// leaves a network that blocks websockets on MQTT anyway, so it backs off.
    static func fallbackConfigReloadDelay(fallbacks: Int) -> TimeInterval {
        // 2^6 x 600 s is already far over the cap, a bigger shift is never needed
        let doublings = min(max(fallbacks, 1) - 1, 6)
        return min(fallbackConfigReloadInterval * Double(1 << doublings), fallbackConfigReloadMaxInterval)
    }

    /// The fallback backoff starts over when a config reload puts the app on another transport
    /// than `both` (the only mode with a fallback).
    static func resetsFallbackBackoffOnConfig(configuredMode: QiscusRealtimeTransportMode) -> Bool {
        return configuredMode != .both
    }

    // MARK: MQTT receiving topics on mqtt -> both

    enum MQTTMessageTopicsOnSwitch: Equatable {
        /// the switch does not take the receiving topics away from MQTT
        case unchanged
        /// MQTT keeps them until Phoenix's user:me join, then unsubscribes them
        case holdUntilPhoenixJoin
        /// unsubscribe right away: Phoenix will not connect, nothing to wait for
        case unsubscribeNow
    }

    /// mqtt -> both: MQTT stops receiving, Phoenix takes over. Until Phoenix's user:me join
    /// proves it works MQTT keeps receiving, so a Phoenix that fails (and falls back again) never
    /// leaves the client with polling only and nothing has to be subscribed again.
    static func mqttMessageTopicsOnSwitch(old: RealtimeTransportCapabilities,
                                          new: RealtimeTransportCapabilities,
                                          phoenixWillConnect: Bool) -> MQTTMessageTopicsOnSwitch {
        guard new.connectsMQTT, old.mqttReceivesMessages, !new.mqttReceivesMessages else { return .unchanged }
        return new.connectsPhoenix && phoenixWillConnect ? .holdUntilPhoenixJoin : .unsubscribeNow
    }

    /// Held receiving topics only stay held in `both` (MQTT connected next to Phoenix and not the
    /// receiver). mqtt owns them again, phoenix releases MQTT.
    static func keepsHeldMQTTMessageTopics(mode: QiscusRealtimeTransportMode) -> Bool {
        let caps = RealtimeTransportSelector.capabilities(for: mode)
        return caps.connectsMQTT && caps.connectsPhoenix && !caps.mqttReceivesMessages
    }

    /// On Phoenix's user:me join: unsubscribe the held MQTT receiving topics only while the live
    /// mode is still `both` (in mqtt they are needed, in phoenix MQTT is gone).
    static func unsubscribesHeldMQTTTopicsOnPhoenixJoin(holding: Bool,
                                                        activeMode: QiscusRealtimeTransportMode?) -> Bool {
        guard holding, let mode = activeMode else { return false }
        return keepsHeldMQTTMessageTopics(mode: mode)
    }
    /// Attempts per reload cycle, `configReloadRetryDelay` seconds apart.
    static let configReloadMaxAttempts = 3
    static let configReloadRetryDelay: TimeInterval = 15
    /// An attempt whose request never answers counts as failed after this many seconds.
    static let configReloadAttemptTimeout: TimeInterval = 30

    /// The single throttle of every config reload entry point.
    /// - `configuredMode`: an app on mqtt is left alone on foreground (mqtt mode stays unchanged).
    ///   `configFromServer` is kept for callers and tests but does not change that.
    static func configReloadDecision(trigger: ConfigReloadTrigger,
                                     now: TimeInterval,
                                     lastReloadAt: TimeInterval?,
                                     inFlight: Bool,
                                     configuredMode: QiscusRealtimeTransportMode,
                                     configFromServer: Bool) -> ConfigReloadDecision {
        // an app on mqtt (also when no /config answer arrived: then mqtt is the default) is left
        // alone on foreground, exactly like before this feature and like Android: against an older
        // sdk-api without realtime_transport every reload would be retried and never applied
        _ = configFromServer
        if trigger == .foreground && configuredMode == .mqtt {
            return .skip
        }
        if inFlight {
            return trigger == .transportChanged ? .runAfterCurrent : .skip
        }
        if trigger == .transportChanged {
            return .start
        }
        // a clock moved backwards never blocks the reload forever
        if let last = lastReloadAt, now >= last, now - last < configReloadMinInterval {
            return .skip
        }
        return .start
    }

    /// A failed attempt is retried until `configReloadMaxAttempts`; a success ends the cycle.
    static func retriesConfigReload(succeeded: Bool, attempt: Int) -> Bool {
        return !succeeded && attempt < configReloadMaxAttempts
    }

    /// sdk-api answers GET realtime_token with 404 when the app is no longer on phoenix / both.
    static func socketTokenStatusNeedsConfigReload(_ statusCode: Int?) -> Bool {
        return statusCode == 404
    }

    // MARK: event report cap

    /// Phoenix reconnects by itself with backoff, every failed attempt reports a disconnect:
    /// the "DISCONNECTED" event_report of the Phoenix module is sent at most this often (seconds).
    static let phoenixEventReportInterval: TimeInterval = 600

    static func phoenixEventReportDue(now: TimeInterval, lastReport: TimeInterval?) -> Bool {
        guard let last = lastReport, now >= last else { return true }
        return now - last >= phoenixEventReportInterval
    }
}
