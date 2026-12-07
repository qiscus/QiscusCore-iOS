//
//  AppConfigModel.swift
//  QiscusCore
//
//  Created by Qiscus on 11/02/20.
//  Copyright © 2020 Qiscus. All rights reserved.
//

import Foundation
import SwiftyJSON
import QiscusRealtime

public class AppConfigModel {
    public var baseURL : String = ""
    public var brokerLBURL : String = ""
    public var brokerURL : String = ""
    public var enableEventReport : Bool = false
    public var enableRealtime : Bool = true
    public var syncInterval : Double = 0
    public var syncOnConnect : Double = 0
    public var extras : String = ""
    public var enableSync : Bool = true
    public var enableSyncEvent : Bool = false
    public var autoRefreshToken: Bool = true
    public var enableRefreshToken: Bool = false
    /// Realtime transport from /config (`realtime_transport`): mqtt (default), both or phoenix.
    public var realtimeTransport: QiscusRealtimeTransportMode = .mqtt
    /// Phoenix websocket url from /config (`realtime_url`). Only a valid wss:// url is kept, otherwise empty.
    public var realtimeURL: String = ""
    /// True when `realtime_transport` was one of mqtt | both | phoenix. False when it is missing,
    /// not a string, or "unknown" (sdk-api pod without its route table): a config reload does not
    /// apply such an answer (RealtimeTransportSelector.reloadAppliesConfig).
    public var realtimeTransportKnown: Bool = false
    
    init(json: JSON) {
        self.baseURL  = json["base_url"].string ?? ""
        self.brokerLBURL  = json["broker_lb_url"].string ?? ""
        self.brokerURL  = json["broker_url"].string ?? ""
        self.enableEventReport  = json["enable_event_report"].bool ?? false
        self.enableRealtime  = json["enable_realtime"].bool ?? true
        self.syncInterval  = json["sync_interval"].double ?? 5000
        self.syncOnConnect  = json["sync_on_connect"].double ?? 30000
        self.extras  = json["extras"].string ?? ""
        self.enableSync = json["enable_sync"].bool ?? true
        self.enableSyncEvent = json["enable_sync_event"].bool ?? false
        self.autoRefreshToken = json["auto_refresh_token"].bool ?? true
        self.enableRefreshToken = json["enable_refresh_token"].bool ?? false
        // SwiftyJSON `.string` is nil for a non string value, which `from` maps to mqtt
        let realtime = RealtimeTransportSelector.parseConfig(transport: json["realtime_transport"].string,
                                                             url: json["realtime_url"].string)
        self.realtimeTransport = realtime.transport
        self.realtimeURL = realtime.url
        self.realtimeTransportKnown = realtime.known
    }
}
