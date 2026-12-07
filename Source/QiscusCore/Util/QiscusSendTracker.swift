//
//  QiscusSendTracker.swift
//  QiscusCore
//
//  Per QiscusCore: which messages are being sent right now and when a pending message may be
//  sent again. `.sending` is only kept in memory and the pending worker reads the local db, so
//  without this the 5 s heartbeat would send a message again while its POST is still in flight
//  (10 s timeout), and a message the server keeps refusing with 5xx would be resent every tick.
//

import Foundation

final class QiscusSendTracker {
    private let lock = NSLock()
    /// sends in flight per message unique id
    private var inFlight: [String: Int] = [:]
    /// transient failures in a row and the earliest time of the next automatic resend
    private var retries: [String: (failures: Int, nextAt: TimeInterval)] = [:]

    /// Delay before the next automatic resend after `failures` transient failures in a row:
    /// 5, 10, 20, 40 ... seconds, at most 5 minutes.
    static func backoff(failures: Int) -> TimeInterval {
        let doublings = min(max(failures, 1) - 1, 6)
        return min(5 * Double(1 << doublings), 300)
    }

    /// A send of the message starts.
    func begin(_ uniqueId: String) {
        guard !uniqueId.isEmpty else { return }
        lock.lock()
        inFlight[uniqueId, default: 0] += 1
        lock.unlock()
    }

    /// A send of the message ended. `transientFailure`: it stays pending and is resent after
    /// the backoff; otherwise (sent, failed for good, already on the server) it is forgotten.
    func end(_ uniqueId: String, transientFailure: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !uniqueId.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let count = inFlight[uniqueId], count > 1 {
            inFlight[uniqueId] = count - 1
        } else {
            inFlight.removeValue(forKey: uniqueId)
        }
        if transientFailure {
            let failures = (retries[uniqueId]?.failures ?? 0) + 1
            retries[uniqueId] = (failures, now + QiscusSendTracker.backoff(failures: failures))
        } else {
            retries.removeValue(forKey: uniqueId)
        }
    }

    /// The pending worker may send it now: no send in flight and its backoff has passed.
    func isDue(_ uniqueId: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inFlight[uniqueId] != nil { return false }
        guard let retry = retries[uniqueId] else { return true }
        return now >= retry.nextAt
    }

    // `now` is the system uptime by default: a clock set backwards does not hold resends back

    /// Logout / user switch.
    func reset() {
        lock.lock()
        inFlight.removeAll()
        retries.removeAll()
        lock.unlock()
    }
}
