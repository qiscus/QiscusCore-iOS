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

    /// Must run on `queue`.
    private func startRefreshIfNeeded() {
        guard !isRefreshing, !waitingForRefresh.isEmpty else { return }
        guard let core = qiscusCore else {
            finishRefresh(succeeded: false)
            return
        }
        isRefreshing = true
        core.qiscusLogger.debugPrint("[Router] start token refresh")
        core.shared.autoRefreshToken(onSuccess: { [weak self] _ in
            let delegate = core.delegate
            DispatchQueue.main.async { delegate?.onRefreshToken(event: .isSuccessAutoRefreshToken) }
            self?.queue.async { self?.finishRefresh(succeeded: true) }
        }, onError: { [weak self] error in
            core.qiscusLogger.errorPrint("[Router] token refresh failed: \(error.message)")
            // "refresh token invalid": another refresh already rotated the refresh token, the
            // stored token is the new one, so the waiting requests are sent again (as V2)
            let retry = error.message.lowercased() == "refresh token invalid"
            self?.queue.async { self?.finishRefresh(succeeded: retry) }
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
