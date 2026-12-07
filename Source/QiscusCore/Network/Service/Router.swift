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

class Router<endpoint: EndPoint>: NetworkRouter {
    var qiscusCore : QiscusCore? = nil
    private let session = URLSession(configuration: .default)
    private var task: URLSessionTask?
    
    /// timeouts and token refresh retries of one request
    private static var maxRetryCount: Int { return 3 }
    
    func request(_ route: endpoint, completion: @escaping NetworkRouterCompletion) {
        guard let core = self.qiscusCore else {
            self.perform(route, retryCount: 0, completion: completion)
            return
        }
        // waits for /config (refresh token flags), see QiscusRequestCoordinator
        core.requestCoordinator.submit(path: route.path) {
            self.perform(route, retryCount: 0, completion: completion)
        }
    }
    
    private func deliver(_ completion: @escaping NetworkRouterCompletion, _ data: Data?, _ response: URLResponse?, _ error: Error?) {
        if Thread.isMainThread {
            completion(data, response, error)
        } else {
            DispatchQueue.main.async { completion(data, response, error) }
        }
    }
    
    private func perform(_ route: endpoint, retryCount: Int, completion: @escaping NetworkRouterCompletion) {
        let request: URLRequest
        do {
            request = try self.buildRequest(from: route)
        } catch {
            deliver(completion, nil, nil, error)
            return
        }
        qiscusCore?.qiscusLogger.networkLogger(request: request)
        let task = self.session.dataTask(with: request, completionHandler: { data, response, error in
            self.qiscusCore?.qiscusLogger.networkLogger(request: request, response: data)
            
            if let core = self.qiscusCore, let http = response as? HTTPURLResponse,
               self.handleAuthError(core: core, route: route, status: http.statusCode, data: data, retryCount: retryCount, completion: completion) {
                return
            }
            // the token works again: the 401 count starts over
            if let core = self.qiscusCore, let http = response as? HTTPURLResponse,
               (200...299).contains(http.statusCode), core.hasSetupUser() {
                core.maxErrorCountInvalidToken = 0
            }
            
            // only GET is retried on a timeout: a POST may already have been applied
            // (create room, send, refresh token rotation)
            if let nsError = error as NSError?, nsError.domain == NSURLErrorDomain,
               nsError.code == NSURLErrorTimedOut, route.httpMethod == .get,
               retryCount < Router.maxRetryCount {
                self.qiscusCore?.qiscusLogger.debugPrint("[Router] timeout \(route.path), retry \(retryCount + 1)/\(Router.maxRetryCount)")
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
                    self.perform(route, retryCount: retryCount + 1, completion: completion)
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
    private func handleAuthError(core: QiscusCore, route: endpoint, status: Int, data: Data?, retryCount: Int, completion: @escaping NetworkRouterCompletion) -> Bool {
        guard status == 401 || status == 403 else { return false }
        // login / config / refresh / logout answer for themselves
        let path = route.path
        guard core.hasSetupUser(), core.enableRefreshToken,
              !path.contains("refresh_user_token"), !path.contains("logout"),
              path != QiscusRequestCoordinator.configPath else { return false }
        
        let message = NetworkManager.errorMessage(from: data).lowercased()
        let delegate = core.delegate
        if status == 403 && message == "unauthorized" {
            // not a token problem the refresh can fix: logout and setUser again
            DispatchQueue.main.async { delegate?.onRefreshToken(event: .isUnauthorized) }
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
        if status == 401 && core.registerInvalidTokenError() {
            // 401 again and again (a token refreshed elsewhere): force logout and login
            DispatchQueue.main.async { delegate?.onRefreshToken(event: .isUnauthorized) }
        }
        guard retryCount < Router.maxRetryCount else { return false }
        core.qiscusLogger.debugPrint("[Router] \(path) auth error \(status), wait for token refresh")
        core.requestCoordinator.waitForTokenRefresh(retry: {
            self.perform(route, retryCount: retryCount + 1, completion: completion)
        }, cancel: { error in
            self.deliver(completion, nil, nil, error)
        })
        return true
    }
    
    func cancel() {
        self.task?.cancel()
    }
    
    fileprivate func buildRequest(from route: endpoint) throws -> URLRequest {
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
        if let qiscusCore = self.qiscusCore {
            self.addAdditionalHeaders(qiscusCore.HEADERS, request: &request)
        }
        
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
