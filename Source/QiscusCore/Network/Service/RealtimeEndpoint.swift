//
//  RealtimeEndpoint.swift
//  QiscusCore
//
//  Paths and response parsing for the Phoenix realtime token endpoints.
//  Everything that may need adjusting once the backend contract is final
//  lives in this file.
//

import Foundation
import SwiftyJSON

enum RealtimeAPI {
    // Mobile clients keep the /api/v2/mobile prefix (the /api/v2/sdk prefix is for the web SDK).
    // These paths are relative to BASEURL, like "/mqtt_config", so the full urls are
    // GET api/v2/mobile/realtime_token and GET api/v2/mobile/realtime_room_token?room_id=<id>.
    // The user token goes in the QISCUS-SDK-TOKEN header (the server refuses ?token= with 400).
    // 404 when the app is not on phoenix/both, room token 400 when the user is not a participant.
    static let tokenPath = "/realtime_token"
    static let roomTokenPath = "/realtime_room_token"
    static let roomIdQueryKey = "room_id"

    /// True for the token endpoints, whose response body must never be logged.
    static func isTokenURL(_ url: URL?) -> Bool {
        guard let path = url?.path else { return false }
        return path.hasSuffix(tokenPath) || path.hasSuffix(roomTokenPath)
    }

    /// True for every response that carries realtime credentials and must never be logged: the
    /// token endpoints and mqtt_config (the MQTT username / password, per user in mode "new").
    static func isCredentialURL(_ url: URL?) -> Bool {
        guard let path = url?.path else { return false }
        return isTokenURL(url) || path.hasSuffix("/mqtt_config")
    }
}

enum RealtimeTokenError: Error, LocalizedError {
    /// The response was valid JSON but no token was found in any known place.
    case tokenNotFound
    case request(String)

    var errorDescription: String? {
        switch self {
        case .tokenNotFound:
            return RealtimeTokenParser.tokenNotFoundMessage
        case .request(let message):
            return message
        }
    }
}

enum RealtimeTokenParser {
    static let tokenNotFoundMessage = "Realtime token not found in response."

    /// Key paths tried in order. The server answers
    ///   socket: {"status":200,"results":{"token","expires_at","url"}}
    ///   room:   {"status":200,"results":{"token","room_id","expires_at"}}
    /// so results.token is the real one; data.token and a top level token are only
    /// a tolerant fallback.
    static let tokenKeyPaths: [[String]] = [
        ["results", "token"],
        ["data", "token"],
        ["token"]
    ]

    /// Returns the first non empty (after trimming) string token, or nil when there is none.
    static func parseToken(from json: JSON) -> String? {
        for keyPath in tokenKeyPaths {
            let path: [JSONSubscriptType] = keyPath.map { $0 as JSONSubscriptType }
            if let raw = json[path].string {
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !token.isEmpty { return token }
            }
        }
        return nil
    }

    static func parseToken(from data: Data) -> String? {
        return parseToken(from: JSON(data))
    }
}
