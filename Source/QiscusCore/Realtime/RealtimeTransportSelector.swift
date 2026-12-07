//
//  RealtimeTransportSelector.swift
//  QiscusCore
//
//  Pure (network free) rules that decide which realtime transport is used and
//  what each transport mode is allowed to do. RealtimeManager only reads the
//  answers from here, so the rules can be unit tested without a connection.
//
//  Server contract (sdk-api /config): `realtime_transport` is mqtt | both | phoenix
//  ("unknown" and anything else map to mqtt). For a "phoenix" app the server sends
//  enable_realtime=false and a disabled broker so old SDKs poll; for "both" the
//  MQTT broker stays live. The gateway does not forward presence, custom events
//  and channel room comments (`<appId>/<uniqueId>/c`), so those stay on MQTT.
//

import Foundation
import QiscusRealtime

/// What a realtime transport mode is allowed to do.
struct RealtimeTransportCapabilities: Equatable {
    /// Phoenix client is connected. It is the receiving transport (messages,
    /// updates, status, typing, AI typing) and owns the connection state
    /// that is reported to `QiscusConnectionDelegate`.
    let connectsPhoenix: Bool
    /// MQTT client is connected.
    let connectsMQTT: Bool
    /// MQTT subscribes to the comment / update comment / notification topics
    /// and the per room status (delivery, read), typing and typing AI topics.
    /// False when Phoenix receives them, to avoid duplicates.
    let mqttReceivesMessages: Bool
    /// MQTT subscribes the channel room comment topic (`<appId>/<uniqueId>/c`).
    /// The Phoenix gateway does not forward it, so it stays on MQTT in `both`;
    /// in `phoenix` channel room comments only arrive through /sync.
    let mqttReceivesChannelRooms: Bool
    /// Online presence (subscribe + publish) is available. Presence is MQTT only.
    let presenceEnabled: Bool
    /// Custom room events (subscribe + publish) are available. MQTT only.
    let customEventsEnabled: Bool
    /// Typing indicator is published on MQTT.
    let publishesTypingOnMQTT: Bool
    /// Typing indicator is published on Phoenix.
    let publishesTypingOnPhoenix: Bool
}

enum RealtimeTransportSelector {

    /// Effective mode for the configured mode:
    /// - mqtt: mqtt.
    /// - both: both, but mqtt when the realtime url is empty/invalid or after Phoenix
    ///   reported a fallback (sticky until the next config reload / logout, which the
    ///   caller resets). The MQTT broker is live in `both`, so MQTT can take over.
    /// - phoenix: always phoenix. The broker is disabled for these apps, so there is
    ///   never an MQTT fallback: an invalid url means no realtime (see `isRealtimeEnabled`)
    ///   and the heartbeat /sync polling covers it.
    static func effectiveMode(configured: QiscusRealtimeTransportMode,
                              url: String?,
                              fellBack: Bool) -> QiscusRealtimeTransportMode {
        switch configured {
        case .mqtt:
            return .mqtt
        case .both:
            if fellBack { return .mqtt }
            guard QiscusRealtimeTransportMode.isValidRealtimeURL(url) else { return .mqtt }
            return .both
        case .phoenix:
            return .phoenix
        }
    }

    /// Whether realtime is on at all. The server forces enable_realtime=false only for
    /// "phoenix" apps (so old SDKs poll), so only there it is overridden: a phoenix app is
    /// realtime when its realtime url is a valid wss url. For mqtt / both / unknown the
    /// server value is the real app setting and is kept as is.
    static func isRealtimeEnabled(serverEnableRealtime: Bool,
                                  configured: QiscusRealtimeTransportMode,
                                  url: String?) -> Bool {
        if configured == .phoenix {
            return QiscusRealtimeTransportMode.isValidRealtimeURL(url)
        }
        return serverEnableRealtime
    }

    /// Phoenix may give up and fall back to MQTT only in `both` (the MQTT broker is live).
    /// In `phoenix` it keeps reconnecting with backoff; /sync covers the gap.
    static func allowsFallback(for mode: QiscusRealtimeTransportMode) -> Bool {
        return mode == .both
    }

    /// Channel rooms are not joined on Phoenix: the gateway does not forward their comment
    /// topic and they have no typing / read / delivered events.
    static func joinsPhoenixRoom(isChannel: Bool) -> Bool {
        return !isChannel
    }

    static func capabilities(for mode: QiscusRealtimeTransportMode) -> RealtimeTransportCapabilities {
        switch mode {
        case .mqtt:
            return RealtimeTransportCapabilities(connectsPhoenix: false,
                                                 connectsMQTT: true,
                                                 mqttReceivesMessages: true,
                                                 mqttReceivesChannelRooms: true,
                                                 presenceEnabled: true,
                                                 customEventsEnabled: true,
                                                 publishesTypingOnMQTT: true,
                                                 publishesTypingOnPhoenix: false)
        case .both:
            return RealtimeTransportCapabilities(connectsPhoenix: true,
                                                 connectsMQTT: true,
                                                 mqttReceivesMessages: false,
                                                 mqttReceivesChannelRooms: true,
                                                 presenceEnabled: true,
                                                 customEventsEnabled: true,
                                                 publishesTypingOnMQTT: true,
                                                 publishesTypingOnPhoenix: true)
        case .phoenix:
            return RealtimeTransportCapabilities(connectsPhoenix: true,
                                                 connectsMQTT: false,
                                                 mqttReceivesMessages: false,
                                                 mqttReceivesChannelRooms: false,
                                                 presenceEnabled: false,
                                                 customEventsEnabled: false,
                                                 publishesTypingOnMQTT: false,
                                                 publishesTypingOnPhoenix: true)
        }
    }

    /// Parses the realtime fields of the /config response. `transport` must be
    /// the raw JSON value (a non string value is treated as missing, "unknown"
    /// maps to mqtt) and `url` is kept only when it is a valid wss:// url.
    /// `known` is true only when the raw value is one of mqtt | both | phoenix
    /// (see `isKnownTransport`).
    static func parseConfig(transport: String?, url: String?) -> (transport: QiscusRealtimeTransportMode, url: String, known: Bool) {
        let mode = QiscusRealtimeTransportMode.from(transport)
        let known = isKnownTransport(transport)
        let trimmedURL = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedURL = trimmedURL, QiscusRealtimeTransportMode.isValidRealtimeURL(trimmedURL) {
            return (mode, trimmedURL, known)
        }
        return (mode, "", known)
    }

    /// True when the raw `realtime_transport` is mqtt | both | phoenix (same trim / lowercase
    /// as `QiscusRealtimeTransportMode.from`). False for a missing or non string value and for
    /// anything else, notably "unknown": an sdk-api pod that has not loaded its route table
    /// answers "unknown" with enable_realtime=false and the disabled broker.
    static func isKnownTransport(_ raw: String?) -> Bool {
        guard let raw = raw else { return false }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return QiscusRealtimeTransportMode(rawValue: normalized) != nil
    }

    /// Whether a /config answer may be applied by a RELOAD (transport_changed, foreground,
    /// socket token 404, fallback retry). An unknown / missing transport is a failed attempt:
    /// nothing is applied (no broker, no enable_realtime, no transport change) and the reload
    /// throttle / retries try again later. Applying it would move a phoenix / both client to
    /// mqtt with realtime off, and an mqtt app is then never reconciled again (foreground
    /// skips it and no Phoenix socket is left for transport_changed): polling until restart.
    /// The first load (getAppConfig) applies every answer too, except that an unknown transport
    /// keeps the one remembered for the app id (QiscusCore.applyFirstLoadRealtimeConfig).
    static func reloadAppliesConfig(transportKnown: Bool) -> Bool {
        return transportKnown
    }
}
