//
//  QiscusConnectionDelegate.swift
//  QiscusCore
//
//  Created by Qiscus on 16/07/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import UIKit
import QiscusRealtime

public protocol QiscusConnectionDelegate {
    func connectionState(change state: QiscusConnectionState)
    func onConnected()
    func onReconnecting()
    func onDisconnected(withError err: QError?)
}

public enum QiscusConnectionState : String{
    case connecting     = "connecting"
    case connected      = "connected"
    case disconnected   = "disconnected"
}

public enum QiscusRefreshTokenEvent : String {
    case isUnauthorized = "unauthorized"
    case isTokenExpired = "tokenexpired"
    case isSuccessAutoRefreshToken = "success"
}

public protocol QiscusCoreEventDelegate {
    // MARK: Event debug
    ///
    /// - Parameters:
    ///   - event: event debug
    ///   - message: message debug
    func onDebugEvent(_ event: String, message: String)
}

public protocol QiscusCoreDelegate {
    // MARK: Event Room List
    
    /// new comment is comming
    ///
    /// - Parameters:
    ///   - room: room where event happen
    ///   - comment: new comment object
    func onRoomMessageReceived(_ room: QChatRoom, message: QMessage)
    
    /// messageUpdated
    ///
    /// - Parameters:
    ///   - room: room where event happen
    ///   - comment: comment  object
    func onRoomMessageUpdated(_ room: QChatRoom, message: QMessage)
    
    /// Deleted Comment
    ///
    /// - Parameter comment: comment deleted
    func onRoomMessageDeleted(room: QChatRoom, message: QMessage)
    
    /// comment status change
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    ///   - status: comment status, exp: deliverd, receipt, or read.
    ///     special case for read, for example we have message 1,2,3,4,5 then you got status change for message 5 it's mean message 1-4 has been read
    @available(*, deprecated, message: "will soon become unavailable.")
    func onRoomDidChangeComment(comment: QMessage, changeStatus status: QMessageStatus)
    
    /// comment status change to Delivered
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    func onRoomMessageDelivered(message : QMessage)
    
    /// comment status change to Read
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    func onRoomMessageRead(message : QMessage)
    
    /// Room update
    ///
    /// - Parameter room: new room object
    @available(*, deprecated, message: "will soon become unavailable.")
    func onRoom(update room: QChatRoom)
    
    /// Deleted room
    ///
    /// - Parameter room: object room
    @available(*, deprecated, message: "will soon become unavailable.")
    func onRoom(deleted room: QChatRoom)
    
    func gotNew(room: QChatRoom)
    
    func onChatRoomCleared(roomId : String)

    /// Refresh token events (only when the app has enable_refresh_token):
    /// `isTokenExpired` (auto refresh off: call `refreshToken`), `isUnauthorized` (logout and
    /// setUser again) and `isSuccessAutoRefreshToken`.
    func onRefreshToken(event: QiscusRefreshTokenEvent)
}

public extension QiscusCoreDelegate {
    // optional: existing V3 integrations do not have to implement it
    func onRefreshToken(event: QiscusRefreshTokenEvent) { }
}

public protocol QiscusCoreRoomDelegate {
    // MARK: Comment Event in Room
    
    /// new comment is comming
    ///
    /// - Parameters:
    ///   - comment: new comment object
    func onMessageReceived(message: QMessage)
    
    /// onMessageUpdated
    ///
    /// - Parameters:
    ///   - comment: comment object
    func onMessageUpdated(message: QMessage)
    
    /// comment status change
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    ///   - status: comment status, exp: deliverd, receipt, or read.
    ///     special case for read, for example we have message 1,2,3,4,5 then you got status change for message 5 it's mean message 1-4 has been read
    @available(*, deprecated, message: "will soon become unavailable.")
    func didComment(comment: QMessage, changeStatus status: QMessageStatus)
    
    /// comment status change to Delivered
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    func onMessageDelivered(message : QMessage)
    
    /// comment status change to Read
    ///
    /// - Parameters:
    ///   - comment: new comment where status is change, you can compare from local data
    func onMessageRead(message : QMessage)
    
    /// Deleted Comment
    ///
    /// - Parameter comment: comment deleted
    
    func onMessageDeleted(message: QMessage)
    
    /// User Typing Indicator
    ///
    /// - Parameters:
    ///   - user: object user or participant
    ///   - typing: true if user start typing and false when finish typin
    func onUserTyping(userId : String, roomId : String, typing: Bool)
    
    /// User  AI Typing Indicator
    ///
    /// - Parameters:
    ///   - userId: object user or participant
    ///   - roomId: roomId
    ///   - typing: true if user start typing and false when finish typing
    ///   - textMessage : message typing
    ///   - senderName : name of sender
    func onUserTypingAI(userId : String, roomId : String, typing: Bool, textMessage : String, senderName : String)
   
    
    /// User Online status
    ///
    /// - Parameters:
    ///   - userId: string of userId
    ///   - isOnline: true if user is online
    ///   - lastSeen: millisecond UTC
    func onUserOnlinePresence(userId: String, isOnline: Bool, lastSeen: Date)
    
    /// Room update
    ///
    /// - Parameter room: new room object
    @available(*, deprecated, message: "will soon become unavailable.")
    func onRoom(update room: QChatRoom)
}
