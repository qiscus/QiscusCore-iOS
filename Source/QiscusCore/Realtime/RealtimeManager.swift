 //
//  RealtimeManager.swift
//  QiscusCore
//
//  Created by Qiscus on 09/08/18.
//

import Foundation
import QiscusRealtime
import UIKit

typealias _roomEvent = (RoomEvent) -> Void
typealias _roomTyping = (RoomTyping) -> Void
 
public class RealtimeManager {
    // weak: the QiscusCore instance owns its RealtimeManager (see QiscusCore.realtime)
    weak var qiscusCore : QiscusCore? = nil
   // static var shared : RealtimeManager = RealtimeManager()
   
    private var pendingSubscribeTopic : [RealtimeSubscribeEndpoint] = [RealtimeSubscribeEndpoint]()
    // Serializes all access to `pendingSubscribeTopic` to prevent concurrent
    // mutation crashes (e.g. resumePendingSubscribeTopic iterating while
    // another thread is appending from a subscribe call).
    private let pendingSubscribeTopicLock = NSRecursiveLock()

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
    var state : QiscusRealtimeConnectionState = QiscusRealtimeConnectionState.disconnected
    private var roomEvents : [String : _roomEvent] = [String : _roomEvent]()
    
    private var roomTypings : [String : _roomTyping] = [String : _roomTyping]()

    // CocoaMQTT (underlying QiscusRealtime transport) processes inbound
    // packets, including SUBACK / PUBACK / UNSUBACK, on its delegate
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
    func setup(appName: String) {
        // make sure realtime self.qiscusCore?.client still single object
       // if self.qiscusCore?.client != nil { return }
        var bundle = "0"
        if let bundleData = Bundle.main.infoDictionary?[kCFBundleNameKey as String] as? String{
            bundle = bundleData
        }

        let now = Int64(NSDate().timeIntervalSince1970 * 1000000000.0) // nano sec
        let clientID = "iosMQTT-\(bundle)-\(appName)-\(randomString(10))-\(now)"
        
        var config = QiscusRealtimeConfig(appName: appName, clientID: clientID)
        if let customServer = self.qiscusCore?.config.server?.realtimeURL {
            config.hostRealtimeServer = customServer
        }
        if let customPort = self.qiscusCore?.config.server?.realtimePort {
            config.port = customPort
        }
        self.qiscusCore?.client = QiscusRealtime.init(withConfig: config)
        QiscusRealtime.enableDebugPrint = self.qiscusCore?.enableDebugPrint ?? false
    }
    
    func randomString(_ n: Int) -> String {
        let digits = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890"
        return String(Array(0..<n).map { _ in digits.randomElement()! })
    }

    
    func disconnect() {
        guard let c = self.qiscusCore?.client else {
            return
        }
        mqttAsync { c.disconnect() }
        self.removeAllPendingSubscribeTopic()
    }
    
    func connect(username: String, password: String) {
        guard let c = self.qiscusCore?.client else {
            DispatchQueue.main.asyncAfter(deadline: .now()) {
                self.connect(username: username, password: password)
                return
            }
            return
        }
        
        if self.qiscusCore?.defaultUserMqtt.isEmpty == true || self.qiscusCore?.defaultPassMqtt.isEmpty == true {
            //active this code if api is ready
            self.qiscusCore?.network.getMqtt { mqttData in
                self.qiscusCore?.defaultUserMqtt = mqttData.usernameMQTT
                self.qiscusCore?.defaultPassMqtt = mqttData.passwordMQTT
                self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: mqttData.usernameMQTT, passwordMQTT: mqttData.passwordMQTT)
            } onError: { error in
                self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: self.qiscusCore?.defaultUserMqtt ?? "", passwordMQTT: self.qiscusCore?.defaultPassMqtt ?? "")
            }
        }else{
            self.subsribeAndConnect(clientRealtime: c, usernameSDK: username, passwordSDK: password, usernameMQTT: self.qiscusCore?.defaultUserMqtt ?? "", passwordMQTT: self.qiscusCore?.defaultPassMqtt ?? "")
        }

        
    }
    
    private func subsribeAndConnect(clientRealtime : QiscusRealtime, usernameSDK : String, passwordSDK : String, usernameMQTT : String, passwordMQTT : String){
        if self.qiscusCore?.enableRealtime == true{
            self.appendPendingSubscribeTopic(.comment(token: passwordSDK))
            self.appendPendingSubscribeTopic(.updateComment(token: passwordSDK))
            self.appendPendingSubscribeTopic(.notification(token: passwordSDK))
            
            if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
                mqttAsync {
                    if clientRealtime.isConnect == false {
                        clientRealtime.connect(usernameSDK: usernameSDK, passwordSDK: passwordSDK, usernameMQTT: usernameMQTT, passwordMQTT: passwordMQTT, delegate: self)
                    }
                }
            }
        } else {
            self.qiscusCore?.config.isConnectedMqtt = false
        }
    }
    
    /// The comment / update comment / notification topics are keyed by the user token:
    /// unsubscribe the ones of the old token before a token refresh ...
    func unsubcribeCommentUpdateComemntNotification(token: String){
        guard let c = self.qiscusCore?.client, !token.isEmpty else {
            return
        }
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            mqttAsync {
                c.unsubscribe(endpoint: .comment(token: token))
                c.unsubscribe(endpoint: .updateComment(token: token))
                c.unsubscribe(endpoint: .notification(token: token))
            }
        }
    }

    /// ... and subscribe the ones of the current (refreshed) token.
    func subcribeCommentUpdateComemntNotification(){
        guard let c = self.qiscusCore?.client else {
            return
        }
        if let user = self.qiscusCore?.getUserData(), !user.token.isEmpty {
            if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
                if !mqttSync({ c.subscribe(endpoint: .comment(token: user.token)) }) {
                    self.appendPendingSubscribeTopic(.comment(token: user.token))
                }
                if !mqttSync({ c.subscribe(endpoint: .updateComment(token: user.token)) }) {
                    self.appendPendingSubscribeTopic(.updateComment(token: user.token))
                }
                if !mqttSync({ c.subscribe(endpoint: .notification(token: user.token)) }) {
                    self.appendPendingSubscribeTopic(.notification(token: user.token))
                }
            }
        }
    }
    
    /// Subscribe comment(deliverd and read), typing by member in the room, and online status
    ///
    /// - Parameter rooms: array of rooms
    // MARK: TODO optimize, check already subscribe?
    func subscribeRooms(rooms: [QChatRoom]) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            for room in rooms {
                if room.type == .channel{
                    if let appId = self.qiscusCore?.config.appID {
                        if !mqttSync({ c.subscribe(endpoint: .roomChannel(AppId: appId, roomUniqueId: room.uniqueId)) }) {
                             self.appendPendingSubscribeTopic(.roomChannel(AppId: appId, roomUniqueId: room.uniqueId))
                             self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe room channel \(room.name), then queue in pending")
                        }
                    }
                }else{
                    // subscribe comment deliverd receipt
                    if !mqttSync({ c.subscribe(endpoint: .delivery(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.delivery(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event deliver event from room \(room.name), then queue in pending")
                    }
                    // subscribe comment read
                    if !mqttSync({ c.subscribe(endpoint: .read(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.read(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event read from room \(room.name), then queue in pending")
                    }
                    if !mqttSync({ c.subscribe(endpoint: .typing(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.typing(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event typing from room \(room.name), then queue in pending")
                    }

                    if !mqttSync({ c.subscribe(endpoint: .typingAI(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.typingAI(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event typingAI from room \(room.name), then queue in pending")
                    }
                    guard let participants = room.participants else { return }
                    for u in participants {
                        if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: u.id)) }) {
                            self.appendPendingSubscribeTopic(.onlineStatus(user: u.id))
                            self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe online status user \(u.id), then queue in pending")
                        }
                    }
                }
                
               
            }
            
            self.resumePendingSubscribeTopic()
        }
    }
    
    /// subscribe user online presence / online status
    ///
    /// - Parameter userId: userId
    func subscribeUserOnlinePresence(userId : String){
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: userId)) }) {
                self.appendPendingSubscribeTopic(.onlineStatus(user: userId))
                self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe online status user \(userId), then queue in pending")
            }
        }
    }
    
    /// subscribe user online presence / online status
    ///
    /// - Parameter userIds: array of userIds
    func subscribeUserOnlinePresence(userIds : [String]){
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            for userId in userIds {
                if !mqttSync({ c.subscribe(endpoint: .onlineStatus(user: userId)) }) {
                    self.appendPendingSubscribeTopic(.onlineStatus(user: userId))
                    self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe online status user \(userId), then queue in pending")
                }
            }
        }
        
    }
    
    func unsubscribeUserOnlinePresence(userId : String){
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            mqttAsync { c.unsubscribe(endpoint: .onlineStatus(user: userId)) }
        }
    }
    
    func unsubscribeUserOnlinePresence(userIds : [String]){
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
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
    func subscribeRoomsWithoutOnlineStatus(rooms: [QChatRoom]) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            for room in rooms {
                if room.type == .channel{
                    if let appId = self.qiscusCore?.config.appID {
                        if !mqttSync({ c.subscribe(endpoint: .roomChannel(AppId: appId, roomUniqueId: room.uniqueId)) }) {
                            self.appendPendingSubscribeTopic(.roomChannel(AppId: appId, roomUniqueId: room.uniqueId))
                            self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe room channel \(room.name), then queue in pending")
                        }
                    }
                }else{
                    // subscribe comment deliverd receipt
                    if !mqttSync({ c.subscribe(endpoint: .delivery(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.delivery(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event deliver event from room \(room.name), then queue in pending")
                    }
                    // subscribe comment read
                    if !mqttSync({ c.subscribe(endpoint: .read(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.read(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event read from room \(room.name), then queue in pending")
                    }
                    if !mqttSync({ c.subscribe(endpoint: .typing(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.typing(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event typing from room \(room.name), then queue in pending")
                    }

                    if !mqttSync({ c.subscribe(endpoint: .typingAI(roomID: room.id)) }) {
                        self.appendPendingSubscribeTopic(.typingAI(roomID: room.id))
                        self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event typingAI from room \(room.name), then queue in pending")
                    }
                }
            }
            
            self.resumePendingSubscribeTopic()
        }
    }
    
    func unsubscribeRooms(rooms: [QChatRoom]) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for room in rooms {
                    if room.type != .channel {
                        // unsubcribe room event
                        c.unsubscribe(endpoint: .delivery(roomID: room.id))
                        c.unsubscribe(endpoint: .read(roomID: room.id))
                        c.unsubscribe(endpoint: .typing(roomID: room.id))
                        c.unsubscribe(endpoint: .typingAI(roomID: room.id))
                        guard let participants = room.participants else { return }
                        for u in participants {
                            c.unsubscribe(endpoint: .onlineStatus(user: u.id))
                        }
                    }
                }
            }
        }
    }
    
    func unsubscribeRoomsChannel(rooms: [QChatRoom]) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            mqttAsync {
                for room in rooms {
                    if room.type == .channel {
                        if let appId = self.qiscusCore?.config.appID {
                            c.unsubscribe(endpoint: .roomChannel(AppId: appId, roomUniqueId: room.uniqueId))
                        }
                    }
                }
            }
        }
        
    }
    
    func unsubscribeRoomsWithoutOnlineStatus(rooms: [QChatRoom]) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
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
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            if !mqttSync({ c.publish(endpoint: .isTyping(value: value, roomID: roomID)) }) {
                self.qiscusCore?.qiscusLogger.errorPrint("failed to send typing to roomID \(roomID)")
            }
        }
    }
    
    func isOnline(_ value: Bool) {
        guard let c = self.qiscusCore?.client else {
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            if !mqttSync({ c.publish(endpoint: .onlineStatus(value: value)) }) {
                self.qiscusCore?.qiscusLogger.errorPrint("failed to send Online status")
            }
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
        guard let client = self.qiscusCore?.client else {
            return
        }
        guard self.qiscusCore?.config.isEnableDisableRealtimeManually == true else {
            return
        }

        self.qiscusCore?.qiscusLogger.debugPrint("Resume pending subscribe")
        pendingSubscribeTopicLock.lock()
        defer { pendingSubscribeTopicLock.unlock() }

        if !pendingSubscribeTopic.isEmpty {
            for (i,t) in pendingSubscribeTopic.enumerated().reversed() {
                if client.subscribe(endpoint: t) {
                    self.pendingSubscribeTopic.remove(at: i)
                }
            }
        }

        self.qiscusCore?.qiscusLogger.debugPrint("pendingSubscribeTopic count = \(pendingSubscribeTopic.count)")
    }
    
    // MARK : Typing event
    func subscribeTyping(roomID: String, onTyping: @escaping (RoomTyping) -> Void) {
        guard let c = self.qiscusCore?.client else { return }
        
        if let roomUser = self.qiscusCore?.database.room.find(id: roomID){
            if roomUser.type == RoomType.channel {
                return
            }
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            if mqttSync({ c.isConnect }) {
                if !mqttSync({ c.subscribe(endpoint: .typing(roomID: roomID)) }) {
                    self.appendPendingSubscribeTopic(.typing(roomID: roomID))
                    self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe event typing from room \(roomID), then queue in pending")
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
        if let roomUser = self.qiscusCore?.database.room.find(id: roomID){
            if roomUser.type == RoomType.channel {
                return
            }
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            guard let c = self.qiscusCore?.client else {
                return
            }
            // unsubcribe room event
            roomTypings.removeValue(forKey: roomID)
            mqttAsync { c.unsubscribe(endpoint: .typing(roomID: roomID)) }
        }
    }
    
    // MARK : Custom Event
    func subscribeEvent(roomID: String, onEvent: @escaping (RoomEvent) -> Void) {
        guard let c = self.qiscusCore?.client else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.subscribeEvent(roomID: roomID, onEvent: onEvent)
                return
            }
            return
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            if mqttSync({ c.isConnect }) {
                // subcribe user token to get new comment
                if !mqttSync({ c.subscribe(endpoint: .roomEvent(roomID: roomID)) }) {
                    self.appendPendingSubscribeTopic(.roomEvent(roomID: roomID))
                    self.qiscusCore?.qiscusLogger.errorPrint("failed to subscribe room Event, then queue in pending")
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
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                if self.roomEvents.count == 0 {
                    return
                }
                
                guard let c = self.self.qiscusCore?.client else {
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
        guard let c = self.qiscusCore?.client else {
            return false
        }
        
        if self.qiscusCore?.config.isEnableDisableRealtimeManually == true {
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
    public func didReceiveRoomDelete(roomID: String, data: String){
        guard let payload = toDictionary(text: data) else { return }
        if let room = self.qiscusCore?.database.room.find(id: roomID) {
            _ = self.qiscusCore?.database.message.clear(inRoom: room.id, timestamp: nil)
        }
    }

    public func didReceiveRoomEvent(roomID: String, data: String) {
        guard let payload = toDictionary(text: data) else { return }
        guard let postEvent = roomEvents[roomID] else { return }
        let event = RoomEvent(sender: payload["sender"] as? String ?? "", data: payload["data"] as? [String : Any] ?? ["":""])
        postEvent(event)
    }
    
    public func didReceiveUser(userEmail: String, isOnline: Bool, timestamp: String) {
        qiscusCore?.eventManager.gotEvent(email: userEmail, isOnline: isOnline, timestamp: timestamp)
    }

    public func didReceiveMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String) {
        self.updateMessageStatus(roomId: roomId, commentId: commentId, commentUniqueId: commentUniqueId, Status: Status, userEmail: userEmail, sourceMqtt: true)
    }
    
    func updateMessageStatus(roomId: String, commentId: String, commentUniqueId: String, Status: MessageStatus, userEmail: String, sourceMqtt: Bool = true) {
        guard let _comment = self.qiscusCore?.database.message.find(uniqueId: commentUniqueId) else { return }
        var _status : QMessageStatus? = nil
        switch Status {
        case .deleted:
            _status  = .deleted
            // delete from local
            _comment.status = .deleted
            _comment.isDeleted  = true
            _ = self.qiscusCore?.database.message.delete(_comment)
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
        if let room = self.qiscusCore?.database.room.find(id: roomId) {
            // very tricky, need to review v3, calculating comment status in backend for group rooms
            if let comments = self.qiscusCore?.database.message.find(roomId: roomId) {
                guard let user = self.qiscusCore?.getProfile() else {
                    return
                }
                
                guard let comment = self.qiscusCore?.database.message.find(id: commentId) else{
                    return
                }
                
                if room.type == .single {
                    if user.id.lowercased() == userEmail.lowercased(){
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
                                self.qiscusCore?.database.message.save([new])
                                self.qiscusCore?.eventManager.gotMessageStatus(comment: new) // patch hard update
                            }
                            
                        }
                    }
                }else if room.type == .group {
                    guard let participants = room.participants else {
                        self.qiscusCore?.network.getRoomById(roomId: room.id, onSuccess: { (room, comments) in
                            // save room
                            if let comments = comments {
                                room.lastComment = comments.first
                            }
                            
                            self.qiscusCore?.database.room.save([room])
                            
                            // save comments
                            var c = [QMessage]()
                            if let _comments = comments {
                                // save comments
                                self.qiscusCore?.database.message.save(_comments)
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
                            if userEmail != user.id {
                                // check if userEmail not me, update all
                                for participant in participants{
                                    participant.lastMessageDeliveredId = commentID
                                    self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                }
                            }else{
                                // else userEmail is me, just update participant me
                                for participant in participants{
                                    if participant.id == user.id {
                                        participant.lastMessageDeliveredId = commentID
                                        self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                    }
                                }
                            }
                        }
                        break
                    case .read:
                        if let commentID = Int(commentId){
                            if sourceMqtt == true {
                                if userEmail != user.id {
                                    // check if userEmail not me, update all
                                    for participant in participants{
                                        participant.lastMessageReadId = commentID
                                        participant.lastMessageDeliveredId = commentID
                                        self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                    }
                                }else{
                                   // else userEmail is me, just update participant me
                                    for participant in participants{
                                        if participant.id == user.id {
                                            participant.lastMessageReadId = commentID
                                            participant.lastMessageDeliveredId = commentID
                                            self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                        }
                                    }
                                }
                            }else{
                                if userEmail != comment.userEmail {
                                    // check if userEmail not same with sender
                                    for participant in participants{
                                        participant.lastMessageReadId = commentID
                                        participant.lastMessageDeliveredId = commentID
                                        self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                    }

                                }else if user.id == comment.userEmail {
                                    // check if sender is me
                                    for participant in participants{
                                        if participant.id == userEmail {
                                            participant.lastMessageReadId = commentID
                                            participant.lastMessageDeliveredId = commentID
                                            self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                        }
                                    }
                                } else if userEmail != comment.userEmail {
                                    //check if userEmail not same with comment sender
                                    for participant in participants{
                                        participant.lastMessageReadId = commentID
                                        participant.lastMessageDeliveredId = commentID
                                        self.qiscusCore?.database.participant.save([participant], roomID: roomId)
                                    }
                                }
                            }
                        }
                        break
                    case .deleted:
                        break
                    }
                    
                    var readUser = [QParticipant]()
                    var deliveredUser = [QParticipant]()
                    var sentUser = [QParticipant]()
                    
                    if let room = self.qiscusCore?.database.room.find(id: roomId){
                        for participant in room.participants!{
                            if let commentID = Int(commentId){
                                if participant.lastMessageReadId == commentID{
                                    readUser.append(participant)
                                }else if (participant.lastMessageDeliveredId == commentID){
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
                                        self.qiscusCore?.database.message.save([new])
                                        self.qiscusCore?.eventManager.gotMessageStatus(comment: new)
                                    }
                                    
                                }
                            }

                        }else{
                            if comment.status.intValue < status.intValue && userEmail.lowercased() !=  user.id.lowercased(){
                                // update all my comment status
                                comments.forEach { (c) in
                                    // check lastStatus and compare
                                    if c.status.intValue < status.intValue {
                                        let new = c
                                        // update comment
                                        new.status = .delivered
                                        self.qiscusCore?.database.message.save([new])
                                        self.qiscusCore?.eventManager.gotMessageStatus(comment: new)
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
    
    public func didReceiveMessage(data: String) {
        let json = ApiResponse.decode(string: data)
        let comment = QMessage(json: json, qiscusCore: self.qiscusCore)
        
        //check comment in db
        if let commentDB = self.qiscusCore?.database.message.find(id: comment.chatRoomId){
            //ignored for status sent from my self / after postComment
        }else{
            DispatchQueue.global(qos: .background).sync {
                self.qiscusCore?.database.message.save([comment])
            }
        }
        
        
    }
    
    public func didReceiveUpdatedMessage(data: String) {
        let json = ApiResponse.decode(string: data)
        let comment = QMessage(json: json, qiscusCore: self.qiscusCore)
        
        //check comment in db
        qiscusCore?.database.message.save([comment], publishEvent: true, isUpdateMessage: true)

    }
    
    public func didReceiveUser(typing: Bool, roomId: String, userEmail: String) {
        qiscusCore?.eventManager.gotTyping(roomID: roomId, user: userEmail, value: typing)
        
       //typing event from outside room
        if let room = self.qiscusCore?.database.room.find(id: roomId) {
            guard let member = self.qiscusCore?.database.participant.find(byEmail: userEmail) else { return }
            guard let postTyping = roomTypings[roomId] else { return }
            let typing = RoomTyping(roomID: roomId, user: member, typing: typing)
            postTyping(typing)
        }
        
    }
    
    public func didReceiveUserAI(roomId: String, data: String) {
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
        qiscusCore?.eventManager.gotTypingAI(roomID: roomId, user: userID, value: boolTyping, textMessage: textMessage, senderName : senderName)
        
       //typing event from outside room
        if let room = self.qiscusCore?.database.room.find(id: roomId) {
            guard let member = self.qiscusCore?.database.participant.find(byEmail: userID) else { return }
            guard let postTyping = roomTypings[roomId] else { return }
            let typing = RoomTyping(roomID: roomId, user: member, typing: boolTyping)
            postTyping(typing)
        }
    }
    
    public func connectionState(change state: QiscusRealtimeConnectionState) {
        self.qiscusCore?.qiscusLogger.debugPrint("Qiscus realtime connection state \(state.rawValue)")
        
        if state == .connecting {
            qiscusCore?.connectionDelegate?.onReconnecting()
        }
        
        self.state = state
        if let state : QiscusConnectionState = QiscusConnectionState(rawValue: state.rawValue) {
            qiscusCore?.connectionDelegate?.connectionState(change: state)
        }
        
        switch state {
        case .connected:
            self.qiscusCore?.reconnectCounter = 0
            self.qiscusCore?.config.isConnectedMqtt = true
            self.qiscusCore?.qiscusLogger.debugPrint("Qiscus realtime connected")
            DispatchQueue.main.async {
                let stateApp = UIApplication.value(forKeyPath: #keyPath(UIApplication.shared)) as! UIApplication
                let state = stateApp.applicationState
                
                if state == .active {
                    // foreground
                    self.qiscusCore?.shared.publishOnlinePresence(isOnline: true)
                }
            }
            
            if let room = self.qiscusCore?.activeChatRoom{
                self.qiscusCore?.shared.subscribeChatRoom(room)
            }
            
            resumePendingSubscribeTopic()
            qiscusCore?.connectionDelegate?.onConnected()
            
            break
        case .disconnected:
            self.qiscusCore?.qiscusLogger.debugPrint("Qiscus realtime disconnected")
            self.qiscusCore?.heartBeat?.resume()
            break
        default:
            break
        }
    }
    
    
    public func disconnect(withError err: Error?){
        self.qiscusCore?.config.isConnectedMqtt = false
        if let error = err{
            qiscusCore?.connectionDelegate?.onDisconnected(withError: QError(message: error.localizedDescription))
            if self.qiscusCore?.hasSetupUser() ?? true{
                if self.qiscusCore?.enableEventReport == true {
                    self.qiscusCore?.network.event_report(moduleName: "MQTT", event: "DISCONNECTED", message: error.localizedDescription, onSuccess: { (success) in
                        //success send report
                    }) { (error) in
                        self.qiscusCore?.qiscusLogger.debugPrint(error.message)
                    }
                }
            }
        }else{
             qiscusCore?.connectionDelegate?.onDisconnected(withError: nil)
        }
        
        if self.qiscusCore?.hasSetupUser() ?? true{
            if self.qiscusCore?.enableRealtime == true && self.qiscusCore?.config.isEnableDisableRealtimeManually == true{
                guard let core = self.qiscusCore else { return }
                if core.reconnectCounter >= 20 {
                    //stop call reconnect
                    return
                }
                core.retryConnect { [weak core] (success) in
                    guard success == true, let core = core, let user = core.getProfile() else { return }
                    let periode = core.reconnectCounter * 10
                    DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(periode)) { [weak core] in
                        guard let core = core else { return }
                        // connect qiscus realtime server
                        core.reconnectCounter += 1
                        core.realtime.connect(username: user.id, password: user.token)
                        core.qiscusLogger.debugPrint("try reconnect Qiscus realtime with server realtime from lb")
                    }
                }
            }
        }
    }

}

