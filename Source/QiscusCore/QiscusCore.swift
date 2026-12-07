//
//  QiscusCore.swift
//  QiscusCore
//
//  Created by Qiscus on 16/07/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import Foundation
import QiscusRealtime
import CoreData
import UIKit
public class QiscusCore: NSObject {
    public static let qiscusCoreVersionNumber:String = "3.0.0-beta.25"
    class var bundle:Bundle{
        get{
            #if SWIFT_PACKAGE
                return .module
            #else
                let podBundle = Bundle(for: QiscusCore.self)
                if let bundleURL = podBundle.url(forResource: "QiscusCore", withExtension: "bundle") {
                    return Bundle(url: bundleURL)!
                }else{
                    return podBundle
                }
            #endif
        }
    }
    
    
    
    public var defaultBrokerUrl : String  = "https://realtime-lb.qiscus.com"
    public var defaultRealtimeURL: String = "realtime-jogja.qiscus.com"
    public var appID : String = ""
    public var enableEventReport : Bool = false
    public var enableRealtime : Bool = true
    public var defaultUserMqtt: String = ""
    /// Realtime fields of /config. They are written from the /config callback (main queue)
    /// and read from the realtime threads, so they live behind `realtimeConfigLock` and are
    /// always replaced together (see applyRealtimeConfig).
    struct RealtimeConfigState {
        /// Realtime transport from /config (mqtt | both | phoenix). Default mqtt.
        var transport : QiscusRealtimeTransportMode = .mqtt
        /// Phoenix websocket url from /config (valid wss:// only, otherwise empty).
        var url : String = ""
        /// True once /config answered (first load or a reload): until then `transport` is
        /// only the mqtt default.
        var fromServer : Bool = false
    }
    private let realtimeConfigLock = NSLock()
    private var realtimeConfigStorage = RealtimeConfigState()
    /// Consistent copy of the realtime fields of /config. Thread safe. Read it once when more
    /// than one field is needed, so they all come from the same /config answer.
    var realtimeConfig : RealtimeConfigState {
        realtimeConfigLock.lock()
        defer { realtimeConfigLock.unlock() }
        return realtimeConfigStorage
    }

    /// Effective realtime switch. `enableRealtime` keeps the server value (it is what the
    /// MQTT broker follows); only a "phoenix" app, for which the server forces
    /// enable_realtime=false, is realtime when its Phoenix url is valid.
    var isRealtimeEnabled : Bool {
        let config = self.realtimeConfig
        return RealtimeTransportSelector.isRealtimeEnabled(serverEnableRealtime: self.enableRealtime,
                                                           configured: config.transport,
                                                           url: config.url)
    }

    /// From /config: `auto_refresh_token` (default true) and `enable_refresh_token` (default false)
    public var enableAutoRefreshToken : Bool = true
    public var enableRefreshToken : Bool = false
    /// 401 answers since the last login / token refresh; at 10 `onRefreshToken(.isUnauthorized)` is sent
    public var maxErrorCountInvalidToken : Int {
        get {
            invalidTokenLock.lock()
            defer { invalidTokenLock.unlock() }
            return _maxErrorCountInvalidToken
        }
        set {
            invalidTokenLock.lock()
            _maxErrorCountInvalidToken = newValue
            invalidTokenLock.unlock()
        }
    }
    private var _maxErrorCountInvalidToken : Int = 0
    /// Bumped on every login and every local logout: a late async answer started for another
    /// session (logout API, ...) compares it before touching the current one.
    private var _sessionGeneration : Int = 0
    var sessionGeneration : Int {
        invalidTokenLock.lock()
        defer { invalidTokenLock.unlock() }
        return _sessionGeneration
    }
    private var lastUnauthorizedGeneration : Int = -1
    /// Sends onRefreshToken(.isUnauthorized) once per session (login) until a refresh succeeds
    /// again (rearmUnauthorized), whoever detects it
    /// (Router, refresh answer, refresh loop guard, missing refresh token).
    func notifyUnauthorized() {
        invalidTokenLock.lock()
        let first = lastUnauthorizedGeneration != _sessionGeneration
        lastUnauthorizedGeneration = _sessionGeneration
        invalidTokenLock.unlock()
        guard first else { return }
        let delegate = self.delegate
        DispatchQueue.main.async { delegate?.onRefreshToken(event: .isUnauthorized) }
    }
    /// A refresh worked: a later unauthorized of this session is reported again.
    func rearmUnauthorized() {
        invalidTokenLock.lock()
        lastUnauthorizedGeneration = -1
        invalidTokenLock.unlock()
    }
    func bumpSessionGeneration() {
        invalidTokenLock.lock()
        _sessionGeneration += 1
        invalidTokenLock.unlock()
    }
    private let invalidTokenLock = NSLock()
    /// Counts a 401; true when the count just reached 10.
    func registerInvalidTokenError() -> Bool {
        invalidTokenLock.lock()
        defer { invalidTokenLock.unlock() }
        _maxErrorCountInvalidToken += 1
        return _maxErrorCountInvalidToken == 10
    }
    /// Messages being sent and the resend backoff of pending ones (see QiscusSendTracker)
    let sendTracker = QiscusSendTracker()
    /// Requests of this instance wait here for /config and for a token refresh (one per
    /// instance, created on first use under a lock: requests may start from any thread)
    private let requestCoordinatorLock = NSLock()
    private var _requestCoordinator : QiscusRequestCoordinator? = nil
    var requestCoordinator : QiscusRequestCoordinator {
        requestCoordinatorLock.lock()
        defer { requestCoordinatorLock.unlock() }
        if let coordinator = _requestCoordinator { return coordinator }
        let coordinator = QiscusRequestCoordinator(qiscusCore: self)
        _requestCoordinator = coordinator
        return coordinator
    }
    /// MQTT reconnect attempts since the last MQTT connect (bounded, see RealtimeManager.disconnect(withError:))
    public var reconnectCounter : Int = 0
    /// Local db (sent messages, rooms, participants) is cleared every this many days, by
    /// default 7; 0 or less disables it. Unsent messages are never cleared.
    public var maxDayPeriodicClearLocalDB : Int = 7
    public var defaultPassMqtt: String = ""
    
    //MQTT
    var client : QiscusRealtime? = nil
    
    //DB
    @available(iOS 10.0, *)
    lazy var _persistentContainer: NSPersistentContainer? = nil
    
    var _initDB : QiscusDatabase? = nil
    var initDB : QiscusDatabase{
        get{
            if _initDB == nil{
                _initDB = QiscusDatabase.init(qiscusCore: self)
                return _initDB!
            }else{
                return _initDB!
            }
        }
    }
    
    
    var _messagePersistens : Message? = nil
    var messagePersistens : Message{
        get{
            if #available(iOS 10.0, *) {
                if _messagePersistens == nil{
                    let message = Message(context: initDB.persistenStore.context)
                    message.qiscusCore = self
                    _messagePersistens = message
                    return _messagePersistens!
                }else{
                   return _messagePersistens!
                }
            } else {
                // Fallback on earlier versions
                if _messagePersistens == nil{
                    let context =  initDB.persistenStore.context
                    let description = NSEntityDescription.entity(forEntityName: "Message", in: context)
                    let message = Message(entity: description!, insertInto: context)
                    message.qiscusCore = self
                    _messagePersistens = message
                    return _messagePersistens!
                }else{
                    return _messagePersistens!
                }
            }
        }
    }
    
    var _participantPersistens : Participant? = nil
    
    var participantPersistens : Participant{
        get{
            if #available(iOS 10.0, *) {
                if _participantPersistens == nil{
                    let participant = Participant(context: initDB.persistenStore.context)
                    participant.qiscusCore = self
                    _participantPersistens = participant
                    return _participantPersistens!
                }else{
                   return _participantPersistens!
                }
            } else {
                // Fallback on earlier versions
                if _participantPersistens == nil{
                    let context =  initDB.persistenStore.context
                    let description = NSEntityDescription.entity(forEntityName: "Participant", in: context)
                    let participant = Participant(entity: description!, insertInto: context)
                    participant.qiscusCore = self
                    _participantPersistens = participant
                    return _participantPersistens!
                }else{
                    return _participantPersistens!
                }
            }
        }
    }
    
    var _roomPersistens : Room? = nil
    
    var roomPersistens : Room{
        get{
            if #available(iOS 10.0, *) {
                if _roomPersistens == nil{
                    let room = Room(context: initDB.persistenStore.context)
                    room.qiscusCore = self
                    _roomPersistens = room
                    return _roomPersistens!
                }else{
                   return _roomPersistens!
                }
            } else {
                // Fallback on earlier versions
                if _roomPersistens == nil{
                    let context =  initDB.persistenStore.context
                    let description = NSEntityDescription.entity(forEntityName: "Room", in: context)
                    let room = Room(entity: description!, insertInto: context)
                    room.qiscusCore = self
                    _roomPersistens = room
                    return _roomPersistens!
                }else{
                    return _roomPersistens!
                }
            }
        }
    }
    
    var dataDBQParticipant : [QParticipant] = [QParticipant]()
    var dataDBQChatRoom : [QChatRoom] = [QChatRoom]()
    var dataDBQMessage : [QMessage] {
        get {
            return _data
        }
        set {
            _data = newValue
        }
    }
    
    var _data : [QMessage] = [QMessage]()
    
    public var shared : NewQiscusCore{
        get {
            let new = NewQiscusCore()
            new.qiscusCore = self
            return new
        }
    }

    public var network : NetworkManager{
        get {
            let new = NetworkManager()
            new.qiscusCore = self
            return new
        }
    }

    public var config : ConfigManager{
        get {
            let new = ConfigManager()
            new.qiscusCore = self
            return new
        }
    }

    /// One RealtimeManager per QiscusCore instance: it owns the realtime state (pending
    /// topics, room event / typing handlers, connection state) and is the delegate of the
    /// realtime client, so it must not be recreated on every access.
    private let realtimeManagerLock = NSLock()
    private var _realtimeManager : RealtimeManager? = nil
    public var realtime : RealtimeManager{
        get {
            realtimeManagerLock.lock()
            defer { realtimeManagerLock.unlock() }
            if let manager = _realtimeManager {
                return manager
            }
            let new = RealtimeManager()
            new.qiscusCore = self
            _realtimeManager = new
            return new
        }
    }

    public var eventManager : QiscusEventManager{
        get {
            let new = QiscusEventManager()
            new.qiscusCore = self
            return new
        }
    }

    public var fileManager : QiscusFileManager{
        get {
            let new = QiscusFileManager()
            new.qiscusCore = self
            return new
        }
    }

    public var database : QiscusDatabaseManager{
        get {
            let new = QiscusDatabaseManager()
            new.qiscusCore = self
            return new
        }
    }

    public var worker : QiscusWorkerManager{
        get {
            let new = QiscusWorkerManager()
            new.qiscusCore = self
            return new
        }
    }

    public var qiscusLogger : QiscusLogger{
        get {
            let new = QiscusLogger()
            new.qiscusCore = self
            return new
        }
    }
    
    var heartBeat        : QiscusHeartBeat?      = nil
    var heartBeatSync    : QiscusSyncEventInterval?      = nil
    public var delegate  : QiscusCoreDelegate? = nil
    public var roomDelegate  : QiscusCoreRoomDelegate? = nil
    public var connectionDelegate : QiscusConnectionDelegate? = nil
    /// Debug timing events of setup / loadData / getAppConfig
    public var eventdelegate : QiscusCoreEventDelegate? = nil
    public var activeChatRoom : QChatRoom? = nil
    
    public var reachability:QiscusReachability?
    
    func setupReachability(){
        self.reachability = QiscusReachability()
        
        
        self.reachability?.whenReachable = { reachability in
            DispatchQueue.main.async {
                if reachability.isReachableViaWiFi {
                    self.qiscusLogger.debugPrint("connected via wifi")
                } else {
                    self.qiscusLogger.debugPrint("connected via cellular data")
                }
                
                if let reachable = self.reachability {
                    if reachable.isReachable {
                        // a failed first /config is asked again as soon as the network is back
                        if self.needsConfigRetry {
                            self.retryAppConfigNow()
                        }
                        
                        DispatchQueue.main.asyncAfter(deadline: .now()+3, execute: {
                            if self.hasSetupUser() && self.config.isConnectedMqtt == false && self.isRealtimeEnabled == true {
                               //connection internet = true
                                if let user = self.getProfile(), self.realtime.canReconnectWithoutNewMQTTClient {
                                    // Phoenix modes: Phoenix reconnects by itself and a connected MQTT
                                    // client (both) must not be replaced by retryConnect's setup
                                    self.realtime.connect(username: user.id, password: user.token)
                                } else if let user = self.getProfile() {
                                   // connect qiscus realtime server
                                   self.retryConnect { (success) in
                                       if success == true{
                                        if let user = self.getProfile() {
                                               // connect qiscus realtime server
                                               self.realtime.connect(username: user.id, password: user.token)
                                            self.qiscusLogger.debugPrint("try reconnect Qiscus realtime")
                                           }
                                       }
                                   }
                               }
                           }
                        })
                    }
                }
               
            }
            
        }
        self.reachability?.whenUnreachable = { reachability in
            self.qiscusLogger.debugPrint("no internet connection")
        }
        do {
            try  self.reachability?.startNotifier()
        } catch {
            qiscusLogger.debugPrint("Unable to start network notifier")
        }
    }

    
    
    @available(*, deprecated, message: "will soon become unavailable.")
    public var enableDebugPrint: Bool = false
    public func enableDebugMode(value : Bool = false){
        self.enableDebugPrint = value
    }
    
    public var enableSync : Bool = true
    public var enableSyncEvent : Bool = false
    
    var AUTHTOKEN : String {
        get {
            if let user = self.config.user {
                return user.token
            }else {
                return ""
            }
            
        }
    }

    var BASEURL : URL {
        get {
            if let server = self.config.server {
                return server.url
            }else {
                return URL.init(string: "https://api3.qiscus.com/api/v2/mobile")!
            }
        }
    }

    var HEADERS : [String: String] {
        get {
            var headers = [
                "QISCUS-SDK-PLATFORM": "iOS",
                "QISCUS-SDK-DEVICE-BRAND": "Apple",
                "QISCUS-SDK-VERSION": QiscusCore.qiscusCoreVersionNumber,
                "QISCUS-SDK-DEVICE-MODEL" : UIDevice.modelName,
                "QISCUS-SDK-DEVICE-OS-VERSION" : UIDevice.current.systemVersion
                ]
            if let appID = self.config.appID {
                headers["QISCUS-SDK-APP-ID"] = appID
            }
            
            if let user = self.config.user {
                if let appid = self.config.appID {
                    headers["QISCUS-SDK-APP-ID"] = appid
                }
                if !user.token.isEmpty {
                    headers["QISCUS-SDK-TOKEN"] = user.token
                }
                if !user.id.isEmpty {
                    headers["QISCUS-SDK-USER-ID"] = user.id
                }
            }
            
            if let customHeader = self.config.customHeader {
                headers.merge(customHeader as! [String : String]){(_, new) in new}
            }
            
            return headers
        }
    }

    
    /// After /config: with auto refresh on, refresh a token that expired or expires within a day.
    private func checkExpiredToken(){
        guard self.enableAutoRefreshToken && self.enableRefreshToken else { return }
        guard let tokenExpiresAt = self.getUserData()?.tokenExpiresAt, !tokenExpiresAt.isEmpty else { return }
        guard let date = QiscusCore.parseTokenExpiry(tokenExpiresAt) else { return }
        // V2 compared localized relative date strings (locale dependent); compare dates instead
        guard date.timeIntervalSinceNow < 24 * 60 * 60 else { return }
        // through the request coordinator: one refresh at a time with the 401/403 refreshes
        self.requestCoordinator.refreshNow()
    }
    
    /// `token_expires_at` is ISO 8601 (with or without fractional seconds / numeric offset).
    static func parseTokenExpiry(_ value: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: value) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy'-'MM'-'dd'T'HH':'mm':'ssZ"
        return formatter.date(from: value)
    }
    
    /// Periodic local db clear (maxDayPeriodicClearLocalDB days, 0 or less = disabled).
    /// Unsent messages are kept, see clearLocalDBNow().
    private func checkLastClearDB(){
        guard self.maxDayPeriodicClearLocalDB > 0 else { return }
        if let last = self.config.lastClearDB{
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy'-'MM'-'dd'T'HH':'mm':'ssZ"
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            dateFormatter.timeZone = .current
            if let date = dateFormatter.date(from: last) {
                let dayDiff = Calendar.current.dateComponents([.day], from: date, to: Date()).day ?? 0
                if dayDiff >= self.maxDayPeriodicClearLocalDB && self.clearLocalDBNow() {
                    self.config.lastClearDB = self.getTimestamp()
                }
            }
        }else if self.clearLocalDBNow() {
            self.config.lastClearDB = self.getTimestamp()
        }
    }
    
    /// Periodic clear: rooms, participants and sent messages (the outbox stays) and the caches,
    /// done before setup's loadData() so the caches are not filled with rows deleted later.
    /// Returns false when the db clear failed (it is tried again on the next setup).
    private func clearLocalDBNow() -> Bool {
        let succeeded = self.initDB.persistenStore.clearAllAndWait()
        self.dataDBQMessage = [QMessage]()
        self.dataDBQChatRoom = [QChatRoom]()
        self.dataDBQParticipant = [QParticipant]()
        // temp files are left alone: an unsent file message may still need its upload
        return succeeded
    }
    
    private func getTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat    = "yyyy-MM-dd'T'HH:mm:ssZ"
        formatter.timeZone      = TimeZone.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }
    
    private func heartBeatForSync(timeInterval : Double = 30){
        self.heartBeatSync = QiscusSyncEventInterval.init(timeInterval: timeInterval)
        self.heartBeatSync?.eventHandler = {
            self.worker.resumeSyncEvent()
        }
        self.heartBeatSync?.resume()
    }
    
    private func getBrokerLBUrl(onSuccess: @escaping (String) -> Void, onError:  @escaping (QError) -> Void){
        if let brokerLBUrl = config.server?.brokerLBUrl{
            if brokerLBUrl.isEmpty{
                onError(QError(message: "brokerLBUrl is empty"))
            }else{
                network.getBrokerLBUrl(url: (config.server?.brokerLBUrl)!, onSuccess: { (brokerlLb) in
                    onSuccess(brokerlLb)
                }) { (error) in
                    onError(error)
                }
            }
        }else{
            onError(QError(message: "brokerLBUrl is nil"))
        }
    }
    
    /// Keeps only the realtime transport fields of /config. Shared by the first
    /// config load and the reload triggered by a Phoenix `transport_changed`.
    func applyRealtimeConfig(_ appConfig: AppConfigModel) {
        let state = RealtimeConfigState(transport: appConfig.realtimeTransport,
                                        url: appConfig.realtimeURL,
                                        fromServer: true)
        realtimeConfigLock.lock()
        realtimeConfigStorage = state
        realtimeConfigLock.unlock()
        // remembered for the next launch, in case /config fails then
        if appConfig.realtimeTransportKnown {
            self.config.storedRealtimeTransport = appConfig.realtimeTransport.rawValue
            self.config.storedRealtimeURL = appConfig.realtimeURL
        }
    }

    /// First load / retried first load: an "unknown" or missing realtime_transport (sdk-api pod
    /// without its route table) keeps the transport remembered for this app id, so a phoenix
    /// app is not moved to mqtt; /config is then asked again (scheduleConfigRetry).
    /// Returns false when the remembered transport was kept.
    @discardableResult
    func applyFirstLoadRealtimeConfig(_ appConfig: AppConfigModel) -> Bool {
        if keepsRememberedRealtime(appConfig) {
            self.qiscusLogger.errorPrint("/config realtime_transport is unknown, keep the remembered transport")
            return false
        }
        self.applyRealtimeConfig(appConfig)
        return true
    }

    /// True when the answer has no known realtime_transport and this app id has a remembered one.
    func keepsRememberedRealtime(_ appConfig: AppConfigModel) -> Bool {
        return !appConfig.realtimeTransportKnown && self.config.storedRealtimeTransport != nil
    }

    /// Until /config answers, the transport is the one this app id had last time (mqtt when
    /// none): a "phoenix" app has no usable MQTT broker, so a failed /config at cold start must
    /// not leave it on MQTT for the whole process. `fromServer` stays false.
    func loadStoredRealtimeConfig() {
        let transport = QiscusRealtimeTransportMode.from(self.config.storedRealtimeTransport)
        let storedURL = self.config.storedRealtimeURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = QiscusRealtimeTransportMode.isValidRealtimeURL(storedURL) ? (storedURL ?? "") : ""
        realtimeConfigLock.lock()
        realtimeConfigStorage = RealtimeConfigState(transport: transport, url: url, fromServer: false)
        realtimeConfigLock.unlock()
    }

    // MARK: retry of a failed first /config (main queue)
    /// a whole /config answer (flags, base url, broker, realtime) was applied since the last
    /// setup; a realtime-only reload (RealtimeManager.requestConfigReload) does not count
    private var appConfigLoaded = false
    /// /config is asked again while the flags never loaded or the realtime transport is still
    /// the remembered one (an "unknown" answer kept it)
    private var needsConfigRetry : Bool {
        return !appConfigLoaded || !self.realtimeConfig.fromServer
    }
    private var configRetryAttempt = 0
    private var configRetryScheduled = false
    private var configRetryInFlight = false

    /// The first /config failed: try again with backoff (15 s, 30 s, ... 5 min) and on
    /// reachability until one answers. Without it refresh token, sync flags and the realtime
    /// transport would stay on their defaults for the whole process.
    private func scheduleConfigRetry() {
        guard !configRetryScheduled, needsConfigRetry else { return }
        configRetryScheduled = true
        let delay = min(15 * Double(1 << min(configRetryAttempt, 5)), 300)
        configRetryAttempt += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.configRetryScheduled = false
            self.retryAppConfigNow()
        }
    }

    func retryAppConfigNow() {
        guard !configRetryInFlight, needsConfigRetry, self.config.appID != nil else { return }
        configRetryInFlight = true
        network.getAppConfig(onSuccess: { (appConfig) in
            self.configRetryInFlight = false
            self.applyRecoveredAppConfig(appConfig)
            // the backoff only starts over once nothing is missing any more
            if !self.needsConfigRetry {
                self.configRetryAttempt = 0
            }
        }, onError: { (error) in
            self.configRetryInFlight = false
            self.qiscusLogger.errorPrint("retry /config failed, \(error.message)")
            self.scheduleConfigRetry()
        })
    }

    /// A late first /config answer: same fields as getAppConfig(), on the timers and realtime
    /// client the failed load already started.
    private func applyRecoveredAppConfig(_ appConfig: AppConfigModel) {
        let firstWholeAnswer = !self.appConfigLoaded
        self.enableEventReport = appConfig.enableEventReport
        self.enableSync = appConfig.enableSync
        self.enableSyncEvent = appConfig.enableSyncEvent
        self.enableAutoRefreshToken = appConfig.autoRefreshToken
        self.enableRefreshToken = appConfig.enableRefreshToken
        if let oldConfig = self.config.server, appConfig.baseURL != "",
           oldConfig.url.absoluteString.range(of: appConfig.baseURL) == nil,
           let url = URL(string: appConfig.baseURL) {
            self.config.server = QiscusServer(url: url, realtimeURL: oldConfig.realtimeURL, realtimePort: 1885, brokerLBUrl: oldConfig.brokerLBUrl)
        }
        if !self.keepsRememberedRealtime(appConfig) {
            self.applyBrokerConfig(appConfig)
        }
        self.appConfigLoaded = true
        if !self.applyFirstLoadRealtimeConfig(appConfig) {
            self.scheduleConfigRetry()
        }
        // realtime is on now but the failed load made no MQTT client (it was off then)
        if self.enableRealtime && self.client == nil, let appID = self.config.appID {
            self.realtime.setup(appName: appID)
        }
        // once: a retry that only looks for the realtime transport does not refresh again
        if firstWholeAnswer && self.hasSetupUser() {
            self.checkExpiredToken()
        }
        DispatchQueue.main.async { self.realtime.configReloaded() }
    }

    /// Broker part of /config, applied again on a reload: a transport change flips
    /// enable_realtime and the broker (an app on "phoenix" gets broker_url
    /// "realtime-disabled.invalid" and an empty broker_lb_url, an app moving to "both"
    /// gets its real broker back). Same rules as the first load in getAppConfig().
    func applyBrokerConfig(_ appConfig: AppConfigModel) {
        self.enableRealtime = appConfig.enableRealtime
        guard let oldConfig = config.server else { return }
        var newBrokerLBURL : String? = oldConfig.brokerLBUrl
        var newBrokerURL : String? = oldConfig.realtimeURL
        if appConfig.brokerLBURL != "" {
            if let brokerLB = oldConfig.brokerLBUrl, brokerLB.range(of: appConfig.brokerLBURL) == nil {
                newBrokerLBURL = appConfig.brokerLBURL
            }
        }
        if appConfig.brokerURL != "" {
            if let brokerURL = oldConfig.realtimeURL, brokerURL.range(of: appConfig.brokerURL) == nil {
                newBrokerURL = appConfig.brokerURL
            }
        }
        if newBrokerLBURL != oldConfig.brokerLBUrl || newBrokerURL != oldConfig.realtimeURL {
            config.server = QiscusServer(url: oldConfig.url, realtimeURL: newBrokerURL, realtimePort: 1885, brokerLBUrl: newBrokerLBURL)
        }
    }

    /// Reloads /config and re-selects the realtime transport. One attempt; called only through
    /// RealtimeManager.requestConfigReload (throttle + retries). Keeps the current config and
    /// connections when the request fails, and also when the answer has no known
    /// realtime_transport ("unknown" from an sdk-api pod without its route table, or missing):
    /// that answer is reported as a failed attempt, so the caller's retry / throttle asks again.
    func reloadRealtimeConfig(completion: ((Bool) -> Void)? = nil) {
        network.getAppConfig(onSuccess: { (appConfig) in
            guard RealtimeTransportSelector.reloadAppliesConfig(transportKnown: appConfig.realtimeTransportKnown) else {
                self.qiscusLogger.errorPrint("reload config for realtime transport ignored, realtime_transport is unknown or missing")
                completion?(false)
                return
            }
            self.applyBrokerConfig(appConfig)
            self.applyRealtimeConfig(appConfig)
            // the switch may report a connection state: same queue as the MQTT callbacks
            DispatchQueue.main.async { self.realtime.configReloaded() }
            completion?(true)
        }, onError: { (error) in
            self.qiscusLogger.errorPrint("failed to reload config for realtime transport, \(error.message)")
            completion?(false)
        })
    }
    
    //getAppConfig
    private func getAppConfig(){
        network.getAppConfig(onSuccess: { (appConfig) in
            // an "unknown" realtime_transport keeps the remembered transport; its
            // enable_realtime / broker (disabled ones from a pod without its route table) are
            // not applied either, like a reload (RealtimeTransportSelector.reloadAppliesConfig)
            let keepsRealtime = self.keepsRememberedRealtime(appConfig)
            self.enableEventReport = appConfig.enableEventReport
            if !keepsRealtime {
                self.enableRealtime = appConfig.enableRealtime
            }
            self.enableSync = appConfig.enableSync
            self.enableSyncEvent = appConfig.enableSyncEvent
            self.enableAutoRefreshToken = appConfig.autoRefreshToken
            self.enableRefreshToken = appConfig.enableRefreshToken
            self.appConfigLoaded = true
            if !self.applyFirstLoadRealtimeConfig(appConfig) {
                self.scheduleConfigRetry()
            }

            
            
            //check old and new appServer
            if let oldConfig = self.config.server {
                var newBaseUrl : URL = oldConfig.url //default using old baseUrl
                var newBrokerLBURL : String? = oldConfig.brokerLBUrl  //default using old brokerLBURL
                var newBrokerURL : String? = oldConfig.realtimeURL  //default using old brokerLBURL
                
                
                //check for baseUrl
                if appConfig.baseURL != ""{
                    if oldConfig.url.absoluteString.range(of: appConfig.baseURL) == nil {
                        //using new baseUrl
                        if let url = URL(string: appConfig.baseURL) {
                            newBaseUrl = url
                        }
                    }
                }
                
                //check for LBURL
                if appConfig.brokerLBURL != "" && !keepsRealtime {
                    if let brokerLB = oldConfig.brokerLBUrl{
                        if brokerLB.range(of: appConfig.brokerLBURL) == nil {
                            //using new brokerLBURL
                            newBrokerLBURL = appConfig.brokerLBURL
                        }
                    }
                }
                
                //check for brokerURL
                if appConfig.brokerURL != "" && !keepsRealtime {
                    if let brokerURL = oldConfig.realtimeURL{
                        if brokerURL.range(of: appConfig.brokerURL) == nil {
                            //using new realtimeURL or brokerURL
                            newBrokerURL = appConfig.brokerURL
                        }
                    }
                }
                
                
                self.config.server = QiscusServer(url: newBaseUrl, realtimeURL: newBrokerURL, realtimePort: 1885, brokerLBUrl: newBrokerLBURL)
                
                if self.enableRealtime == true {
                    if let appID = self.config.appID {
                        self.realtime.setup(appName: appID)
                    }
                }
            }
            // after the server (base url) of /config is applied: the held requests use it
            self.requestCoordinator.configDidLoad()
           
            // Background sync when realtime off
            self.config.syncInterval = (appConfig.syncInterval / 1000)
            self.heartBeat = QiscusHeartBeat.init(timeInterval: self.config.syncInterval)
            self.heartBeat?.eventHandler = {
                self.qiscusLogger.debugPrint("Bip")
                self.worker.resume()
            }
            self.heartBeat?.resume()
            
            self.heartBeatForSync(timeInterval: (appConfig.syncOnConnect / 1000))
            
            self.setupReachability()
            
            if self.hasSetupUser() {
                self.checkExpiredToken()
            }
            
            // switch transport when connect() already ran before the config arrived
            // (main queue: the switch may report a connection state, like the MQTT callbacks)
            DispatchQueue.main.async { self.realtime.configReloaded() }
            
            self.eventdelegate?.onDebugEvent("InitQiscus-getAppConfig()", message: "finish load getAppConfig \(QiscusLogger.getDateTime())")
        }) { (error) in
            self.eventdelegate?.onDebugEvent("InitQiscus-getAppConfig()", message: "finish error load getAppConfig \(QiscusLogger.getDateTime()) with error =\(error.message)")
            self.requestCoordinator.configDidLoad()
            if let appID = self.config.appID {
                self.realtime.setup(appName: appID)
            }
            
            self.config.syncInterval = 5
            // Background sync when realtime off
            self.heartBeat = QiscusHeartBeat.init(timeInterval: self.config.syncInterval)
            self.heartBeat?.eventHandler = {
                self.qiscusLogger.debugPrint("Bip")
                self.worker.resume()
            }
            self.heartBeat?.resume()
            
            self.heartBeatForSync()
            
            self.setupReachability()
            
            // try /config again until it answers
            self.scheduleConfigRetry()
        }
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter WithAppID: Qiscus SDK App ID
    @available(*, deprecated, message: "will soon become unavailable.")
    public func setup(WithAppID id: String, server: QiscusServer? = nil) {
        self.appID = id
        self.reconnectCounter = 0
        config.appID    = id
        self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "start with \(self.hasSetupUser() ? "was login" : "no login") \(QiscusLogger.getDateTime())")
        
        if let _server = server {
            config.server = _server
        }else {
            config.server   = QiscusServer(url: URL.init(string: "https://api.qiscus.com")!, realtimeURL: self.defaultRealtimeURL, realtimePort: 1885, brokerLBUrl: self.defaultBrokerUrl)
        }
        
        if self.hasSetupUser(){
            checkLastClearDB()
        }
        
        if self.isLogined{
            // Populate data from db
           self.database.loadData()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "finish loadData() \(QiscusLogger.getDateTime())")
        self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
        self.loadStoredRealtimeConfig()
        self.appConfigLoaded = false
        self.configRetryAttempt = 0
        getAppConfig()
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter WithAppID: Qiscus SDK App ID
    public func setup(AppID: String) {
        self.appID = AppID
        self.reconnectCounter = 0
        config.appID    = AppID
        self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "start with \(self.hasSetupUser() ? "was login" : "no login") \(QiscusLogger.getDateTime())")
        config.server   = QiscusServer(url: URL.init(string: "https://api.qiscus.com")!, realtimeURL: self.defaultRealtimeURL, realtimePort: 1885, brokerLBUrl: self.defaultBrokerUrl)
        
        if self.hasSetupUser(){
            checkLastClearDB()
        }
        
        if self.isLogined{
            // Populate data from db
            self.database.loadData()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "finish loadData() \(QiscusLogger.getDateTime())")
        self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
        self.loadStoredRealtimeConfig()
        self.appConfigLoaded = false
        self.configRetryAttempt = 0
        getAppConfig()
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter
    /// AppID: Qiscus SDK App ID
    /// baseUrl: baseUrl
    /// brokerUrl: brokerUrl for example realtime-jogja.qiscus.com
    /// brokerLBUrl: brokerLBUrl is optional, default using urlLB from qiscus
    
    public func setupWithCustomServer(AppID: String, baseUrl: URL, brokerUrl: String, brokerLBUrl: String?) {
        self.appID = AppID
        self.reconnectCounter = 0
        config.appID    = AppID
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start with \(self.hasSetupUser() ? "was login" : "no login") \(QiscusLogger.getDateTime())")
        
        if brokerLBUrl != nil{
            config.server   = QiscusServer(url: baseUrl, realtimeURL: brokerUrl, realtimePort: 1885, brokerLBUrl: brokerLBUrl)
        }else{
            self.config.server   = QiscusServer(url: baseUrl, realtimeURL: brokerUrl, realtimePort: 1885, brokerLBUrl: nil)
        }
        
        if self.hasSetupUser(){
            checkLastClearDB()
        }
        
        if self.isLogined{
            // Populate data from db
            self.database.loadData()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "finish loadData() \(QiscusLogger.getDateTime())")
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
        self.loadStoredRealtimeConfig()
        self.appConfigLoaded = false
        self.configRetryAttempt = 0
        getAppConfig()
    }

    public func setCustomHeader(values : [String: Any]){
        self.config.customHeader = values
    }
    
    /// Connect to qiscus server
    ///
    /// - Parameter delegate: qiscuscore delegate to listen the event
    /// - Returns: true if success connect, please make sure you already login before connect.
    public func connect(delegate: QiscusConnectionDelegate? = nil) -> Bool {
        // check user login
        if let user = self.getProfile() {
            // setup configuration
//            if let appid = ConfigManager.shared.appID {
//                QiscusCore.setup(WithAppID: appid)
//            }
            // set delegate
            self.connectionDelegate = delegate
            // an explicit connect starts the MQTT retry budget over
            self.reconnectCounter = 0
            // connect qiscus realtime server
            self.realtime.connect(username: user.id, password: user.token)
            return true
        }else {
            return false
        }
    }
    
    public func retryConnect(_ onSuccess: @escaping (Bool) -> Void){
        if let appID = config.appID{
            guard let checkConfig = config.server else {
                onSuccess(false)
                return
            }
            if checkConfig.brokerLBUrl != nil{
                getBrokerLBUrl(onSuccess: { (url) in
                    self.config.server   = QiscusServer(url: checkConfig.url, realtimeURL: url, realtimePort: 1885, brokerLBUrl: checkConfig.brokerLBUrl)
                    self.realtime.setup(appName: appID)
                    onSuccess(true)
                }) { (error) in
                    onSuccess(true)
                    self.realtime.setup(appName: appID)
                }
            }else{
                self.realtime.setup(appName: appID)
                onSuccess(true)
            }
            
        }else{
            onSuccess(false)
            qiscusLogger.errorPrint("please setup APPID first")
        }
        
    }
    
    /// Sync Time interval, by default is 5s. every 5 sec will be sync when realtime server is disconnect
    ///
    /// - Parameter interval: time interval, by default is 30s
    @available(*, deprecated, message: "will soon become unavailable.")
    public func setSync(interval: TimeInterval) {
        self.config.syncInterval = interval
    }
    
    /// Sync Time interval, by default is 30s. every 30 sec will be sync when realtime server is disconnect
    ///
    /// - Parameter interval: time interval, by default is 30s
    public func setSyncInterval(interval: TimeInterval) {
        self.config.syncInterval = interval
    }
    
    // MARK: Auth

    /// Get Nonce from SDK server. use when login with JWT
    ///
    /// - Parameter completion: @escaping with Optional(QNonce) and String Optional(error)
    @available(*, deprecated, message: "will soon become unavailable.")
    public func getNonce(onSuccess: @escaping (QNonce) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        self.network.getNonce(onSuccess: onSuccess, onError: onError)
    }
    
    // MARK: Auth
    
    /// Get JWTNonce from SDK server. use when login with JWT
    ///
    /// - Parameter completion: @escaping with Optional(QNonce) and String Optional(error)
    public func getJWTNonce(onSuccess: @escaping (QNonce) -> Void, onError: @escaping (QError) -> Void) {
        if self.config.appID == nil {
            fatalError("You need to set App ID")
        }
        self.network.getNonce(onSuccess: onSuccess, onError: onError)
    }
    
    /// SDK Login or Register with userId and passkey, if new user register you can set username and avatar The handler to be called once the request has finished.
    /// - parameter userID              : must be unique per appid, exm: email, phonenumber, udid.
    /// - userKey                       : user password
    /// - parameter completion          : The code to be executed once the request has finished, also give a user object and error.
    ///
    @available(*, deprecated, message: "will soon become unavailable.")
    public func loginOrRegister(userID: String, userKey: String, username: String? = nil, avatarURL: URL? = nil, extras: [String:Any]? = nil, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        self.clearSessionIfAnotherUser(userID)
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        self.network.login(email: userID, password: userKey, username: username, avatarUrl: avatarURL?.absoluteString, extras: extras, onSuccess: { (user) in
            // same user logged in again: its old token (the session was kept)
            let previous = self.getUserData()
            // save user in local
            self.config.user = user
            if let previous = previous, previous.id.lowercased() == user.id.lowercased() {
                self.userTokenReplaced(oldToken: previous.token)
            }
            self.config.lastClearDB = self.getTimestamp()
            self.maxErrorCountInvalidToken = 0
            self.reconnectCounter = 0
            self.bumpSessionGeneration()
            self.realtime.connect(username: user.id, password: user.token)
            onSuccess(user)
        }) { (error) in
            onError(error)
        }
    }
    
    /// SDK Login or Register with userId and passkey, if new user register you can set username and avatar The handler to be called once the request has finished.
    /// - parameter userID              : must be unique per appid, exm: email, phonenumber, udid.
    /// - userKey                       : user password
    /// - parameter completion          : The code to be executed once the request has finished, also give a user object and error.
    ///
    public func setUser(userId: String, userKey: String, username: String? = nil, avatarURL: URL? = nil, extras: [String:Any]? = nil, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        self.clearSessionIfAnotherUser(userId)
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        network.login(email: userId, password: userKey, username: username, avatarUrl: avatarURL?.absoluteString, extras: extras, onSuccess: { (user) in
            // same user logged in again: its old token (the session was kept)
            let previous = self.getUserData()
            // save user in local
            self.config.user = user
            if let previous = previous, previous.id.lowercased() == user.id.lowercased() {
                self.userTokenReplaced(oldToken: previous.token)
            }
            self.config.lastClearDB = self.getTimestamp()
            self.maxErrorCountInvalidToken = 0
            self.reconnectCounter = 0
            self.bumpSessionGeneration()
            self.realtime.connect(username: user.id, password: user.token)
            onSuccess(user)
        }) { (error) in
            onError(error)
        }
    }
    
    
    /// connect with identityToken, after use nonce and JWT
    ///
    /// - Parameters:
    ///   - token: identity token from your server, when you implement Nonce or JWT
    ///   - completion: The code to be executed once the request has finished, also give a user object and error.
    @available(*, deprecated, message: "will soon become unavailable.")
    public func login(withIdentityToken token: String, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        network.login(identityToken: token, onSuccess: { (user) in
            // a JWT login of another user: clear the previous session (same user: keep it)
            self.clearSessionIfAnotherUser(user.id)
            // same user logged in again: its old token (the session was kept)
            let previous = self.getUserData()
            // save user in local
            self.config.user = user
            if let previous = previous, previous.id.lowercased() == user.id.lowercased() {
                self.userTokenReplaced(oldToken: previous.token)
            }
            self.config.lastClearDB = self.getTimestamp()
            self.maxErrorCountInvalidToken = 0
            self.reconnectCounter = 0
            self.bumpSessionGeneration()
            onSuccess(user)
        }) { (error) in
            onError(error)
        }
    }
    
    /// connect with identityToken, after use nonce and JWT
    ///
    /// - Parameters:
    ///   - token: identity token from your server, when you implement Nonce or JWT
    ///   - completion: The code to be executed once the request has finished, also give a user object and error.
    public func setUserWithIdentityToken(token: String, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        network.login(identityToken: token, onSuccess: { (user) in
            // a JWT login of another user: clear the previous session (same user: keep it)
            self.clearSessionIfAnotherUser(user.id)
            // same user logged in again: its old token (the session was kept)
            let previous = self.getUserData()
            // save user in local
            self.config.user = user
            if let previous = previous, previous.id.lowercased() == user.id.lowercased() {
                self.userTokenReplaced(oldToken: previous.token)
            }
            self.config.lastClearDB = self.getTimestamp()
            self.maxErrorCountInvalidToken = 0
            self.reconnectCounter = 0
            self.bumpSessionGeneration()
            onSuccess(user)
        }) { (error) in
            onError(error)
        }
    }
    
    /// Disconnect or logout
    ///
    /// - Parameter completionHandler: The code to be executed once the request has finished, also give a user object and error.
    @available(*, deprecated, message: "will soon become unavailable.")
    public func logout(completion: @escaping (QError?) -> Void) {
        self.flowLogOut {
            completion(nil)
        }
    }
    
    /// Disconnect or logout
    ///
    /// - Parameter completionHandler: The code to be executed once the request has finished, also give a user object and error.
    public func clearUser(completion: @escaping (QError?) -> Void) {
        self.flowLogOut {
            completion(nil)
        }
    }
    
    /// With refresh token enabled the user token is logged out on the server first (the
    /// local session is cleared whatever the answer), then `completion` runs.
    private func flowLogOut(completion: @escaping () -> Void){
        self.maxErrorCountInvalidToken = 0
        if self.enableRefreshToken, let user = self.getUserData(), !user.id.isEmpty, !user.token.isEmpty {
            let generation = self.sessionGeneration
            let finish = {
                // a late answer after another login: that login already cleared this session
                // (a token refresh of this session meanwhile does not change the generation)
                if self.sessionGeneration == generation {
                    self.stopQiscusCore()
                }
                completion()
            }
            self.network.logout(userId: user.id, token: user.token, onSuccess: { _ in
                finish()
            }, onError: { _ in
                finish()
            })
        } else {
            self.stopQiscusCore()
            completion()
        }
    }
    
    /// The user token changed for the same user (token refresh, or a login again of the same
    /// user): move the token keyed MQTT topics to the new token and rebuild the Phoenix client
    /// (user:me is bound to the token).
    func userTokenReplaced(oldToken: String) {
        guard let newToken = self.getUserData()?.token, !oldToken.isEmpty, newToken != oldToken else { return }
        DispatchQueue.main.async {
            self.realtime.unsubcribeCommentUpdateComemntNotification(token: oldToken)
            self.realtime.subcribeCommentUpdateComemntNotification()
            self.realtime.userTokenChanged()
        }
    }
    
    /// A login while another user is still logged in (clearUser()/logout() was never called)
    /// clears that session first. A login of the same user keeps it: the widget logs in again
    /// on every initiateChat, and the db holds its unsent messages.
    private func clearSessionIfAnotherUser(_ userId: String) {
        guard self.hasSetupUser(), let current = self.getUserData() else { return }
        if current.id.lowercased() != userId.lowercased() {
            self.stopQiscusCore()
        }
    }
    
    /// Clears the local session: cancels requests, publishes offline, clears the db, the
    /// config and disconnects realtime.
    private func stopQiscusCore(){
        self.bumpSessionGeneration()
        self.sendTracker.reset()
        let clientRouter    = Router<APIClient>()
        let roomRouter      = Router<APIRoom>()
        let commentRouter   = Router<APIComment>()
        let userRouter      = Router<APIUser>()
        
        clientRouter.cancel()
        roomRouter.cancel()
        commentRouter.cancel()
        userRouter.cancel()
        
        // before the offline publish: stops every reconnect path (a failed offline publish
        // would otherwise reconnect MQTT / Phoenix right before the disconnect below)
        self.realtime.resetForLogout()
        self.shared.publishOnlinePresence(isOnline: false)
        
        // clear room and comment
        self.database.clear()
        // clear config
        self.config.clearConfig()
        // realtime disconnect
        self.defaultUserMqtt = ""
        self.defaultPassMqtt = ""
        self.realtime.disconnect()
    }
    
    /// check already logined
    ///
    /// - Returns: return true if already login
    @available(*, deprecated, message: "will soon become unavailable.")
    public var isLogined : Bool {
        get {
            if let user = self.getProfile(){
                if !user.token.isEmpty{
                     return true
                }else{
                    return false
                }
            }else{
                return false
            }
        }
    }
    
    /// check already logined
    ///
    /// - Returns: return true if already login
    public func hasSetupUser() -> Bool{
        if let user = self.getProfile(){
            if !user.token.isEmpty{
                return true
            }else{
                return false
            }
        }else{
            return false
        }
    }
    
   
    
    // MARK: User Profile
    /// get qiscus user from local storage
    ///
    /// - Returns: return nil when client not logined, and return object user when already logined
    @available(*, deprecated, message: "will soon become unavailable.")
    public func getProfile() -> QAccount? {
        return self.config.user
    }
    
    // MARK: User Profile
    
    /// get qiscus user from local storage
    ///
    /// - Returns: return nil when client not logined, and return object user when already logined
    public func getUserData() -> QAccount? {
        return self.config.user
    }
    
    /// Sync comment
    ///
    /// - Parameters:
    ///   - lastCommentReceivedId: last comment id, to get id you can call QiscusCore.dataStore.getComments().
    ///   - order: "asc" or "desc" only, lowercase. If other than that, it will assumed to "desc"
    ///   - limit: limit number of comment by default 20
    ///   - completion: return object array of comment and return error if exist
    @available(*, deprecated, message: "will soon become unavailable.")
    public func sync(lastCommentReceivedId id: String = "", onSuccess: @escaping ([QMessage]) -> Void, onError: @escaping (QError) -> Void) {
        if id.isEmpty {
            // get last comment id
            if let comment = self.dataDBQMessage.last {
                self.network.sync(lastCommentReceivedId: comment.id) { (comments, error) in
                    if let message = error {
                        onError(QError(message: message))
                    }else {
                        if let results = comments {
                            // Save comment in local
                            if results.count != 0 {
                                let reversedComments : [QMessage] = Array(results.reversed())
                                self.database.message.save(reversedComments)
                            }
                            onSuccess(results)
                        }
                    }
                }
            }else {
                onError(QError(message: "call sync without parameter is not work, please try to set last comment id. Maybe comment in DB is empty"))
            }
        }else {
            self.network.sync(lastCommentReceivedId: id) { (comments, error) in
                if let message = error {
                    onError(QError(message: message))
                }else {
                    if let results = comments {
                        // Save comment in local
                        if results.count != 0 {
                            let reversedComments : [QMessage] = Array(results.reversed())
                            self.database.message.save(reversedComments)
                        }
                        onSuccess(results)
                    }
                }
            }
        }
    }
    
    /// synchronize comment
    ///
    /// - Parameters:
    ///   - lastMessageId: last comment id, to get id you can call QiscusCore.dataStore.getComments().
    ///   - limit: limit number of comment by default 20
    ///   - completion: return object array of comment and return error if exist
    public func synchronize(lastMessageId id: String = "", onSuccess: @escaping ([QMessage]) -> Void, onError: @escaping (QError) -> Void) {
        if id.isEmpty {
            // get last comment id
            if let comment = self.dataDBQMessage.last {
                self.network.sync(lastCommentReceivedId: comment.id) { (comments, error) in
                    if let message = error {
                        onError(QError(message: message))
                    }else {
                        DispatchQueue.global(qos: .background).sync {
                            if let results = comments {
                                // Save comment in local
                                if results.count != 0 {
                                    let reversedComments : [QMessage] = Array(results.reversed())
                                    self.database.message.save(reversedComments)
                                }
                                onSuccess(results)
                            }
                        }
                    }
                }
            }else {
                self.network.sync(lastCommentReceivedId: id) { (comments, error) in
                    if let message = error {
                        onError(QError(message: message))
                    }else {
                        DispatchQueue.global(qos: .background).sync {
                            if let results = comments {
                                // Save comment in local
                                if results.count != 0 {
                                    let reversedComments : [QMessage] = Array(results.reversed())
                                    self.database.message.save(reversedComments)
                                }
                                onSuccess(results)
                            }
                        }
                    }
                }
            }
        }else {
            self.network.sync(lastCommentReceivedId: id) { (comments, error) in
                if let message = error {
                    onError(QError(message: message))
                }else {
                    DispatchQueue.global(qos: .background).sync {
                        if let results = comments {
                            // Save comment in local
                            if results.count != 0 {
                                let reversedComments : [QMessage] = Array(results.reversed())
                                self.database.message.save(reversedComments)
                            }
                            onSuccess(results)
                        }
                    }
                }
            }
        }
    }
    
    public func openRealtimeConnection() -> Bool{
        if let user = self.getProfile() {
            self.config.isEnableDisableRealtimeManually = true
            // also right after closeRealtimeConnection(): the connected flag is only cleared by
            // the disconnect callback, but the manager already stopped its reconnects
            if self.config.isConnectedMqtt == false || !realtime.wantsRealtimeConnection {
                self.reconnectCounter = 0
                realtime.connect(username: user.id, password: user.token)
            }
            return true
        }else {
            return false
        }
    }
    
    public func closeRealtimeConnection() -> Bool{
        if hasSetupUser(){
            if self.config.isConnectedMqtt == true{
                self.realtime.disconnect()
                self.config.isEnableDisableRealtimeManually = false
                return true
            }else{
                //already disconnect
                return true
            }
        }else{
            return false
        }
    }

    
}
