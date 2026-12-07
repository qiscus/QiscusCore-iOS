//
//  QiscusLogger.swift
//  QiscusCore
//
//  Created by Arief Nur Putranto on 24/07/18.
//  Copyright © 2018 Qiscus. All rights reserved.
//

import Foundation

public class QiscusLogger: NSObject {
    var qiscusCore : QiscusCore? = nil
    func debugPrint(_ text: String) {
        if self.qiscusCore?.enableDebugPrint ?? false{
            if let appId = qiscusCore?.appID{
                 print("[QiscusCore || \(appId)] \(text)")
            }else{
                 print("[QiscusCore] \(text)")
            }
        }
    }
    
    func debugDBPrint(_ text: String) {
        if self.qiscusCore?.enableDebugPrint ?? false {
            if let appId = qiscusCore?.appID{
                 print("[QiscusCoreDB || \(appId)] \(text)")
            }else{
                 print("[QiscusCoreDB] \(text)")
            }
        }
    }
    
    func errorPrint(_ text: String) {
        if self.qiscusCore?.enableDebugPrint ?? false {
            if let appId = qiscusCore?.appID{
                 print("[QiscusCore || \(appId)] Error: \(text)")
            }else{
                 print("[QiscusCore] Error: \(text)")
            }
        }
    }
    
    func networkLogger(request: URLRequest) {
        if self.qiscusCore?.enableDebugPrint ?? false == false {
            return
        }
        
        print("\n ====================> REQUEST <============ \n")
        defer { print("\n ====================> END REQUEST <============ \n") }
        
        let urlAsString = request.url?.absoluteString ?? ""
        let urlComponents = NSURLComponents(string: urlAsString)
        
        let method = request.httpMethod != nil ? "\(request.httpMethod ?? "")" : ""
        let path = "\(urlComponents?.path ?? "")"
        let query = "\(urlComponents?.query ?? "")"
        let host = "\(urlComponents?.host ?? "")"
        
        var logOutput = """
        \(urlAsString) \n\n
        \(method) \(path)?\(query) HTTP/1.1 \n
        HOST: \(host)\n
        """
        for (key,value) in request.allHTTPHeaderFields ?? [:] {
            // the user token is a credential: never log it
            let shown = key.caseInsensitiveCompare("QISCUS-SDK-TOKEN") == .orderedSame ? "<redacted>" : value
            logOutput += "\(key): \(shown) \n"
        }
        if let body = request.httpBody {
            if QiscusLogger.carriesCredentials(request.url) {
                // login / refresh token / logout bodies carry the password or the tokens
                logOutput += "\n <redacted>"
            } else {
                logOutput += "\n \(NSString(data: body, encoding: String.Encoding.utf8.rawValue) ?? "")"
            }
        }
        
        print(logOutput)
    }
    
    func networkLogger(request: URLRequest, response: Data?) {
        if self.qiscusCore?.enableDebugPrint ?? false == false {
            return
        }
        
        print("\n ====================> RESPONSE <============ \n")
        defer { print("\n ====================> END RESPONSE <============ \n") }
        
        let urlAsString = request.url?.absoluteString ?? ""
        var responseMessage = ""
        if RealtimeAPI.isTokenURL(request.url) || QiscusLogger.carriesCredentials(request.url) {
            // realtime token / login / refresh token endpoints: never log the tokens
            responseMessage = "<redacted>"
        } else if let responseData = response {
            responseMessage = responseData.toJsonString()
        }
        
        var logOutput = """
               URL: \(urlAsString) \n
               Response: \(responseMessage)
               """
        
        if let appId = qiscusCore?.appID{
            logOutput = """
                    URL with AppID = \(appId): \(urlAsString) \n
                    Response with AppID = \(appId): \(responseMessage)
                    """
        }
        
        print(logOutput)
    }

    /// Login, refresh token and logout requests / answers carry the password, the user token
    /// or the refresh token.
    static func carriesCredentials(_ url: URL?) -> Bool {
        guard let path = url?.path else { return false }
        return ["/login_or_register", "/auth/verify_identity_token", "/refresh_user_token", "/logout"]
            .contains { path.hasSuffix($0) }
    }

    static func getDateTime() -> String{
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df.string(from: Date())
    }
}
