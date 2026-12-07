//
//  QKeychainAccess.swift
//  QiscusCore
//
//  Created by arief nur putranto on 05/11/24.
//

import Foundation
import UIKit

class QKeychainAccess {

    /// Creates a new unique device identifier (identifierForVendor) or returns the one
    /// stored in the keychain earlier, so it survives a reinstall.
    static func getUUID(bundleId : String) -> String? {
        let keychain = QKeychainAccess()
        let uuidKey = "\(bundleId).unique_uuid"
        if let uuid = try? keychain.queryKeychainData(itemKey: uuidKey) {
            return uuid
        }
        guard let newId = UIDevice.current.identifierForVendor?.uuidString else {
            return nil
        }
        try? keychain.addKeychainData(itemKey: uuidKey, itemValue: newId)
        return newId
    }

    func addKeychainData(itemKey: String, itemValue: String) throws {
        guard let valueData = itemValue.data(using: .utf8) else {
            return
        }
        //delete old value if stored first
        try? deleteKeychainData(itemKey: itemKey)

        let queryAdd: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject,
            kSecValueData as String: valueData as AnyObject,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        _ = SecItemAdd(queryAdd as CFDictionary, nil)
    }

    func deleteKeychainData(itemKey: String) throws {
        let queryDelete: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject
        ]
        _ = SecItemDelete(queryDelete as CFDictionary)
    }

    func queryKeychainData (itemKey: String) throws -> String? {
        let queryLoad: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject,
            kSecReturnData as String: kCFBooleanTrue,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let resultCodeLoad = withUnsafeMutablePointer(to: &result) {
            SecItemCopyMatching(queryLoad as CFDictionary, UnsafeMutablePointer($0))
        }
        if resultCodeLoad != errSecSuccess {
            return nil
        }
        guard let resultVal = result as? Data, let keyValue = String(data: resultVal, encoding: .utf8), !keyValue.isEmpty else {
            return nil
        }
        return keyValue
    }
}
