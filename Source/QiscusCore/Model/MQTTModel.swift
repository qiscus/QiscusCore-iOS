//
//  MQTTModel.swift
//  QiscusCore
//
//  Created by arief nur putranto on 20/01/26.
//

import Foundation
import SwiftyJSON
import UIKit

public struct MQTTModel {
    public var usernameMQTT     : String    = ""
    public var passwordMQTT     : String    = ""
    /// The user's topic id (realtime_id): the user topics are `<realtime_id>/c`, `/n` and `/update`
    /// instead of `<token>/...`. Empty when the server sends none (mode "old"): they keep the token.
    public var realtimeId       : String    = ""
    
    init() { }
    
    init(json: JSON) {
        usernameMQTT       = json["username"].string ?? ""
        passwordMQTT       = json["password"].string ?? ""
        // modes "both" / "new" (Halodoc MQTT per-user login); in "new" username/password are the
        // user's own broker login
        realtimeId         = json["realtime_id"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    

}
