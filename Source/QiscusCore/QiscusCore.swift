//
//  QiscusCore.swift
//  QiscusCore
//
//  Created by Qiscus on 16/07/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import Foundation
import UIKit
import QiscusRealtime

public class QiscusCore: NSObject {
    public static let qiscusCoreVersionNumber:String = "1.16.0"
    class var bundle:Bundle{
        get{
            let podBundle = Bundle(for: QiscusCore.self)
            if let bundleURL = podBundle.url(forResource: "QiscusCore", withExtension: "bundle") {
                return Bundle(url: bundleURL)!
            }else{
                return podBundle
            }
        }
    }
    
    public static var defaultBrokerUrl : String  = "https://realtime-lb.qiscus.com"
    public static var defaultRealtimeURL: String = "realtime-jogja.qiscus.com"
    public static var defaultUserMqtt: String = ""
    public static var defaultPassMqtt: String = ""
    /// The user's MQTT topic id from mqtt_config (realtime_id), empty when the server sends none.
    public internal(set) static var defaultRealtimeIdMqtt: String = ""
    /// The user token a per-user MQTT login (one with realtime_id) belongs to.
    static var mqttLoginToken: String = ""

    /// Forgets an MQTT login that belongs to one user token (mqtt_config sent a realtime_id), so the
    /// next connect asks mqtt_config again: after the token changes the broker refuses the old login
    /// and realtime_id changes too. A login without realtime_id (mode "old": the app's shared
    /// account, or one the app set itself) is kept, as before.
    @discardableResult
    static func clearPerUserMqttLogin() -> Bool {
        if defaultRealtimeIdMqtt.isEmpty { return false }
        defaultUserMqtt = ""
        defaultPassMqtt = ""
        defaultRealtimeIdMqtt = ""
        mqttLoginToken = ""
        return true
    }
    
    public static let shared    : QiscusCore            = QiscusCore()
    private static var config   : ConfigManager         = ConfigManager.shared
    static var realtime         : RealtimeManager       = RealtimeManager.shared
    static var eventManager     : QiscusEventManager    = QiscusEventManager.shared
    static let fileManager      : QiscusFileManager     = QiscusFileManager.shared
    public static var database  : QiscusDatabaseManager = QiscusDatabaseManager.shared
    static var network          : NetworkManager        = NetworkManager()
    static var worker           : QiscusWorkerManager   = QiscusWorkerManager()
    static var heartBeat        : QiscusHeartBeat?      = nil
    static var heartBeatSync    : QiscusSyncEventInterval?      = nil
    public static var delegate  : QiscusCoreDelegate? {
        get {
            return eventManager.delegate
        }
        set {
            eventManager.delegate = newValue
        }
    }
    
    public static var eventdelegate  : QiscusCoreEventDelegate? {
        get {
            return eventManager.eventDelegate
        }
        set {
            eventManager.eventDelegate = newValue
        }
    }
    
   public var reachability:QiscusReachability?
    
    class func setupReachability(){
        QiscusCore.shared.reachability = QiscusReachability()
        
        
        QiscusCore.shared.reachability?.whenReachable = { reachability in
            DispatchQueue.main.async {
                if reachability.isReachableViaWiFi {
                    QiscusLogger.debugPrint("connected via wifi")
                } else {
                    QiscusLogger.debugPrint("connected via cellular data")
                }
                
                if let reachable = QiscusCore.shared.reachability {
                    if reachable.isReachable {
                        
                        DispatchQueue.main.asyncAfter(deadline: .now()+3, execute: {
                            if QiscusCore.hasSetupUser() && ConfigManager.shared.isConnectedMqtt == false && QiscusCore.isRealtimeEnabled == true {
                               //connection internet = true
                               if let user = QiscusCore.getProfile(), QiscusCore.realtime.canReconnectWithoutNewMQTTClient {
                                   // Phoenix modes: Phoenix reconnects by itself and a connected MQTT
                                   // client (both) must not be replaced by retryConnect's setup
                                   QiscusCore.realtime.connect(username: user.email, password: user.token)
                               } else if let user = QiscusCore.getProfile() {
                                   // connect qiscus realtime server
                                   QiscusCore.retryConnect { (success) in
                                       if success == true{
                                           if let user = QiscusCore.getProfile() {
                                               // connect qiscus realtime server
                                               QiscusCore.realtime.connect(username: user.email, password: user.token)
                                               QiscusLogger.debugPrint("try reconnect Qiscus realtime")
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
        QiscusCore.shared.reachability?.whenUnreachable = { reachability in
            QiscusLogger.debugPrint("no internet connection")
        }
        do {
            try  QiscusCore.shared.reachability?.startNotifier()
        } catch {
            QiscusLogger.debugPrint("Unable to start network notifier")
        }
    }

    public static var enableEventReport : Bool = false
    public static var enableRealtime : Bool = true
    public static var enableSync : Bool = true
    public static var enableSyncEvent : Bool = false
    public static var enableAutoRefreshToken : Bool = true
    public static var enableRefreshToken : Bool = false
    public static var isConfigLoaded : Bool = false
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
    private static let realtimeConfigLock = NSLock()
    private static var realtimeConfigStorage = RealtimeConfigState()
    /// Consistent copy of the realtime fields of /config. Thread safe. Read it once when more
    /// than one field is needed, so they all come from the same /config answer.
    static var realtimeConfig : RealtimeConfigState {
        realtimeConfigLock.lock()
        defer { realtimeConfigLock.unlock() }
        return realtimeConfigStorage
    }
    static var realtimeTransport : QiscusRealtimeTransportMode { return realtimeConfig.transport }
    static var realtimeURL : String { return realtimeConfig.url }
    static var realtimeConfigFromServer : Bool { return realtimeConfig.fromServer }

    /// Effective realtime switch. `enableRealtime` keeps the server value (it is what the
    /// MQTT broker follows); only a "phoenix" app, for which the server forces
    /// enable_realtime=false, is realtime when its Phoenix url is valid.
    static var isRealtimeEnabled : Bool {
        let config = QiscusCore.realtimeConfig
        return RealtimeTransportSelector.isRealtimeEnabled(serverEnableRealtime: QiscusCore.enableRealtime,
                                                           configured: config.transport,
                                                           url: config.url)
    }

    public static var fromSetupWithCustomServer : Bool = false
    public static var reconnectCounter : Int = 0
    public static var maxDayPeriodicClearLocalDB : Int = 7 //by default 7 days
    
    public static var maxErrorCountInvalidToken : Int = 0
    
    @available(*, deprecated, message: "will soon become unavailable.")
    public static var enableDebugPrint: Bool = false
    public class func enableDebugMode(value : Bool = false){
        QiscusCore.enableDebugPrint = value
    }
    
    private func heartBeatForSync(timeInterval : Double = 30){
        QiscusCore.heartBeatSync = QiscusSyncEventInterval.init(timeInterval: timeInterval)
        QiscusCore.heartBeatSync?.eventHandler = {
            QiscusCore.worker.resumeSyncEvent()
        }
        QiscusCore.heartBeatSync?.resume()
    }
    
    private class func getBrokerLBUrl(onSuccess: @escaping (String) -> Void, onError:  @escaping (QError) -> Void){

        network.getBrokerLBUrl(url: (config.server?.brokerLBUrl)!, onSuccess: { (brokerlLb) in
            onSuccess(brokerlLb)
        }) { (error) in
            onError(error)
        }
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter WithAppID: Qiscus SDK App ID
    @available(*, deprecated, message: "will soon become unavailable.")
    public class func setup(WithAppID id: String, server: QiscusServer? = nil) {
        if Thread.isMainThread {
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "running in main thread with time \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "running in background thread with time \(QiscusLogger.getDateTime())")
        }
        
        if QiscusCore.hasSetupUser() == true {
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "start with was login \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "start with no login \(QiscusLogger.getDateTime())")
        }
        
        config.appID    = id
        config.eventdelegate = self.eventdelegate
        reconnectCounter = 0
        
        if let _server = server {
            config.server = _server
        }else {
            config.server   = QiscusServer(url: URL.init(string: "https://api.qiscus.com")!, realtimeURL: self.defaultRealtimeURL, realtimePort: 1885, brokerLBUrl: self.defaultBrokerUrl)
        }
        
        if QiscusCore.hasSetupUser(){
            checkLastClearDB()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start check QiscusCore.isLogined \(QiscusLogger.getDateTime())")
        self.fromSetupWithCustomServer = true
        
        QiscusThread.background {
            if QiscusCore.isLogined{
                // Populate data from db
                QiscusCore.database.loadData()
            }
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "finish loadData() \(QiscusLogger.getDateTime())")
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setup(WithAppID)", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
        }
        
        
       getAppConfig()
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter WithAppID: Qiscus SDK App ID
    public class func setup(AppID: String) {
        if Thread.isMainThread {
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "running in main thread with time \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "running in background thread with time \(QiscusLogger.getDateTime())")
        }
        
        if QiscusCore.hasSetupUser() == true {
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "start with was login \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "start with no login \(QiscusLogger.getDateTime())")
        }
        
        config.appID    = AppID
        config.eventdelegate = self.eventdelegate
        reconnectCounter = 0
        
        
        config.server   = QiscusServer(url: URL.init(string: "https://api.qiscus.com")!, realtimeURL: self.defaultRealtimeURL, realtimePort: 1885, brokerLBUrl: self.defaultBrokerUrl)
        
        if QiscusCore.hasSetupUser(){
            checkLastClearDB()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start check QiscusCore.isLogined \(QiscusLogger.getDateTime())")
        self.fromSetupWithCustomServer = true
        
        QiscusThread.background {
            if QiscusCore.isLogined{
                // Populate data from db
                QiscusCore.database.loadData()
            }
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "finish loadData() \(QiscusLogger.getDateTime())")
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setup()", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
        }
        
        getAppConfig()
    }
    
    /// set your app Qiscus APP ID, always set app ID everytime your app lounch. \nAfter login successculy, no need to setup again
    ///
    /// - Parameter
    /// AppID: Qiscus SDK App ID
    /// baseUrl: baseUrl
    /// brokerUrl: brokerUrl for example realtime-jogja.qiscus.com
    /// brokerLBUrl: brokerLBUrl is optional, default using urlLB from qiscus
    
    public class func setupWithCustomServer(AppID: String, baseUrl: URL, brokerUrl: String, brokerLBUrl: String?) {
        
        if Thread.isMainThread {
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "running in main thread with time \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "running in background thread with time \(QiscusLogger.getDateTime())")
        }
        
        if QiscusCore.hasSetupUser() == true {
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start with was login \(QiscusLogger.getDateTime())")
        }else{
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start with no login \(QiscusLogger.getDateTime())")
        }
        
        config.appID    = AppID
        config.eventdelegate = self.eventdelegate
        reconnectCounter = 0
        
        if brokerLBUrl != nil{
            config.server   = QiscusServer(url: baseUrl, realtimeURL: brokerUrl, realtimePort: 1885, brokerLBUrl: brokerLBUrl)
            
        }else{
            config.server   = QiscusServer(url: baseUrl, realtimeURL: brokerUrl, realtimePort: 1885, brokerLBUrl: nil)
                //realtime.setup(appName: AppID)
        }
        
        if QiscusCore.hasSetupUser(){
            checkLastClearDB()
        }
        
        self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start check QiscusCore.isLogined \(QiscusLogger.getDateTime())")
        self.fromSetupWithCustomServer = true
        
        QiscusThread.background {
            if QiscusCore.isLogined{
                // Populate data from db
                QiscusCore.database.loadData()
            }
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "finish loadData() \(QiscusLogger.getDateTime())")
            
            self.eventdelegate?.onDebugEvent("InitQiscus-setupWithCustomServer", message: "start load getAppConfig \(QiscusLogger.getDateTime())")
            
        }
        
        getAppConfig()
    }
    
    private class func checkLastClearDB(){
        if let last = self.config.lastClearDB{
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy'-'MM'-'dd'T'HH':'mm':'ssZ"
            dateFormatter.timeZone = .current

            let dateString = last

            if let date = dateFormatter.date(from: dateString) {
                let dateNow = Date()
                let differerence = Calendar.current.dateComponents([.day], from: date, to: dateNow)
                if let dayDiff = differerence.day{
                    if dayDiff >= maxDayPeriodicClearLocalDB {
                        QiscusCore.database.clear()
                        //save to sharedPref
                        self.config.lastClearDB = self.getTimestamp()
                    }
                }
            }
        }else{
            QiscusCore.database.clear()
            //save to sharedPref
            self.config.lastClearDB = self.getTimestamp()
        }
    }
    
    private class func getTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat    = "yyyy-MM-dd'T'HH:mm:ssZ"
        formatter.timeZone      = TimeZone.current
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: Date())
    }
    
    /// Keeps only the realtime transport fields of /config. Shared by the first
    /// config load and the reload triggered by a Phoenix `transport_changed`.
    class func applyRealtimeConfig(_ appConfig: AppConfigModel) {
        let state = RealtimeConfigState(transport: appConfig.realtimeTransport,
                                        url: appConfig.realtimeURL,
                                        fromServer: true)
        realtimeConfigLock.lock()
        realtimeConfigStorage = state
        realtimeConfigLock.unlock()
    }

    /// Broker part of /config, applied again on a reload: a transport change flips
    /// enable_realtime and the broker (an app on "phoenix" gets broker_url
    /// "realtime-disabled.invalid" and an empty broker_lb_url, an app moving to "both"
    /// gets its real broker back). Same rules as the first load in getAppConfig().
    class func applyBrokerConfig(_ appConfig: AppConfigModel) {
        QiscusCore.enableRealtime = appConfig.enableRealtime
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
    class func reloadRealtimeConfig(completion: ((Bool) -> Void)? = nil) {
        network.getAppConfig(onSuccess: { (appConfig) in
            guard RealtimeTransportSelector.reloadAppliesConfig(transportKnown: appConfig.realtimeTransportKnown) else {
                QiscusLogger.errorPrint("reload config for realtime transport ignored, realtime_transport is unknown or missing")
                completion?(false)
                return
            }
            applyBrokerConfig(appConfig)
            applyRealtimeConfig(appConfig)
            // the switch may report a connection state: same queue as the MQTT callbacks
            DispatchQueue.main.async { realtime.configReloaded() }
            completion?(true)
        }, onError: { (error) in
            QiscusLogger.errorPrint("failed to reload config for realtime transport, \(error.message)")
            completion?(false)
        })
    }

    private class func getAppConfig(){
        network.getAppConfig(onSuccess: { (appConfig) in
            QiscusCore.enableEventReport = appConfig.enableEventReport
            QiscusCore.enableRealtime = appConfig.enableRealtime
            QiscusCore.enableSync = appConfig.enableSync
            QiscusCore.enableSyncEvent = appConfig.enableSyncEvent
            QiscusCore.enableAutoRefreshToken = appConfig.autoRefreshToken
            QiscusCore.enableRefreshToken = appConfig.enableRefreshToken
            QiscusCore.applyRealtimeConfig(appConfig)

            QiscusCore.isConfigLoaded = true
            NotificationCenter.default.post(name: NSNotification.Name("QiscusCoreConfigLoaded"), object: nil)
            
            //check old and new appServer
            if let oldConfig = config.server {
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
                if appConfig.brokerLBURL != "" {
                    if let brokerLB = oldConfig.brokerLBUrl{
                        if brokerLB.range(of: appConfig.brokerLBURL) == nil {
                            //using new brokerLBURL
                            newBrokerLBURL = appConfig.brokerLBURL
                        }
                    }
                }
                
                //check for brokerURL
                if appConfig.brokerURL != "" {
                    if let brokerURL = oldConfig.realtimeURL{
                        if brokerURL.range(of: appConfig.brokerURL) == nil {
                            //using new realtimeURL or brokerURL
                            newBrokerURL = appConfig.brokerURL
                        }
                    }
                }
                
                config.server = QiscusServer(url: newBaseUrl, realtimeURL: newBrokerURL, realtimePort: 1885, brokerLBUrl: newBrokerLBURL)
                
                if appConfig.enableRealtime == true {
                    if let appID = config.appID {
                        realtime.setup(appName: appID)
                    }
                }
            }
           
            // Background sync when realtime off
            self.config.syncInterval = (appConfig.syncInterval / 1000)
            QiscusCore.heartBeat = QiscusHeartBeat.init(timeInterval: config.syncInterval)
            QiscusCore.heartBeat?.eventHandler = {
                QiscusLogger.debugPrint("Bip")
                QiscusCore.worker.resume()
            }
            QiscusCore.heartBeat?.resume()
            
            QiscusCore.shared.heartBeatForSync(timeInterval: (appConfig.syncOnConnect / 1000))
            
            QiscusCore.setupReachability()
            
            if QiscusCore.isLogined {
                self.checkExpiredToken()
            }

            // switch transport when connect() already ran before the config arrived
            // (main queue: the switch may report a connection state, like the MQTT callbacks)
            DispatchQueue.main.async { realtime.configReloaded() }

            self.eventdelegate?.onDebugEvent("InitQiscus-getAppConfig()", message: "finish load getAppConfig \(QiscusLogger.getDateTime())")
            
        }) { (error) in
            QiscusCore.isConfigLoaded = true
            NotificationCenter.default.post(name: NSNotification.Name("QiscusCoreConfigLoaded"), object: nil)
            
            self.eventdelegate?.onDebugEvent("InitQiscus-getAppConfig()", message: "finish error load getAppConfig \(QiscusLogger.getDateTime()) with error =\(error.message)")
            
            if let appID = config.appID {
                realtime.setup(appName: appID)
            }
            
            // Background sync when realtime off
            QiscusCore.heartBeat = QiscusHeartBeat.init(timeInterval: config.syncInterval)
            QiscusCore.heartBeat?.eventHandler = {
                QiscusLogger.debugPrint("Bip")
                QiscusCore.worker.resume()
            }
            QiscusCore.heartBeat?.resume()
            
            QiscusCore.shared.heartBeatForSync()
            
            QiscusCore.setupReachability()
            
            if QiscusCore.isLogined {
                self.checkExpiredToken()
            }
        }
    }
    
    private class func checkExpiredToken(){
        //1. check appConfig about token expired enable or disable
        if enableAutoRefreshToken == true && enableRefreshToken == true {
            let tokenExpiresAt = QiscusCore.getUserData()?.tokenExpiresAt ?? ""
            
            if !tokenExpiresAt.isEmpty{
                let dateFormatter = DateFormatter()
                dateFormatter.dateFormat = "yyyy'-'MM'-'dd'T'HH':'mm':'ssZ"
                dateFormatter.timeZone = .current
                if let date = dateFormatter.date(from: tokenExpiresAt) {
                    let dateFormatter2 = DateFormatter()
                    dateFormatter2.dateFormat = "dd/MM/yy"
                    let dateString = dateFormatter2.string(from: date)
                    
                    var relativeDate = ""
                    
                    let formatter = RelativeDateTimeFormatter()
                    formatter.unitsStyle = .full
                    let components = formatter.calendar.dateComponents([.year, .month, .day], from: date)
                    relativeDate = formatter.localizedString(for: date, relativeTo: Date())
                    
                    
                    if Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date) || Calendar.current.isDateInTomorrow(date) ||
                        relativeDate.contains("day ago") || relativeDate.contains("days ago") ||
                        relativeDate.contains("weeks ago") || relativeDate.contains("week ago") ||
                        relativeDate.contains("month ago") || relativeDate.contains("months ago") ||
                        relativeDate.contains("year ago") || relativeDate.contains("years ago") ||
                        relativeDate.contains("was expired") {
                        print("sudah lewat waktu expired")
                        // call api refreshToken
                        QiscusCore.shared.refreshToken { success in
                            
                        } onError: { error in
                            if error.message.lowercased() == "refresh token invalid".lowercased() || error.message.lowercased() == "The request timed out.".lowercased(){
                                //ignored
                            }else{
                                if let delegate = QiscusCore.delegate {
                                    delegate.onRefreshToken(event: QiscusRefreshTokenEvent.isUnauthorized)
                                }
                            }
                        }

                    }else{
                        print("\(dateString)")
                    }
                }

            }
            
        }
        
       
    
    }

    public class func setCustomHeader(values : [String: Any]){
        config.customHeader = values
    }
    
    /// Connect to qiscus server
    ///
    /// - Parameter delegate: qiscuscore delegate to listen the event
    /// - Returns: true if success connect, please make sure you already login before connect.
    public class func connect(delegate: QiscusConnectionDelegate? = nil) -> Bool {
        // check user login
        if let user = getProfile() {
            // setup configuration
//            if let appid = ConfigManager.shared.appID {
//                QiscusCore.setup(WithAppID: appid)
//            }
            // set delegate
            eventManager.connectionDelegate = delegate
            // connect qiscus realtime server
            realtime.connect(username: user.email, password: user.token)
            return true
        }else {
            return false
        }
    }
    
    public class func retryConnect(_ onSuccess: @escaping (Bool) -> Void){
        if let appID = config.appID{
            guard let checkConfig = config.server else {
                onSuccess(false)
                return
            }
            if checkConfig.brokerLBUrl != nil{
                getBrokerLBUrl(onSuccess: { (url) in
                    config.server   = QiscusServer(url: checkConfig.url, realtimeURL: url, realtimePort: 1885, brokerLBUrl: checkConfig.brokerLBUrl)
                    realtime.setup(appName: appID)
                    onSuccess(true)
                }) { (error) in
                    onSuccess(true)
                    realtime.setup(appName: appID)
                }
            }else{
                realtime.setup(appName: appID)
                onSuccess(true)
            }
            
        }else{
            onSuccess(false)
            QiscusLogger.errorPrint("please setup APPID first")
        }
        
    }
    
    /// Sync Time interval, by default is 5s. every 5 sec will be sync when realtime server is disconnect
    ///
    /// - Parameter interval: time interval, by default is 30s
    @available(*, deprecated, message: "will soon become unavailable.")
    public class func setSync(interval: TimeInterval) {
        config.syncInterval = interval
    }
    
    /// Sync Time interval, by default is 30s. every 30 sec will be sync when realtime server is disconnect
    ///
    /// - Parameter interval: time interval, by default is 30s
    public class func setSyncInterval(interval: TimeInterval) {
        config.syncInterval = interval
    }
    
    // MARK: Auth

    /// Get Nonce from SDK server. use when login with JWT
    ///
    /// - Parameter completion: @escaping with Optional(QNonce) and String Optional(error)
    @available(*, deprecated, message: "will soon become unavailable.")
    public class func getNonce(onSuccess: @escaping (QNonce) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
       
        if QiscusCore.hasSetupUser(){
            QiscusCore.shared.stopQiscusCore()
        }
        
        network.getNonce(onSuccess: onSuccess, onError: onError)
    }
    
    // MARK: Auth
    
    /// Get JWTNonce from SDK server. use when login with JWT
    ///
    /// - Parameter completion: @escaping with Optional(QNonce) and String Optional(error)
    public class func getJWTNonce(onSuccess: @escaping (QNonce) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        
        if QiscusCore.hasSetupUser(){
            QiscusCore.shared.stopQiscusCore()
        }
        
        network.getNonce(onSuccess: onSuccess, onError: onError)
    }
    
    /// SDK Login or Register with userId and passkey, if new user register you can set username and avatar The handler to be called once the request has finished.
    /// - parameter userID              : must be unique per appid, exm: email, phonenumber, udid.
    /// - userKey                       : user password
    /// - parameter completion          : The code to be executed once the request has finished, also give a user object and error.
    ///
    @available(*, deprecated, message: "will soon become unavailable.")
    public class func loginOrRegister(userID: String, userKey: String, username: String? = nil, avatarURL: URL? = nil, extras: [String:Any]? = nil, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        
        if QiscusCore.hasSetupUser(){
            QiscusCore.shared.stopQiscusCore()
        }
        
        network.login(email: userID, password: userKey, username: username, avatarUrl: avatarURL?.absoluteString, extras: extras, onSuccess: { (user) in
            // save user in local
            ConfigManager.shared.user = user
            ConfigManager.shared.lastClearDB = self.getTimestamp()
            QiscusCore.maxErrorCountInvalidToken = 0
            realtime.connect(username: user.email, password: user.token)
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
    public class func setUser(userId: String, userKey: String, username: String? = nil, avatarURL: URL? = nil, extras: [String:Any]? = nil, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        
        if QiscusCore.hasSetupUser(){
            QiscusCore.shared.stopQiscusCore()
        }
        
        network.login(email: userId, password: userKey, username: username, avatarUrl: avatarURL?.absoluteString, extras: extras, onSuccess: { (user) in
            // save user in local
            ConfigManager.shared.user = user
            ConfigManager.shared.lastClearDB = self.getTimestamp()
            QiscusCore.maxErrorCountInvalidToken = 0
            realtime.connect(username: user.email, password: user.token)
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
    public class func login(withIdentityToken token: String, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        network.login(identityToken: token, onSuccess: { (user) in
            // save user in local
            ConfigManager.shared.user = user
            ConfigManager.shared.lastClearDB = self.getTimestamp()
            QiscusCore.maxErrorCountInvalidToken = 0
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
    public class func setUserWithIdentityToken(token: String, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if config.appID == nil {
            fatalError("You need to set App ID")
        }
        network.login(identityToken: token, onSuccess: { (user) in
            // save user in local
            ConfigManager.shared.user = user
            ConfigManager.shared.lastClearDB = self.getTimestamp()
            QiscusCore.maxErrorCountInvalidToken = 0
            onSuccess(user)
        }) { (error) in
            onError(error)
        }
    }
    
    /// Disconnect or logout
    ///
    /// - Parameter completionHandler: The code to be executed once the request has finished, also give a user object and error.
    @available(*, deprecated, message: "will soon become unavailable.")
    public static func logout(completion: @escaping (QError?) -> Void) {
        QiscusCore.shared.flowLogOut { error in
            completion(nil)
        }
    }
    
    /// Disconnect or logout
    ///
    /// - Parameter completionHandler: The code to be executed once the request has finished, also give a user object and error.
    public static func clearUser(completion: @escaping (QError?) -> Void) {
        QiscusCore.shared.flowLogOut { error in
            completion(nil)
        }
    }
    
    private func flowLogOut(completion: @escaping (QError?) -> Void){
        if QiscusCore.enableRefreshToken == true {
            QiscusCore.maxErrorCountInvalidToken = 0
            QiscusCore.shared.logout { success in
                self.stopQiscusCore()
                completion(nil)
            } onError: { error in
                self.stopQiscusCore()
                completion(nil)
            }
        }else{
            self.stopQiscusCore()
            completion(nil)
        }
    }
    
    private func stopQiscusCore(){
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
        QiscusCore.realtime.resetForLogout()
        QiscusCore.shared.publishOnlinePresence(isOnline: false)

        // clear room and comment
        QiscusCore.database.clear()
        // clear config
        ConfigManager.shared.clearConfig()
        // realtime disconnect
        QiscusCore.defaultUserMqtt = ""
        QiscusCore.defaultPassMqtt = ""
        QiscusCore.defaultRealtimeIdMqtt = ""
        QiscusCore.mqttLoginToken = ""
        QiscusCore.realtime.disconnect()
        
        
    }
    
    public static func openRealtimeConnection() -> Bool{
        if let user = getProfile() {
            ConfigManager.shared.isEnableDisableRealtimeManually = true
            if ConfigManager.shared.isConnectedMqtt == false {
                realtime.connect(username: user.email, password: user.token)
            }
            return true
        }else {
            return false
        }
    }
    
    public static func closeRealtimeConnection() -> Bool{
        if hasSetupUser(){
            if ConfigManager.shared.isConnectedMqtt == true{
                self.realtime.disconnect()
                ConfigManager.shared.isEnableDisableRealtimeManually = false
                return true
            }else{
                //already disconnect
                return true
            }
        }else{
            return false
        }
    }
    
    /// check already logined
    ///
    /// - Returns: return true if already login
    @available(*, deprecated, message: "will soon become unavailable.")
    public static var isLogined : Bool {
        get {
            if let user = getProfile(){
                if !user.token.isEmpty{
                     return true
                }else{
                    return false
                }
            }else{
                if self.fromSetupWithCustomServer == true {
                    self.eventdelegate?.onDebugEvent("InitQiscus-isLogined()", message: "finish check QiscusCore.isLogined return false \(QiscusLogger.getDateTime())")
                    
                    self.fromSetupWithCustomServer = false // just firstTime when call QiscusCoreWithCustomeServer()
                }
                
                return false
            }
        }
    }
    
    /// check already logined
    ///
    /// - Returns: return true if already login
    public class func hasSetupUser() -> Bool{
        if let user = QiscusCore.getProfile(){
            if !user.token.isEmpty{
                return true
            }else{
                return false
            }
        }else{
            return false
        }
    }
    
    /// Register device token Apns or Pushkit
    ///
    /// - Parameters:
    ///   - deviceToken: device token
    ///   - completion: The code to be executed once the request has finished
    @available(*, deprecated, message: "will soon become unavailable.")
    public func register(deviceToken : String, isDevelopment:Bool = false, bundleId : String = "", onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        if QiscusCore.isLogined {
            QiscusCore.network.registerDeviceToken(deviceToken: deviceToken, isDevelopment: isDevelopment, bundleId : bundleId , onSuccess: { (success) in
                QiscusCore.config.deviceToken = deviceToken
                onSuccess(success)
            }) { (error) in
                onError(error)
            }
        }else{
            onError(QError(message: "please login Qiscus first before register deviceToken"))
        }
    }
    
    /// Register device token Apns or Pushkit
    ///
    /// - Parameters:
    ///   - token: device token
    ///   - isDevelopment : default is false / using production
    ///   - completion: The code to be executed once the request has finished
    public func registerDeviceToken(token : String, isDevelopment:Bool = false, bundleId : String = "", onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        if QiscusCore.isLogined {
            var bundleID = ""
            if bundleId.isEmpty {
                bundleID = Bundle.main.bundleIdentifier ?? ""
            }else{
                bundleID = bundleId
            }
            
            let deviceId = getUUID(bundleId: bundleID) ?? ""
            QiscusCore.network.registerDeviceToken(deviceToken: token, isDevelopment: isDevelopment, bundleId: bundleID, deviceId: deviceId, onSuccess: { (success) in
                onSuccess(success)
            }) { (error) in
                onError(error)
            }
        }else{
            onError(QError(message: "please login Qiscus first before register deviceToken"))
        }
    }
    
    /// Creates a new unique user identifier or retrieves the last one created
    private func getUUID(bundleId : String) -> String? {

        // create a keychain helper instance
        let keychain = QKeychainAccess()

        // this is the key we'll use to store the uuid in the keychain
        let uuidKey = "\(bundleId).unique_uuid"

        // check if we already have a uuid stored, if so return it
        if let uuid = try? keychain.queryKeychainData(itemKey: uuidKey), uuid != nil {
            return uuid
        }

        // generate a new id
        guard let newId = UIDevice.current.identifierForVendor?.uuidString else {
            return nil
        }

        // store new identifier in keychain
        try? keychain.addKeychainData(itemKey: uuidKey, itemValue: newId)

        // return new id
        return newId
    }
    
    /// Remove device token
    ///
    /// - Parameters:
    ///   - deviceToken: device token
    ///   - isDevelopment : default is false / using production
    ///   - completion: The code to be executed once the request has finished
    @available(*, deprecated, message: "will soon become unavailable.")
    public func remove(deviceToken : String,  isDevelopment:Bool = false, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.removeDeviceToken(deviceToken: deviceToken, isDevelopment: isDevelopment, onSuccess: onSuccess, onError: onError)
    }
    
    /// Remove device token
    ///
    /// - Parameters:
    ///   - token: device token
    ///   - isDevelopment : default is false / using production
    ///   - completion: The code to be executed once the request has finished
    public func removeDeviceToken(token : String, isDevelopment:Bool = false, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.removeDeviceToken(deviceToken: token, isDevelopment: isDevelopment, onSuccess: onSuccess, onError: onError)
    }
    
    /// Sync comment
    ///
    /// - Parameters:
    ///   - lastCommentReceivedId: last comment id, to get id you can call QiscusCore.dataStore.getComments().
    ///   - order: "asc" or "desc" only, lowercase. If other than that, it will assumed to "desc"
    ///   - limit: limit number of comment by default 20
    ///   - completion: return object array of comment and return error if exist
    @available(*, deprecated, message: "will soon become unavailable.")
    public func sync(lastCommentReceivedId id: String = "", onSuccess: @escaping ([CommentModel]) -> Void, onError: @escaping (QError) -> Void) {
        if id.isEmpty {
            // get last comment id
            if let comment = QiscusCore.database.comment.all().last {
                QiscusCore.network.sync(lastCommentReceivedId: comment.id) { (comments, error) in
                    if let message = error {
                        onError(QError(message: message))
                    }else {
                        if let results = comments {
                            // Save comment in local
                            if results.count != 0 {
                                let reversedComments : [CommentModel] = Array(results.reversed())
                                QiscusCore.database.comment.save(reversedComments)
                            }
                            onSuccess(results)
                        }
                    }
                }
            }else {
                onError(QError(message: "call sync without parameter is not work, please try to set last comment id. Maybe comment in DB is empty"))
            }
        }else {
            QiscusCore.network.sync(lastCommentReceivedId: id) { (comments, error) in
                if let message = error {
                    onError(QError(message: message))
                }else {
                    if let results = comments {
                        // Save comment in local
                        if results.count != 0 {
                            let reversedComments : [CommentModel] = Array(results.reversed())
                            QiscusCore.database.comment.save(reversedComments)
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
    public func synchronize(lastMessageId id: String = "", onSuccess: @escaping ([CommentModel]) -> Void, onError: @escaping (QError) -> Void) {
        if id.isEmpty {
            // get last comment id
            if let comment = QiscusCore.database.comment.all().last {
                QiscusCore.network.sync(lastCommentReceivedId: comment.id) { (comments, error) in
                    if let message = error {
                        onError(QError(message: message))
                    }else {
                        if let results = comments {
                            // Save comment in local
                            if results.count != 0 {
                                let reversedComments : [CommentModel] = Array(results.reversed())
                                QiscusCore.database.comment.save(reversedComments)
                            }
                            onSuccess(results)
                        }
                    }
                }
            }else {
                onError(QError(message: "call sync without parameter is not work, please try to set last comment id. Maybe comment in DB is empty"))
            }
        }else {
            QiscusCore.network.sync(lastCommentReceivedId: id) { (comments, error) in
                if let message = error {
                    onError(QError(message: message))
                }else {
                    if let results = comments {
                        // Save comment in local
                        if results.count != 0 {
                            let reversedComments : [CommentModel] = Array(results.reversed())
                            QiscusCore.database.comment.save(reversedComments)
                        }
                        onSuccess(results)
                    }
                }
            }
        }
    }
    
    // MARK: User Profile
    
    /// get qiscus user from local storage
    ///
    /// - Returns: return nil when client not logined, and return object user when already logined
    @available(*, deprecated, message: "will soon become unavailable.")
    public static func getProfile() -> UserModel? {
        return ConfigManager.shared.user
    }
    
    /// Get Profile from server
    ///
    /// - Parameter completion: The code to be executed once the request has finished
    @available(*, deprecated, message: "will soon become unavailable.")
    public func getProfile(onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if ConfigManager.shared.appID != nil {
            if QiscusCore.isLogined {
                QiscusCore.network.getProfile(onSuccess: { (userModel) in
                    ConfigManager.shared.user = userModel
                    onSuccess(userModel)
                }) { (error) in
                    onError(error)
                }
            }else{
                onError(QError(message: "please login Qiscus first before register deviceToken"))
            }
        }else{
            onError(QError(message: "please setupAPPID first before call api"))
        }
        
    }
    
    // MARK: User Profile
    
    /// get qiscus user from local storage
    ///
    /// - Returns: return nil when client not logined, and return object user when already logined
    public static func getUserData() -> UserModel? {
        return ConfigManager.shared.user
    }
    
    /// Get Profile from server
    ///
    /// - Parameter completion: The code to be executed once the request has finished
    public func getUserData(onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if ConfigManager.shared.appID != nil {
            if QiscusCore.isLogined {
                QiscusCore.network.getProfile(onSuccess: { (userModel) in
                    ConfigManager.shared.user = userModel
                    onSuccess(userModel)
                }) { (error) in
                    onError(error)
                }
            }else{
                onError(QError(message: "please login Qiscus first before register deviceToken"))
            }
        }else{
            onError(QError(message: "please setupAPPID first before call api"))
        }
        
    }
    
    
    /// Start or stop typing in room,
    ///
    /// - Parameters:
    ///   - value: set true if user start typing, and false when finish
    ///   - roomID: room id where you typing
    @available(*, deprecated, message: "will soon become unavailable.")
    public func isTyping(_ value: Bool, roomID: String) {
        QiscusCore.realtime.isTyping(value, roomID: roomID)
    }
    
    /// Start or stop typing in room,
    ///
    /// - Parameters:
    ///   - value: set true if user start typing, and false when finish
    ///   - roomID: room id where you typing
    public func publishTyping(roomID: String, isTyping: Bool) {
        QiscusCore.realtime.isTyping(isTyping, roomID: roomID)
    }
    
    /// Set Online or offline
    ///
    /// - Parameter value: true if user online and false if offline
    @available(*, deprecated, message: "will soon become unavailable.")
    public func isOnline(_ value: Bool) {
        QiscusCore.realtime.isOnline(value)
    }
    
    /// publish Online or offline
    ///
    /// - Parameter value: true if user online and false if offline
    public func publishOnlinePresence(isOnline: Bool) {
        QiscusCore.realtime.isOnline(isOnline)
    }
    
    /// Set subscribe rooms
    ///
    /// - Parameter value: RoomModel
    @available(*, deprecated, message: "will soon become unavailable.")
    public func subcribeRooms(_ rooms: [RoomModel]) {
        QiscusCore.realtime.subscribeRoomsWithoutOnlineStatus(rooms: rooms)
    }
    
    /// Set subscribe subscribeChatRoom
    ///
    /// - Parameter value: array RoomModel
    public func subscribeChatRooms(_ rooms: [RoomModel]) {
        QiscusCore.realtime.subscribeRoomsWithoutOnlineStatus(rooms: rooms)
    }
    
    /// Set subscribe subscribeChatRoom
    ///
    /// - Parameter value: RoomModel 
    public func subscribeChatRoom(_ room: RoomModel) {
        QiscusCore.realtime.subscribeRoomsWithoutOnlineStatus(rooms: [room])
    }
    
    /// Set unSubcribeRoom rooms
    ///
    /// - Parameter value: array of RoomModel
    @available(*, deprecated, message: "will soon become unavailable.")
    public func unSubcribeRooms(_ rooms: [RoomModel]) {
        QiscusCore.realtime.unsubscribeRoomsWithoutOnlineStatus(rooms: rooms)
    }
    
    /// Set unSubcribeChatRoom rooms
    ///
    /// - Parameter value: array RoomModel
    public func unSubcribeChatRooms(_ rooms: [RoomModel]) {
        QiscusCore.realtime.unsubscribeRoomsWithoutOnlineStatus(rooms: rooms)
    }
    
    /// Set unSubcribeChatRoom rooms
    ///
    /// - Parameter value: RoomModel
    public func unSubcribeChatRoom(_ room: RoomModel) {
        QiscusCore.realtime.unsubscribeRoomsWithoutOnlineStatus(rooms: [room])
    }
    
    /// Set unSubcribeChatRoomChannel room
    ///
    /// - Parameter value: RoomModel
    public func unSubcribeChatRoomChannel(_ room: RoomModel) {
        QiscusCore.realtime.unsubscribeRoomsChannel(rooms: [room])
    }
    
    /// Set unSubcribeChatRoomChannels rooms
    ///
    /// - Parameter value: [RoomModel]
    public func unSubcribeChatRoomsChannel(_ room: [RoomModel]) {
        QiscusCore.realtime.unsubscribeRoomsChannel(rooms: room)
    }
    
    
    
    /// subscribe user online presence / online status
    ///
    /// - Parameter userId: userId
    public func subscribeUserOnlinePresence(userId : String){
        QiscusCore.realtime.subscribeUserOnlinePresence(userId: userId)
    }
    
    /// subscribe user online presence / online status
    ///
    /// - Parameter userIds: array of userId
    public func subscribeUserOnlinePresence(userIds : [String]){
        QiscusCore.realtime.subscribeUserOnlinePresence(userIds: userIds)
    }
    
    /// unSubscribe user online presence / online status
    ///
    /// - Parameter userId: userId
    public func unsubscribeUserOnlinePresence(userId : String){
        QiscusCore.realtime.unsubscribeUserOnlinePresence(userId: userId)
    }
    
    /// unSubscribe user online presence / online status
    ///
    /// - Parameter userIds: array of userId
    public func unsubscribeUserOnlinePresence(userIds : [String]){
        QiscusCore.realtime.unsubscribeUserOnlinePresence(userIds: userIds)
    }
    
    /// Update user profile
    ///
    /// - Parameters:
    ///   - displayName: nick name
    ///   - url: user avatar url
    ///   - completion: The code to be executed once the request has finished
    @available(*, deprecated, message: "will soon become unavailable.")
    public func updateProfile(username: String = "", avatarUrl url: URL? = nil, extras: [String : Any]? = nil, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if ConfigManager.shared.appID != nil {
            if QiscusCore.isLogined {
                QiscusCore.network.updateProfile(displayName: username, avatarUrl: url, extras: extras, onSuccess: { (userModel) in
                    ConfigManager.shared.user = userModel
                    onSuccess(userModel)
                }) { (error) in
                    onError(error)
                }
            }else{
                onError(QError(message: "please login Qiscus first before register deviceToken"))
            }
        }else{
            onError(QError(message: "please setupAppID first"))
        }
    }
    
    /// Update user profile
    ///
    /// - Parameters:
    ///   - name: nick name
    ///   - avatarURL: user avatar url
    ///   - extras : extrasData
    ///   - completion: The code to be executed once the request has finished
    public func updateUser(name: String = "", avatarURL: URL? = nil, extras: [String : Any]? = nil, onSuccess: @escaping (UserModel) -> Void, onError: @escaping (QError) -> Void) {
        if ConfigManager.shared.appID != nil {
            if QiscusCore.isLogined {
                QiscusCore.network.updateProfile(displayName: name, avatarUrl: avatarURL, extras: extras, onSuccess: { (userModel) in
                    ConfigManager.shared.user = userModel
                    onSuccess(userModel)
                }) { (error) in
                    onError(error)
                }
            }else{
                onError(QError(message: "please login Qiscus first before register deviceToken"))
            }
        }else{
            onError(QError(message: "please setupAppID first"))
        }
    }
    
    /// Get total unread count by user
    ///
    /// - Parameter completion: number of unread cout for all room
    @available(*, deprecated, message: "will soon become unavailable.")
    public func unreadCount(completion: @escaping (Int, QError?) -> Void) {
        QiscusCore.network.unreadCount(completion: completion)
    }
    
    /// Get total unread count by user
    ///
    /// - Parameter completion: number of unread cout for all room
    public func getTotalUnreadCount(completion: @escaping (Int, QError?) -> Void) {
        QiscusCore.network.unreadCount(completion: completion)
    }
    
    /// Block Qiscus User
    ///
    /// - Parameters:
    ///   - email: qiscus email user
    ///   - completion: Response object user and error if exist
    @available(*, deprecated, message: "will soon become unavailable.")
    public func blockUser(email: String, onSuccess: @escaping (MemberModel) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.blockUser(email: email, onSuccess: onSuccess, onError: onError)
    }
    
    /// Block Qiscus User
    ///
    /// - Parameters:
    ///   - userId: qiscus userId user
    ///   - completion: Response object user and error if exist
    public func blockUser(userId: String, onSuccess: @escaping (MemberModel) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.blockUser(email: userId, onSuccess: onSuccess, onError: onError)
    }
    
    /// Unblock Qiscus User
    ///
    /// - Parameters:
    ///   - email: qiscus email user
    ///   - completion: Response object user and error if exist
    @available(*, deprecated, message: "will soon become unavailable.")
    public func unblockUser(email: String, onSuccess: @escaping (MemberModel) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.unblockUser(email: email, onSuccess: onSuccess, onError: onError)
    }
    
    /// Unblock Qiscus User
    ///
    /// - Parameters:
    ///   - userId: qiscus userId user
    ///   - completion: Response object user and error if exist
    public func unblockUser(userId: String, onSuccess: @escaping (MemberModel) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.unblockUser(email: userId, onSuccess: onSuccess, onError: onError)
    }
    
    /// Get blocked user
    ///
    /// - Parameters:
    ///   - page: page for pagination
    ///   - limit: limit per page
    ///   - completion: Response array of object user and error if exist
    @available(*, deprecated, message: "will soon become unavailable.")
    public func listBlocked(page: Int?, limit:Int?, onSuccess: @escaping ([MemberModel]) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.getBlokedUser(page: page, limit: limit, onSuccess: onSuccess, onError: onError)
    }
    
    
    /// Get blocked user
    ///
    /// - Parameters:
    ///   - page: page for pagination
    ///   - limit: limit per page
    ///   - completion: Response array of object user and error if exist
    public func getBlockedUsers(page: Int?, limit:Int?, onSuccess: @escaping ([MemberModel]) -> Void, onError: @escaping (QError) -> Void) {
        QiscusCore.network.getBlokedUser(page: page, limit: limit, onSuccess: onSuccess, onError: onError)
    }
    
    /// Upload to qiscus server
    ///
    /// - Parameters:
    ///   - data: data file to upload
    ///   - filename: file Name
    ///   - onSuccess: return object file model when success
    ///   - onError: return QError
    ///   - progress: progress upload
    @available(*, deprecated, message: "will soon become unavailable.")
    public func upload(data : Data, filename: String, onSuccess: @escaping (FileModel) -> Void, onError: @escaping (QError) -> Void, progress: @escaping (Double) -> Void ) {
        QiscusCore.network.upload(data: data, filename: filename, onSuccess: onSuccess, onError: onError, progress: progress)
    }
    
    /// Upload to qiscus server
    ///
    /// - Parameters:
    ///   - file: data file to upload
    ///   - filename: file Name
    ///   - onSuccess: return object file model when success
    ///   - onError: return QError
    ///   - progress: progress upload
    public func upload(file : FileUploadModel, onSuccess: @escaping (FileModel) -> Void, onError: @escaping (QError) -> Void, progressListener: @escaping (Double) -> Void ) {
        
        guard let data = file.data else {
            onError(QError(message: "file data can't be empty"))
            return
        }
        
        if file.name.isEmpty {
            onError(QError(message: "file name can't be empty"))
            return
        }
        
        QiscusCore.network.upload(data: data, filename: file.name, onSuccess: onSuccess, onError: onError, progress: progressListener)
    }
    
    /// get ThumbnailURL
    ///
    /// - Parameters:
    ///   - url: url (support for image, video and pdf)
    ///   - onSuccess: return string url thumbnail when success
    public func getThumbnailURL(url : String, onSuccess: @escaping (String) -> Void, onError: @escaping (QError) -> Void){
        
        if url.isEmpty{
            onError(QError(message: "URL can't be empty"))
        }
        
        var thumbURL = url.replacingOccurrences(of: "/upload/", with: "/upload/w_320,h_320,c_limit/").replacingOccurrences(of: " ", with: "%20")
        let thumbUrlArr = thumbURL.split(separator: ".")
        
        var newThumbURL = ""
        var i = 0
        for thumbComponent in thumbUrlArr{
            if i == 0{
                newThumbURL += String(thumbComponent)
            }else if i < (thumbUrlArr.count - 1){
                newThumbURL += ".\(String(thumbComponent))"
            }else{
                newThumbURL += ".png"
            }
            i += 1
        }
        thumbURL = newThumbURL
        onSuccess(thumbURL)
    }
    
    /// getBlurryThumbnailURL
    ///
    /// - Parameters:
    ///   - url: url
    ///   - onSuccess: return string url thumbnail when success
    public func getBlurryThumbnailURL(url : String, onSuccess: @escaping (String) -> Void, onError: @escaping (QError) -> Void){
        
        if url.isEmpty{
            onError(QError(message: "URL can't be empty"))
        }
        
        var thumbURL = url.replacingOccurrences(of: "/upload/", with: "/upload/w_320,h_320,c_limit,e_blur:300/").replacingOccurrences(of: " ", with: "%20")
        let thumbUrlArr = thumbURL.split(separator: ".")
        
        var newThumbURL = ""
        var i = 0
        for thumbComponent in thumbUrlArr{
            if i == 0{
                newThumbURL += String(thumbComponent)
            }else if i < (thumbUrlArr.count - 1){
                newThumbURL += ".\(String(thumbComponent))"
            }else{
                newThumbURL += ".png"
            }
            i += 1
        }
        thumbURL = newThumbURL
        onSuccess(thumbURL)
    }
    

    
    /// Download
    ///
    /// - Parameters:
    ///   - url: url you want to download
    ///   - onSuccess: resturn local url after success download
    ///   - onProgress: progress download
    public func download(url: URL, onSuccess: @escaping (URL) -> Void, onProgress: @escaping (Float) -> Void) {
        QiscusCore.network.download(url: url, onSuccess: onSuccess, onProgress: onProgress)
    }
    
    /// getUsers
    ///
    /// - Parameters:
    ///   - limit: default 20
    ///   - page: default 1
    ///   - querySearch: default nil
    ///   - onSuccess: array of users and metaData
    ///   - onError: error when failed call api
    @available(*, deprecated, message: "will soon become unavailable.")
    public func getUsers(limit : Int? = 100, page: Int? = 1, querySearch: String? = nil,onSuccess: @escaping ([MemberModel], Meta) -> Void, onError: @escaping (QError) -> Void){
        QiscusCore.network.getUsers(limit: limit, page: page, querySearch: querySearch, onSuccess: onSuccess, onError: onError)
    }
    
    /// getUsers
    ///
    /// - Parameters:
    ///   - searchUsername: default nil
    ///   - page: page
    ///   - limit: limit min 0 max 100
    ///   - onSuccess: array of users and metaData
    ///   - onError: error when failed call api
    public func getUsers(searchUsername: String? = nil, page: Int, limit : Int,onSuccess: @escaping ([MemberModel], Meta) -> Void, onError: @escaping (QError) -> Void){
        QiscusCore.network.getUsers(limit: limit, page: page, querySearch: searchUsername, onSuccess: onSuccess, onError: onError)
    }
    
    // userPresence
    /// - Parameters:
    ///   - userIds: array userIds
    ///   - completion: Response array of QUserPresence
    public func getUserPresence(userIds : [String], onSuccess: @escaping ([QUserPresence]) -> Void, onError: @escaping (QError) -> Void ) {
        QiscusCore.network.getUserPresence(userIds: userIds) { (channels, error) in
            if let _channels = channels {
                onSuccess(_channels)
            }else{
                if let _error = error {
                    onError(QError(message: _error))
                }else {
                    onError(QError(message: "Unexpected Error"))
                }
            }
        }
    }
    
    public func refreshToken(onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void ){
    
        let refreshUserToken = QiscusCore.getUserData()?.refreshUserToken ?? ""
        let userID = QiscusCore.getUserData()?.email ?? ""
        if  userID.isEmpty == true || refreshUserToken.isEmpty == true {
            onError(QError(message: "Please force logout and setUser first"))
        }else{
            DispatchQueue.main.async {
                QiscusCore.realtime.unsubcribeCommentUpdateComemntNotification()
            }
           
            QiscusCore.network.refreshUserToken(userId: userID, refreshToken: refreshUserToken) { success in
                DispatchQueue.main.async {
                    QiscusCore.realtime.subcribeCommentUpdateComemntNotification()
                    // phoenix / both: user:me is bound to the old token, rebuild the Phoenix client
                    QiscusCore.realtime.userTokenChanged()
                }
               
                
                var id = ConfigManager.shared.syncId
                let latestComment = ConfigManager.shared.lastCommentId
                
                if latestComment != "" && id != "" {
                    if id.contains(latestComment) == true {
                        //id same
                    }else{
                        id = latestComment
                    }
                }else{
                    if latestComment != ""{
                        if id.isEmpty {
                            id = latestComment
                        }else{
                            if id.contains(latestComment) == true {
                                //id same
                            }else{
                                id = latestComment
                            }
                        }
                    }
                }
                
                self.sendPendingMessage { onNext in
                    QiscusCore.shared.synchronize(lastMessageId: id, onSuccess: { (comments) in
                        self.syncEvent()
                        if let c = comments.first {
                            ConfigManager.shared.syncId = c.id
                        }
                        QiscusLogger.debugPrint("success sync after refresh token")
                        onSuccess(success)
                    }, onError: { (error) in
                        QiscusLogger.errorPrint("sync error, \(error.message)")
                        onSuccess(success)
                    })
                }
            } onError: { error in
                onError(error)
            }
        }
    }
    
    //for automatic refresh token = true
    public func autoRefreshToken(onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void ){
    
        let refreshUserToken = QiscusCore.getUserData()?.refreshUserToken ?? ""
        let userID = QiscusCore.getUserData()?.email ?? ""
        if  userID.isEmpty == true || refreshUserToken.isEmpty == true {
            onError(QError(message: "Please force logout and setUser first"))
        }else{
            DispatchQueue.main.async {
                QiscusCore.realtime.unsubcribeCommentUpdateComemntNotification()
            }
           
            QiscusCore.network.refreshUserToken(userId: userID, refreshToken: refreshUserToken) { success in
                DispatchQueue.main.async {
                    QiscusCore.realtime.subcribeCommentUpdateComemntNotification()
                    // phoenix / both: user:me is bound to the old token, rebuild the Phoenix client
                    QiscusCore.realtime.userTokenChanged()
                }
               
                
                var id = ConfigManager.shared.syncId
                let latestComment = ConfigManager.shared.lastCommentId
                
                if latestComment != "" && id != "" {
                    if id.contains(latestComment) == true {
                        //id same
                    }else{
                        id = latestComment
                    }
                }else{
                    if latestComment != ""{
                        if id.isEmpty {
                            id = latestComment
                        }else{
                            if id.contains(latestComment) == true {
                                //id same
                            }else{
                                id = latestComment
                            }
                        }
                    }
                }
                
                QiscusCore.shared.synchronize(lastMessageId: id, onSuccess: { (comments) in
                    self.syncEvent()
                    if let c = comments.first {
                        ConfigManager.shared.syncId = c.id
                    }
                    QiscusLogger.debugPrint("success sync after refresh token")
                    onSuccess(success)
                }, onError: { (error) in
                    QiscusLogger.errorPrint("sync error, \(error.message)")
                    onSuccess(success)
                })
            } onError: { error in
                onError(error)
            }
        }
    }
    
    private func sendPendingMessage(onNext: @escaping (Bool) -> Void){
        guard let comments = QiscusCore.database.comment.find(status: .pending) else {
            onNext(true)
            return
        }
        
        if comments.count == 0 {
            onNext(true)
        }else{
            comments.forEach { (c) in
                // validation comment prevent id
                if c.uniqId.isEmpty { QiscusCore.database.comment.evaluate(); return }
                QiscusCore.shared.sendMessage(message: c, onSuccess: { (response) in
                    QiscusLogger.debugPrint("success send pending message \(response.uniqId)")
                    ConfigManager.shared.lastCommentId = response.id
                    
                    onNext(true)
                }, onError: { (error) in
                    QiscusLogger.errorPrint("failed send pending message \(c.uniqId)")
                    onNext(false)
                })
            }
        }
       
    }
    
    private func syncEvent() {
        if QiscusCore.isLogined && QiscusCore.enableSyncEvent == true{
            //sync event
            let id = ConfigManager.shared.syncEventId
            QiscusCore.network.synchronizeEvent(lastEventId: id, onSuccess: { (events) in
                if !events.isEmpty{
                    ConfigManager.shared.syncEventId = events.first!.id
                }
                
                events.forEach({ (event) in
                    DispatchQueue.global(qos: .background).sync {
                        if event.id == id { return }
                        
                        switch event.actionTopic {
                        case .deletedMessage :
                            let ids = event.getDeletedMessageUniqId()
                            ids.forEach({ (id) in
                                if let comment = QiscusCore.database.comment.find(uniqueId: id) {
                                    _ = QiscusCore.database.comment.delete(comment)
                                }
                            })
                            ConfigManager.shared.syncEventId = event.id
                        case .clearRoom:
                            let ids = event.getClearRoomUniqId()
                            ids.forEach({ (id) in
                                if let room = QiscusCore.database.room.find(uniqID: id) {
                                    _ = QiscusCore.database.comment.clear(inRoom: room.id, timestamp: event.timestamp)
                                }
                            })
                            ConfigManager.shared.syncEventId = event.id
                            
                        case .noActionTopic:
                            break
                            
                        case .sent:
                            break
                            
                        case .delivered:
                            event.updatetStatusMessage()
                        case .read:
                            event.updatetStatusMessage()
                        }
                        
                    }
                   
                })
            }) { (error) in
                QiscusLogger.errorPrint("sync error, \(error.message)")
            }
        }
    }
    
    public func logout(onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void ){
    
        let token = QiscusCore.getUserData()?.token ?? ""
        let userID = QiscusCore.getUserData()?.email ?? ""
        if  userID.isEmpty == true || token.isEmpty == true {
            onError(QError(message: "userId empty or token empty"))
        }else{
            QiscusCore.network.logout(userId: userID, token: token) { success in
                onSuccess(success)
            } onError: { error in
                onError(error)
            }
        }
    }
}
