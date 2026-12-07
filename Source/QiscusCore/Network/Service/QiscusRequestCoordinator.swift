//
//  QiscusRequestCoordinator.swift
//  QiscusCore
//
//  Shared request state of one QiscusCore instance (V2 kept it on each Router, V3 creates
//  a Router on every request, so it lives here, one per QiscusCore):
//  - requests wait until /config was loaded (the refresh token flags come from it),
//  - requests that failed with an expired / invalid token wait for a single token refresh
//    and are sent again (with the new token) once it succeeded.
//

import Foundation

final class QiscusRequestCoordinator {
    private weak var qiscusCore: QiscusCore?
    private let queue = DispatchQueue(label: "com.qiscus.core.request-coordinator")

    // guarded by `queue`
    private var configLoaded = false
    private var waitingForConfig: [() -> Void] = []
    private var isRefreshing = false
    private var waitingForRefresh: [(retry: () -> Void, cancel: (Error) -> Void)] = []
    /// times of the recent successful refreshes (loop guard, see maxRefreshes)
    private var recentRefreshes: [TimeInterval] = []
    /// a refresh without waiting requests was asked (token about to expire)
    private var refreshRequested = false

    /// At most this many successful refreshes per `refreshWindow` seconds: a server that keeps
    /// answering 401 after every successful refresh must end in `.isUnauthorized`, not in a
    /// loop. Failed refreshes (5xx, timeout) do not count.
    static let maxRefreshes = 3
    static let refreshWindow: TimeInterval = 60

    /// Paths that never wait for /config: /config itself.
    static let configPath = "/config"

    init(qiscusCore: QiscusCore) {
        self.qiscusCore = qiscusCore
    }

    /// Runs `run` now, or once /config was loaded (first load, success or failure).
    func submit(path: String, run: @escaping () -> Void) {
        queue.async {
            if !self.configLoaded && path != QiscusRequestCoordinator.configPath {
                self.qiscusCore?.qiscusLogger.debugPrint("[Router] config not loaded, queue request \(path)")
                self.waitingForConfig.append(run)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async(execute: run)
        }
    }

    /// Called when the first /config answer (or its failure) arrived.
    func configDidLoad() {
        queue.async {
            self.configLoaded = true
            let waiting = self.waitingForConfig
            self.waitingForConfig.removeAll()
            if !waiting.isEmpty {
                self.qiscusCore?.qiscusLogger.debugPrint("[Router] config loaded, send \(waiting.count) queued request")
            }
            waiting.forEach { DispatchQueue.global(qos: .userInitiated).async(execute: $0) }
        }
    }

    /// A request failed because of the user token: keep it until the token was refreshed
    /// (`retry`) or the refresh failed (`cancel`). Starts one refresh for all of them.
    func waitForTokenRefresh(retry: @escaping () -> Void, cancel: @escaping (Error) -> Void) {
        queue.async {
            self.waitingForRefresh.append((retry: retry, cancel: cancel))
            self.startRefreshIfNeeded()
        }
    }

    /// Refresh the token now (it is about to expire) through the same single refresh, so it
    /// never runs next to a refresh started by a 401 / 403.
    func refreshNow() {
        queue.async {
            self.refreshRequested = true
            self.startRefreshIfNeeded()
        }
    }

    /// Must run on `queue`.
    private func startRefreshIfNeeded() {
        guard !isRefreshing, !waitingForRefresh.isEmpty || refreshRequested else { return }
        refreshRequested = false
        guard let core = qiscusCore else {
            finishRefresh(succeeded: false)
            return
        }
        let now = Date().timeIntervalSince1970
        recentRefreshes = recentRefreshes.filter { now - $0 < QiscusRequestCoordinator.refreshWindow }
        guard recentRefreshes.count < QiscusRequestCoordinator.maxRefreshes else {
            core.qiscusLogger.errorPrint("[Router] token refreshed \(recentRefreshes.count) times in \(Int(QiscusRequestCoordinator.refreshWindow)) s and still refused: unauthorized")
            core.notifyUnauthorized()
            finishRefresh(succeeded: false)
            return
        }
        isRefreshing = true
        core.qiscusLogger.debugPrint("[Router] start token refresh")
        core.shared.autoRefreshToken(onSuccess: { [weak self] _ in
            let delegate = core.delegate
            DispatchQueue.main.async { delegate?.onRefreshToken(event: .isSuccessAutoRefreshToken) }
            self?.queue.async {
                self?.recentRefreshes.append(Date().timeIntervalSince1970)
                self?.finishRefresh(succeeded: true)
            }
        }, onError: { [weak self] error in
            // refreshes of a core run one at a time here, so "refresh token invalid" is not a
            // race with another refresh: the waiting requests fail (the 4xx sent .isUnauthorized)
            core.qiscusLogger.errorPrint("[Router] token refresh failed: \(error.message)")
            self?.queue.async { self?.finishRefresh(succeeded: false) }
        })
    }

    /// Must run on `queue`.
    private func finishRefresh(succeeded: Bool) {
        isRefreshing = false
        let waiting = waitingForRefresh
        waitingForRefresh.removeAll()
        if succeeded {
            waiting.forEach { item in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3, execute: item.retry)
            }
        } else {
            let error = NSError(domain: "com.qiscus.router", code: 401, userInfo: [
                NSLocalizedDescriptionKey: "Token refresh failed. Request cancelled."
            ])
            waiting.forEach { $0.cancel(error) }
        }
    }
}
