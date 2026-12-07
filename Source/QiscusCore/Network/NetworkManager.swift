//
//  NetworkManager.swift
//  QiscusCore
//
//  Created by Qiscus on 18/07/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import UIKit
import SwiftyJSON

enum NetworkResponse:String {
    case success
    case clientError = "Client Error."
    case serverError = "Server Error."
    case badRequest = "Bad request"
    case outdated = "The url you requested is outdated."
    case failed = "Network request failed."
    case noData = "Response returned with no data to decode."
    case unableToDecode = "Response not JSON or undefined."
}

/// Why a message send failed, decided by the network layer (postComment).
enum SendFailureKind {
    /// no answer, 5xx, 408, 429 or an expired token: stays pending, sent again later
    case transient
    /// any other 4xx: sending again fails the same way, the message becomes failed
    case permanent
    /// the server already has this message ("comment already exist"): it is sent
    case alreadySent
    /// not sent: the session it was sent in ended first (clearUser, another login).
    /// sendMessage drops it when the logged in user changed, and keeps it pending when the
    /// same user logged in again.
    case sessionEnded
}

enum Result<String>{
    case success
    case failure(String)
}

enum NetworkEnvironment : String {
    case production
    case staging
}

public class NetworkManager: NSObject {
    var qiscusCore : QiscusCore? = nil
    static let environment  : NetworkEnvironment = .production
    var clientRouter  :Router<APIClient>{
        get{
            let route = Router<APIClient>()
            route.qiscusCore = self.qiscusCore
            return route
        }
    }
    var roomRouter : Router<APIRoom>{
        get{
            let route = Router<APIRoom>()
            route.qiscusCore = self.qiscusCore
            return route
        }
    }
    var commentRouter  : Router<APIComment>{
        get{
            let route = Router<APIComment>()
            route.qiscusCore = self.qiscusCore
            return route
        }
    }
    var userRouter   : Router<APIUser>{
        get{
            let route = Router<APIUser>()
            route.qiscusCore = self.qiscusCore
            return route
        }
    }
    
    // Download Upload
    private let downloadService = DownloadService()
    // Create downloadsSession here, to set self as delegate
    private lazy var downloadsSession: URLSession = {
        //    let configuration = URLSessionConfiguration.default
        let configuration = URLSessionConfiguration.background(withIdentifier: "downloadSessionConfiguration")
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    
    var onProgress : (Double) -> Void = { _ in}
    var onProgressDownload : (Double) -> Void = { _ in}
    
    override init() {
        super.init()
        self.downloadService.downloadsSession = self.downloadsSession
    }
    
    func handleNetworkResponse(_ response: HTTPURLResponse) -> Result<String>{
        qiscusCore?.qiscusLogger.debugPrint("response code \(response.statusCode)")
        switch response.statusCode {
        case 200...299: return .success
        case 400...499: return .failure(NetworkResponse.clientError.rawValue)
        case 500...599: return .failure(NetworkResponse.serverError.rawValue)
        case 600: return .failure(NetworkResponse.outdated.rawValue)
        default: return .failure(NetworkResponse.failed.rawValue)
        }
    }

}
// MARK: Client
extension NetworkManager {
    /// get appConfig
    ///
    /// - Parameter completion: @ecaping on getNonce request done return Optional(QNonce) and Optional(Error message)
    func getAppConfig(onSuccess: @escaping (AppConfigModel) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.appConfig) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let appConfig = AppConfigModel(json: response)
                    onSuccess(appConfig)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message: errorMessage))
                }
            }
        }
    }
    
    /// get getBrokerLBUrl
    ///
    /// - Parameter completion: @ecaping on getNonce request done return Optional(brokerLBUrl) and Optional(Error message)
    func getBrokerLBUrl(url:String, onSuccess: @escaping (String) -> Void, onError: @escaping (QError) -> Void) {
        var headers = [
            "QISCUS-SDK-PLATFORM": "iOS",
            "QISCUS-SDK-DEVICE-BRAND": "Apple",
            "QISCUS-SDK-VERSION": QiscusCore.qiscusCoreVersionNumber,
            "QISCUS-SDK-DEVICE-MODEL" : UIDevice.modelName,
            "QISCUS-SDK-DEVICE-OS-VERSION" : UIDevice.current.systemVersion
        ]
        if let appID = self.qiscusCore?.config.appID {
            headers["QISCUS-SDK-APP-ID"] = appID
        }
        
        if let user = self.qiscusCore?.config.user {
            if let appid = self.qiscusCore?.config.appID {
                headers["QISCUS-SDK-APP-ID"] = appid
            }
            if !user.token.isEmpty {
                headers["QISCUS-SDK-TOKEN"] = user.token
            }
            if !user.id.isEmpty {
                headers["QISCUS-SDK-USER-ID"] = user.id
            }
        }
        
        if let customHeader = self.qiscusCore?.config.customHeader {
            headers.merge(customHeader as! [String : String]){(_, new) in new}
        }
        
        var urlRequest = URLRequest(url: URL(string: url)!)
        urlRequest.httpMethod = "GET"
        
        
        for (key, value) in headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let session = URLSession(configuration: .default)
        let task = session.dataTask(with: urlRequest) { (data, response, error) in
           if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decodeWithoutResult(from: responseData)
                    let lbUrl = LBModel(json: response)
                    self.qiscusCore?.qiscusLogger.debugPrint("realtimeServer from lb = \(lbUrl.node)")
                    if lbUrl.node.isEmpty {
                        self.qiscusCore?.qiscusLogger.debugPrint("realtimeServer is nill from lb, now is changed to = realtime-jogja.qiscus.com ")
                        onSuccess(self.qiscusCore?.defaultRealtimeURL ?? "realtime-jogja.qiscus.com")
                    }else{
                        onSuccess(lbUrl.node)
                    }
                    
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message: errorMessage))
                }
            }
        }
        task.resume()
    }
    
    
    /// get nonce for JWT authentication
    ///
    /// - Parameter completion: @ecaping on getNonce request done return Optional(QNonce) and Optional(Error message)
    func getNonce(onSuccess: @escaping (QNonce) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.nonce) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let nonce = QNonce(json: response)
                    onSuccess(nonce)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message: errorMessage))
                }
            }
        }
    }
    
    
    /// login
    ///
    /// - Parameters:
    ///   - identityToken: identity token from your server after verify the nonce
    ///   - completion: @escaping when success login retrun Optional(UserModel) and Optional(String error message)
    func login(identityToken: String, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.loginRegisterJWT(identityToken: identityToken)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let user     = UserApiResponse.user(from: response)
                    onSuccess(user)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error identityToken Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    /// login
    ///
    /// - Parameters:
    ///   - email: username or email identifier
    ///   - password: user password to login to qiscus sdk
    ///   - username: user display name
    ///   - avatarUrl: user avatar url
    ///   - completion: @escaping on 
    func login(email: String, password: String ,username : String? ,avatarUrl : String?, extras: [String:Any]?, onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.loginRegister(user: email, password: password,username: username,avatarUrl: avatarUrl, extras: extras)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let user     = UserApiResponse.user(from: response)
                    onSuccess(user)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message:errorMessage))
                }
            }
        }
    }
    
    
    /// register device token for notification
    ///
    /// - Parameters:
    ///   - deviceToken: string device token for push notification
    ///   - isDevelopment : default is false / using production
    ///   - completion: @escaping when success register device token to sdk server returning value bool(success or not) and Optional String(error message)
    func registerDeviceToken(deviceToken: String, isDevelopment: Bool = false, bundleId : String = "", deviceId : String = "", onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.registerDeviceToken(token: deviceToken, isDevelopment: isDevelopment, bundleId: bundleId, deviceId: deviceId)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    
                    let response = ApiResponse.decode(from: responseData)
                    let changed     = UserApiResponse.successRegisterDeviceToken(from: response)
                    onSuccess(changed)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message: errorMessage))
                }
            }
        }
    }
    
    /// remove device token for notification
    ///
    /// - Parameters:
    ///   - deviceToken: string device token to be remove from server
    ///   - isDevelopment : default is false / using production
    ///   - completion: @escaping when success remove device token to sdk server returning value bool(success or not) and Optional String(error message)
    func removeDeviceToken(deviceToken: String, isDevelopment:Bool = false, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.removeDeviceToken(token: deviceToken, isDevelopment : isDevelopment)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    
                    let response = ApiResponse.decode(from: responseData)
                    let isSuccess  = UserApiResponse.successRemoveDeviceToken(from: response)
                    onSuccess(isSuccess)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    onError(QError(message: errorMessage))
                }
            }
        }
    }
    
    
    /// get user profile
    ///
    /// - Parameter completion: @escaping when success get user profile, return Optional(UserModel) and Optional(String error)
    func getProfile(onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.myProfile) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message:NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    // the profile has no token: keep the token / refresh token of the logged in user
                    let user     = UserApiResponse.userWithoutToken(from: response, current: self.qiscusCore?.getUserData())
                    if self.qiscusCore?.hasSetupUser() == true {
                        onSuccess(user)
                    } else {
                        return
                    }
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        if self.qiscusCore?.hasSetupUser() == true {
                            onError(QError(message: "json: \(jsondata)"))
                        } else {
                            return
                        }
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error syncEvent Code =\(response.statusCode)\(errorMessage)")
                        if self.qiscusCore?.hasSetupUser() == true {
                            onError(QError(message: NetworkResponse.unableToDecode.rawValue))
                        } else {
                            return
                        }
                    }
                }
            }
        }
    }
    
    /// update user profile
    ///
    /// - Parameters:
    ///   - displayName: user new displayname
    ///   - avatarUrl: user new avatar url
    ///   - completion: @escaping when finish updating user profile return update Optional(UserModel) and Optional(String error message)
    func updateProfile(displayName: String = "", avatarUrl: URL? = nil, extras: [String : Any]? = nil,  onSuccess: @escaping (QAccount) -> Void, onError: @escaping (QError) -> Void) {
        if displayName.isEmpty && avatarUrl == nil {
            onError(QError(message: "Please set display name"))
            return
        }
        clientRouter.request(.updateMyProfile(name: displayName, avatarUrl: avatarUrl?.absoluteString, extras: extras)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let user = UserApiResponse.userWithoutToken(from: response, current: self.qiscusCore?.getUserData())
                        onSuccess(user)
//                    }else {
//                        onError(QError(message: "Failed to parsing results"))
//                    }
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error updateProfile Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    @available(*, deprecated, message: "will soon become unavailable.")
    func syncEvent(lastId: String, onSuccess: @escaping ([SyncEvent]) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.syncEvent(startEventId: lastId)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(syncEvent: responseData, qiscusCore: self.qiscusCore!)
                    onSuccess(response)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error syncEvent Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    func synchronizeEvent(lastEventId: String, onSuccess: @escaping ([SyncEvent]) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.syncEvent(startEventId: lastEventId)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    DispatchQueue.global(qos: .background).sync {
                        let response = ApiResponse.decode(syncEvent: responseData, qiscusCore: self.qiscusCore!)
                        onSuccess(response)
                    }
                    
                    
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error syncEvent Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    func sync(lastCommentReceivedId: String, completion: @escaping ([QMessage]?, String?) -> Void) {
        clientRouter.request(.sync(lastReceivedCommentId: lastCommentReceivedId)) { (data, response, error) in
            if error != nil {
                completion(nil, error?.localizedDescription ?? "Please check your network connection.")
            }
            if data == nil { completion(nil, "Failed to parsing response."); return }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        completion(nil, NetworkResponse.noData.rawValue)
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let comments = CommentApiResponse.comments(from: response)
                    completion(comments, nil)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                    } catch {
                        
                    }
                    
                    completion(nil, errorMessage)
                }
            }
        }
    }
    
    func blockUser(email: String, onSuccess: @escaping (QUser) -> Void, onError: @escaping (QError) -> Void) {
        userRouter.request(.block(email: email)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response    = ApiResponse.decode(from: responseData)
                    let member      = UserApiResponse.blockUser(from: response)
                    onSuccess(member)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error blockUser Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    func unblockUser(email: String, onSuccess: @escaping (QUser) -> Void, onError: @escaping (QError) -> Void) {
        userRouter.request(.unblock(email: email)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil {
                onError(QError(message: "Failed to parsing response."))
                return
                
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response    = ApiResponse.decode(from: responseData)
                    let member      = UserApiResponse.blockUser(from: response)
                    onSuccess(member)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error unblockUser Code =\(response.statusCode)\(errorMessage)")
                        onError(QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    func getBlokedUser(page: Int?, limit: Int?, onSuccess: @escaping ([QUser]) -> Void, onError: @escaping (QError) -> Void) {
        userRouter.request(.listBloked(page: page, limit: limit)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response    = ApiResponse.decode(from: responseData)
                    if let members     = UserApiResponse.blockedUsers(from: response) {
                        onSuccess(members)
                    }else {
                        onError(QError(message: "blocked_users: [], total :0"))
                    }
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error getBlockUser Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }

    //    MARK: TODO use router to network upload
    func upload(data : Data, filename: String, onSuccess: @escaping (FileModel) -> Void, onError: @escaping (QError) -> Void, progress: @escaping (Double) -> Void) {
        let endpoint = APIClient.upload
        let request: URLRequest
        
        do {
            let network = NetworkUpload()
            network.qiscusCore = self.qiscusCore
            request = try network.createRequest(route: endpoint, data: data, filename: filename)
        } catch {
            qiscusCore?.qiscusLogger.errorPrint(error.localizedDescription)
            onError(QError(message: "\(error.localizedDescription)"))
            return
        }
        qiscusCore?.qiscusLogger.networkLogger(request: request)
        
        let configuration = URLSessionConfiguration.default
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        
        let task = session.dataTask(with: request) { data, response, error in
            // if response was JSON, then parse it
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        DispatchQueue.main.async {
                            onError(QError(message: NetworkResponse.noData.rawValue))
                        }
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let file     = FileApiResponse.upload(from: response)
                    self.qiscusCore?.qiscusLogger.debugPrint("upload \(response)")
                    DispatchQueue.main.async {
                        onSuccess(file)
                    }
                case .failure(let errorMessage):
                    do {
                        if data == nil {
                            self.qiscusCore?.qiscusLogger.errorPrint("Error upload Code =\(response.statusCode)\(errorMessage)")
                            DispatchQueue.main.async {
                                onError(QError(message: NetworkResponse.unableToDecode.rawValue))
                            }
                        }else{
                            let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                            self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                            onError(QError(message: "json: \(jsondata)"))
                        }
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error upload Code =\(response.statusCode)\(errorMessage)")
                        DispatchQueue.main.async {
                            onError(QError(message: NetworkResponse.unableToDecode.rawValue))
                        }
                    }
                }
            }else{
                if error != nil {
                    DispatchQueue.main.async {
                        self.onProgress(0)
                        onError(QError(message: "\(error?.localizedDescription)"))
                    }
                }else{
                    DispatchQueue.main.async {
                        self.onProgress(0)
                        onError(QError(message: "Something wrong"))
                    }
                }
            }
        }
        
        task.resume()
        DispatchQueue.main.async {
            self.onProgress = { progressUpload in
                progress(progressUpload)
            }
        }
        
    }
    
    func download(url: URL, onSuccess: @escaping (URL) -> Void, onProgress: @escaping (Float) -> Void) {
        let file = FileModel.init(url: url)
        DispatchQueue.global(qos: .background).async {
            // check already in local
            if let localPath = self.qiscusCore?.fileManager.getlocalPath(from: url) {
                DispatchQueue.main.async {
                    onSuccess(localPath)
                }
            }else {
                self.downloadService.startDownload(file) { download in
                    download.onProgress = { progress in
                        onProgress(progress)
                    }
                    let url = download.file.url
                    download.onCompleted = { success in
                        if !success { return }
                        guard let localPath = self.qiscusCore?.fileManager.localFilePath(for: url) else { return }
                        DispatchQueue.main.async {
                            onSuccess(localPath)
                        }
                    }
                }
            }
        }
        // the callbacks are set by startDownload(configure:) before the task starts
    }
    
    func getUsers(limit : Int?, page: Int?, querySearch: String?, onSuccess: @escaping ([QUser], Meta) -> Void, onError: @escaping (QError) -> Void) {
        userRouter.request(.getUsers(page: page, limit: limit, querySearch: querySearch)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response    = ApiResponse.decode(from: responseData)
                    let meta        = UserApiResponse.meta(from: response)
                    if let members     = UserApiResponse.allUser(from: response) {
                        onSuccess(members, meta)
                    }else {
                        onError(QError(message: "Result failed to parse"))
                    }
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error getUsers Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    func event_report(moduleName: String, event: String, message: String, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.eventReport(moduleName: moduleName, event: event, message: message)) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if data == nil { onError(QError(message: "Failed to parsing response.")); return}
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message: NetworkResponse.noData.rawValue))
                        return
                    }
                    let response    = ApiResponse.decode(from: responseData)
                    onSuccess(true)
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        onError(QError(message: "json: \(jsondata)"))
                    } catch {
                        self.qiscusCore?.qiscusLogger.errorPrint("Error event_report Code =\(response.statusCode)\(errorMessage)")
                        onError( QError(message: NetworkResponse.unableToDecode.rawValue))
                    }
                }
            }
        }
    }
    
    /// get mqtt data
    ///
    /// - Parameter completion: @escaping when success get user profile, return Optional(MQTTModel) and Optional(String error)
    func getMqtt(onSuccess: @escaping (MQTTModel) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.myMQTT) { (data, response, error) in
            if error != nil {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
            }
            if let response = response as? HTTPURLResponse {
                let result = self.handleNetworkResponse(response)
                switch result {
                case .success:
                    guard let responseData = data else {
                        onError(QError(message:NetworkResponse.noData.rawValue))
                        return
                    }
                    let response = ApiResponse.decode(from: responseData)
                    let mqttData = UserApiResponse.getMQTTData(from: response)
                    onSuccess(mqttData)
                   
                case .failure(let errorMessage):
                    do {
                        let jsondata = try JSONSerialization.jsonObject(with: data!, options: .mutableContainers)
                        self.qiscusCore?.qiscusLogger.errorPrint("json: \(jsondata)")
                        
                        let data = JSON(jsondata)
                        let status = data["status"].int ?? 0
                        let errorMessage = data["error"]["message"].string ?? ""
                        
                        onError(QError(message: errorMessage))
                    } catch {
                        onError(QError(message: errorMessage))
                    }
                }
            }
        }
    }
    

    /// sdk-api answers an expired user token with 403 "Unauthorized. Token is expired".
    static func isTokenExpiredMessage(_ message: String) -> Bool {
        return message.lowercased().contains("token is expired")
    }
    
    /// Error message of an sdk-api error body (`{"error":{"message":...}}`), empty when there is none.
    static func errorMessage(from data: Data?) -> String {
        guard let data = data else { return "" }
        return JSON(data)["error"]["message"].string ?? ""
    }
    
    /// Refresh the user token with the refresh token (POST refresh_user_token). On success the
    /// new token, refresh token and expiry are saved for this QiscusCore instance.
    func refreshUserToken(userId: String, refreshToken: String, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        // a login (same or another user) or a logout while this runs makes the answer stale
        let generation = self.qiscusCore?.sessionGeneration
        clientRouter.request(.refreshUserToken(userId: userId, refreshToken: refreshToken)) { (data, response, error) in
            guard let response = response as? HTTPURLResponse else {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
                return
            }
            switch self.handleNetworkResponse(response) {
            case .success:
                guard let responseData = data else {
                    onError(QError(message: NetworkResponse.noData.rawValue))
                    return
                }
                let result = ApiResponse.decode(from: responseData)
                let token = result["token"].string ?? ""
                guard !token.isEmpty, let core = self.qiscusCore, var user = core.getUserData() else {
                    onError(QError(message: NetworkResponse.unableToDecode.rawValue))
                    return
                }
                // a late answer after logout / a new login must not touch that session
                guard user.id == userId, core.sessionGeneration == generation else {
                    onError(QError(message: "session changed while refreshing the token"))
                    return
                }
                user.token = token
                user.refreshToken = result["refresh_token"].string ?? ""
                user.tokenExpiresAt = result["token_expires_at"].string ?? ""
                core.config.user = user
                core.rearmUnauthorized()
                // the 401 counter is only reset by a successful request (Router), so a server
                // that keeps refusing the new token still ends in .isUnauthorized
                onSuccess(true)
            case .failure(let errorMessage):
                let message = NetworkManager.errorMessage(from: data)
                // 4xx: the refresh token is not accepted (invalid, expired, unauthorized): only
                // a new login helps. 5xx / others are temporary and retried by the next request.
                // (408 / 429 are temporary too)
                let code = response.statusCode
                if (400...499).contains(code), code != 408, code != 429,
                   let core = self.qiscusCore, core.sessionGeneration == generation {
                    core.notifyUnauthorized()
                }
                onError(QError(message: message.isEmpty ? errorMessage : message))
            }
        }
    }
    
    /// get the Phoenix socket token (GET api/v2/mobile/realtime_token) for this QiscusCore
    /// instance (its app id / user token headers). `onError` also gets the HTTP status (nil
    /// without a response): 404 means the app is no longer on phoenix / both.
    func getRealtimeToken(onSuccess: @escaping (String) -> Void, onError: @escaping (QError, Int?) -> Void) {
        fetchRealtimeToken(route: .realtimeToken, onSuccess: onSuccess, onError: onError)
    }

    /// get the Phoenix room token (GET api/v2/mobile/realtime_room_token?room_id=<id>)
    func getRealtimeRoomToken(roomId: String, onSuccess: @escaping (String) -> Void, onError: @escaping (QError) -> Void) {
        fetchRealtimeToken(route: .realtimeRoomToken(roomId: roomId), onSuccess: onSuccess, onError: { error, _ in
            onError(error)
        })
    }

    /// Never log the response of this call, it carries the token (see QiscusLogger.networkLogger).
    private func fetchRealtimeToken(route: APIClient, onSuccess: @escaping (String) -> Void, onError: @escaping (QError, Int?) -> Void) {
        clientRouter.request(route) { (data, response, error) in
            if let error = error {
                onError(QError(message: error.localizedDescription), (response as? HTTPURLResponse)?.statusCode)
                return
            }
            guard let response = response as? HTTPURLResponse else {
                onError(QError(message: "Please check your network connection."), nil)
                return
            }
            switch self.handleNetworkResponse(response) {
            case .success:
                guard let responseData = data else {
                    onError(QError(message: NetworkResponse.noData.rawValue), response.statusCode)
                    return
                }
                if let token = RealtimeTokenParser.parseToken(from: responseData) {
                    onSuccess(token)
                } else {
                    onError(QError(message: RealtimeTokenParser.tokenNotFoundMessage), response.statusCode)
                }
            case .failure(let errorMessage):
                onError(QError(message: errorMessage), response.statusCode)
            }
        }
    }
    
    /// Logout the user token on the server (POST logout), used when refresh token is enabled.
    func logout(userId: String, token: String, onSuccess: @escaping (Bool) -> Void, onError: @escaping (QError) -> Void) {
        clientRouter.request(.logout(userId: userId, token: token)) { (data, response, error) in
            guard let response = response as? HTTPURLResponse else {
                onError(QError(message: error?.localizedDescription ?? "Please check your network connection."))
                return
            }
            switch self.handleNetworkResponse(response) {
            case .success:
                onSuccess(true)
            case .failure(let errorMessage):
                self.qiscusCore?.qiscusLogger.errorPrint("logout error \(response.statusCode) \(errorMessage)")
                onError(QError(message: errorMessage))
            }
        }
    }
}


// MARK: Download session
extension NetworkManager : URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let sourceURL = downloadTask.originalRequest?.url else { return }
        // Atomically fetch-and-remove to avoid racing with didWriteData on
        // the same URLSession delegate queue and with startDownload from
        // background queues.
        let download = downloadService.removeDownload(for: sourceURL)
        if self.qiscusCore?.fileManager.move(fromURL: sourceURL, to: location) == true {
            download?.file.downloaded = true
            download?.onCompleted(true)
        }
    }
    
    // Updates progress info
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        // 1
        guard let url = downloadTask.originalRequest?.url,
            let download = downloadService.download(for: url) else { return }
        // 2
        download.progress = Float(totalBytesWritten) / Float(totalBytesExpectedToWrite)
        download.totalBytes = totalBytesExpectedToWrite
        download.onProgress(download.progress)
        // 3
        // let totalSize = ByteCountFormatter.string(fromByteCount: totalBytesExpectedToWrite, countStyle: .file)
        DispatchQueue.main.async {
            self.onProgressDownload(Double(download.progress))
        }

    }
    
    public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64){
        
        let uploadProgress: Double = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        DispatchQueue.main.async {
            self.onProgress(uploadProgress)
        }
        
    }
    
}
