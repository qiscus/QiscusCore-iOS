//
//  Router.swift
//  QiscusCore
//
//  Created by Malcolm Kumwenda on 2018/03/07.
//  Copyright © 2018 Malcolm Kumwenda. All rights reserved.
//

import Foundation
import UIKit

internal typealias NetworkRouterCompletion = (_ data: Data?,_ response: URLResponse?,_ error: Error?)->()

protocol NetworkRouter: class {
    associatedtype  endPoint: EndPoint
    func request(_ route: endPoint, completion: @escaping NetworkRouterCompletion)
    func cancel()
}

/// The session a request belongs to, taken when the public API was called (`Router.request`),
/// not when the request is built: the request waits on the coordinator queue (and for the
/// first /config) before it is built, and a clearUser() / login / token refresh in between
/// must not change whose request it is. Example: removeDeviceToken() right before clearUser()
/// must still remove the token of the user that is logging out.
struct QiscusRequestSession {
    /// `QiscusCore.HEADERS` at that moment: app id, user token, user id, custom headers and
    /// the static SDK / device headers.
    let headers: [String: String]
    /// `QiscusCore.sessionGeneration` at that moment (bumped by every login and local logout,
    /// not by a token refresh).
    let generation: Int

    /// The user token the request is sent with (empty without a logged in user).
    var token: String { return headers[QiscusRequestSession.tokenHeader] ?? "" }
    /// The user id the request is sent with (empty without a logged in user).
    var userId: String { return headers[QiscusRequestSession.userIdHeader] ?? "" }

    static let tokenHeader = "QISCUS-SDK-TOKEN"
    static let userIdHeader = "QISCUS-SDK-USER-ID"

    /// `Router.sessionEndedError()`: lets a caller that saves or resends (message send) tell
    /// "not sent, its session ended" from a network error.
    static let endedErrorDomain = "com.qiscus.router"
    static let endedErrorCode = 4011

    static func isSessionEndedError(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == endedErrorDomain && error.code == endedErrorCode
    }

    /// The login calls start a session: a JWT login (nonce, verify identity token) is made
    /// while the previous user is still stored and must not fail when that user is cleared.
    static let notBoundToASession: Set<String> = [
        APIClient.loginRegister(user: "", password: "", username: nil, avatarUrl: nil, extras: nil).path,
        APIClient.loginRegisterJWT(identityToken: "").path,
        APIClient.nonce.path,
    ]

    /// Paths still sent when the session of the request ended before it went out: the calls
    /// that finish a logout (removeDeviceToken() right before clearUser(), the logout call).
    /// Every other request of an ended session fails with `Router.sessionEndedError()`.
    static let sentAfterTheSessionEnded: Set<String> = [
        APIClient.removeDeviceToken(token: "", isDevelopment: false).path,
        APIClient.logout(userId: "", token: "").path,
    ]

    /// The session of `core` right now. The two reads are not one atomic step: a call made in
    /// the same instant as a login / logout belongs to either session (as before).
    static func current(of core: QiscusCore) -> QiscusRequestSession {
        let headers = core.HEADERS
        return QiscusRequestSession(headers: headers, generation: core.sessionGeneration)
    }
}

/// URLSession configuration of every Router. Unit tests put a URLProtocol stub here
/// (`protocolClasses`); the SDK never changes it.
enum RouterSessionConfiguration {
    static var override: URLSessionConfiguration? = nil
    static var current: URLSessionConfiguration { return override ?? .default }
}

class Router<endpoint: EndPoint>: NetworkRouter {
    var qiscusCore : QiscusCore? = nil
    private let session = URLSession(configuration: RouterSessionConfiguration.current)
    private var task: URLSessionTask?
    
    /// timeouts and token refresh retries of one request
    private static var maxRetryCount: Int { return 3 }
    
    func request(_ route: endpoint, completion: @escaping NetworkRouterCompletion) {
        guard let core = self.qiscusCore else {
            self.perform(route, session: nil, retryCount: 0, completion: completion)
            return
        }
        // the headers (user token) of the session this call was made in, see QiscusRequestSession
        let requestSession = QiscusRequestSession.current(of: core)
        // waits for /config (refresh token flags), see QiscusRequestCoordinator
        core.requestCoordinator.submit(path: route.path) {
            self.perform(route, session: requestSession, retryCount: 0, completion: completion)
        }
    }
    
    private func deliver(_ completion: @escaping NetworkRouterCompletion, _ data: Data?, _ response: URLResponse?, _ error: Error?) {
        if Thread.isMainThread {
            completion(data, response, error)
        } else {
            DispatchQueue.main.async { completion(data, response, error) }
        }
    }
    
    private func perform(_ route: endpoint, session requestSession: QiscusRequestSession?, retryCount: Int, completion: @escaping NetworkRouterCompletion) {
        // A request of a user whose session ended (clearUser, another login) before it was sent
        // is not sent: most answers are saved into the next session (profile, rooms, messages).
        // Only the calls that finish a logout (QiscusRequestSession.sentAfterTheSessionEnded)
        // still go out, with the headers of the user who made them. Requests made without a
        // user, /config and the login calls are not bound to a session.
        if let core = self.qiscusCore, let requestSession = requestSession,
           !requestSession.token.isEmpty,
           route.path != QiscusRequestCoordinator.configPath,
           !QiscusRequestSession.notBoundToASession.contains(route.path),
           !QiscusRequestSession.sentAfterTheSessionEnded.contains(route.path),
           core.sessionGeneration != requestSession.generation {
            core.qiscusLogger.debugPrint("[Router] \(route.path) not sent: the session it was made in ended")
            deliver(completion, nil, nil, Router.sessionEndedError())
            return
        }
        let request: URLRequest
        do {
            request = try self.buildRequest(from: route, headers: requestSession?.headers)
        } catch {
            deliver(completion, nil, nil, error)
            return
        }
        qiscusCore?.qiscusLogger.networkLogger(request: request)
        let task = self.session.dataTask(with: request, completionHandler: { data, response, error in
            self.qiscusCore?.qiscusLogger.networkLogger(request: request, response: data)
            
            if let core = self.qiscusCore, let requestSession = requestSession, let http = response as? HTTPURLResponse,
               self.handleAuthError(core: core, route: route, session: requestSession, status: http.statusCode, data: data, retryCount: retryCount, completion: completion) {
                return
            }
            // the token works again: the 401 count starts over (only for the current session:
            // a late answer of a logged out one says nothing about the current token)
            if let core = self.qiscusCore, let requestSession = requestSession, let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode), core.hasSetupUser(),
               core.sessionGeneration == requestSession.generation {
                core.maxErrorCountInvalidToken = 0
            }
            
            // only GET is retried on a timeout: a POST may already have been applied
            // (create room, send, refresh token rotation)
            if let nsError = error as NSError?, nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorTimedOut, route.httpMethod == .get,
               retryCount < Router.maxRetryCount {
                self.qiscusCore?.qiscusLogger.debugPrint("[Router] timeout \(route.path), retry \(retryCount + 1)/\(Router.maxRetryCount)")
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
                    // same request again: same session (headers) as the first try
                    self.perform(route, session: requestSession, retryCount: retryCount + 1, completion: completion)
                }
                return
            }
            
            self.deliver(completion, data, response, error)
        })
        self.task = task
        task.resume()
    }
    
    /// 401 / 403 of a logged in user. With auto refresh token on, an expired / invalid token
    /// holds the request until the token was refreshed, then sends it again (true returned,
    /// the caller must not complete). Otherwise only the refresh token event is sent.
    private func handleAuthError(core: QiscusCore, route: endpoint, session requestSession: QiscusRequestSession, status: Int, data: Data?, retryCount: Int, completion: @escaping NetworkRouterCompletion) -> Bool {
        guard status == 401 || status == 403 else { return false }
        // a request of a session that has ended (clearUser, another login): its 401 / 403 is
        // its answer. It must not refresh, log out or count against the current session.
        guard core.sessionGeneration == requestSession.generation else {
            core.qiscusLogger.debugPrint("[Router] \(route.path) auth error \(status) of an ended session, no refresh")
            return false
        }
        // login / config / refresh / logout answer for themselves
        let path = route.path
        guard core.hasSetupUser(), core.enableRefreshToken,
              !path.contains("refresh_user_token"), !path.contains("logout"),
              path != QiscusRequestCoordinator.configPath else { return false }
        
        let message = NetworkManager.errorMessage(from: data).lowercased()
        let delegate = core.delegate
        if status == 403 && message == "unauthorized" {
            // not a token problem the refresh can fix: logout and setUser again
            core.notifyUnauthorized()
            return false
        }
        let tokenExpired = status == 403 && NetworkManager.isTokenExpiredMessage(message)
        guard core.enableAutoRefreshToken else {
            if tokenExpired {
                DispatchQueue.main.async { delegate?.onRefreshToken(event: .isTokenExpired) }
            }
            return false
        }
        // only an expired token (403) or an invalid one (401) is fixed by a refresh; any
        // other 403 (e.g. no access to a room) is the answer of the request
        guard tokenExpired || status == 401 else { return false }
        // the token was refreshed after this request took its headers: send it again with the
        // current token, no new refresh (and no 401 count, the old token is expected to fail)
        let current = QiscusRequestSession.current(of: core)
        if retryCount < Router.maxRetryCount,
           current.generation == requestSession.generation,
           !requestSession.token.isEmpty, !current.token.isEmpty,
           current.token != requestSession.token,
           current.userId.lowercased() == requestSession.userId.lowercased() {
            core.qiscusLogger.debugPrint("[Router] \(path) auth error \(status) with a replaced token, send again")
            DispatchQueue.global(qos: .userInitiated).async {
                self.perform(route, session: current, retryCount: retryCount + 1, completion: completion)
            }
            return true
        }
        if status == 401 && core.registerInvalidTokenError() {
            // 401 again and again (a token refreshed elsewhere): force logout and login
            core.notifyUnauthorized()
        }
        guard retryCount < Router.maxRetryCount else { return false }
        core.qiscusLogger.debugPrint("[Router] \(path) auth error \(status), wait for token refresh")
        let generation = requestSession.generation
        core.requestCoordinator.waitForTokenRefresh(retry: {
            // sent again with the NEW token (a refresh keeps the session generation); a
            // clearUser / another login meanwhile ends this request instead of sending it with
            // the headers of another session
            let refreshed = QiscusRequestSession.current(of: core)
            guard refreshed.generation == generation else {
                self.deliver(completion, nil, nil, Router.sessionEndedError())
                return
            }
            self.perform(route, session: refreshed, retryCount: retryCount + 1, completion: completion)
        }, cancel: { error in
            // the refresh failed because the session ended meanwhile: say so (a message send
            // is then dropped instead of kept pending for the next user)
            let ended = core.sessionGeneration != generation
            self.deliver(completion, nil, nil, ended ? Router.sessionEndedError() : error)
        })
        return true
    }
    
    /// A request whose session ended (clearUser, another login) before it was sent: held for
    /// /config, retried after a timeout, or waiting for a token refresh.
    static func sessionEndedError() -> NSError {
        return NSError(domain: QiscusRequestSession.endedErrorDomain, code: QiscusRequestSession.endedErrorCode, userInfo: [
            NSLocalizedDescriptionKey: "The user session ended before the request was sent. Request cancelled."
        ])
    }
    
    func cancel() {
        self.task?.cancel()
    }
    
    /// `headers`: the session headers taken when the request was made (QiscusRequestSession).
    /// The base url is read here, when the request is built: requests held for the first
    /// /config go to the base url that /config answered.
    fileprivate func buildRequest(from route: endpoint, headers: [String: String]?) throws -> URLRequest {
//
//        var request = URLRequest(url: self.qiscusCore?.BASEURL?.appendingPathComponent(route.path),
//                                 cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
//                                 timeoutInterval: 10.0)
        
        var request : URLRequest? = nil
        if let url = self.qiscusCore?.BASEURL{
            request = URLRequest(url: url.appendingPathComponent(route.path), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10.0)
        }
        
        guard var request = request else {
            return URLRequest(url: URL.init(string: "https://api3.qiscus.com/api/v2/mobile")!.appendingPathComponent(route.path))
        }
        
        
        request.httpMethod = route.httpMethod.rawValue
        self.addAdditionalHeaders(headers, request: &request)
        
        do {
            switch route.task {
            case .request:
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            case .requestParameters(let bodyParameters,
                                    let bodyEncoding,
                                    let urlParameters):
                
                try self.configureParameters(bodyParameters: bodyParameters,
                                             bodyEncoding: bodyEncoding,
                                             urlParameters: urlParameters,
                                             request: &request)
                
            case .requestParametersAndHeaders(let bodyParameters,
                                              let bodyEncoding,
                                              let urlParameters,
                                              let additionalHeaders):
                
                self.addAdditionalHeaders(additionalHeaders, request: &request)
                try self.configureParameters(bodyParameters: bodyParameters,
                                             bodyEncoding: bodyEncoding,
                                             urlParameters: urlParameters,
                                             request: &request)
            }
            return request
        } catch {
            throw error
        }
    }
    
    fileprivate func configureParameters(bodyParameters: Parameters?,
                                         bodyEncoding: ParameterEncoding,
                                         urlParameters: Parameters?,
                                         request: inout URLRequest) throws {
        do {
            try bodyEncoding.encode(urlRequest: &request,
                                    bodyParameters: bodyParameters, urlParameters: urlParameters)
        } catch {
            throw error
        }
    }
    
    fileprivate func addAdditionalHeaders(_ additionalHeaders: HTTPHeaders?, request: inout URLRequest) {
        guard let headers = additionalHeaders else { return }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }
    
}
