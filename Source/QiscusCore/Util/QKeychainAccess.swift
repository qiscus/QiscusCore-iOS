//
//  QKeychainAccess.swift
//  QiscusCore
//
//  Created by arief nur putranto on 05/11/24.
//

import Foundation
import UIKit

class QKeychainAccess {

    enum ReadResult: Equatable {
        case found(String)
        case notFound
        /// keychain not readable right now (e.g. errSecInteractionNotAllowed before the first
        /// unlock): the stored id must not be replaced
        case unavailable(OSStatus)
    }

    /// The device id: identifierForVendor stored in the keychain, so it survives a reinstall.
    /// A new one is stored only when there is none (errSecItemNotFound); when the keychain
    /// cannot be read right now the current identifierForVendor is returned without storing it.
    static func getUUID(bundleId : String) -> String? {
        let keychain = QKeychainAccess()
        let uuidKey = "\(bundleId).unique_uuid"
        switch keychain.read(itemKey: uuidKey) {
        case .found(let uuid):
            // items stored before 3.0.0-beta.24 used WhenUnlocked: readable in the background
            // (push, background fetch) only with AfterFirstUnlock
            keychain.migrateAccessibility(itemKey: uuidKey)
            return uuid
        case .unavailable:
            return UIDevice.current.identifierForVendor?.uuidString
        case .notFound:
            guard let newId = UIDevice.current.identifierForVendor?.uuidString else {
                return nil
            }
            keychain.add(itemKey: uuidKey, itemValue: newId)
            return newId
        }
    }

    private static let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    func add(itemKey: String, itemValue: String) {
        guard let valueData = itemValue.data(using: .utf8) else {
            return
        }
        let queryAdd: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject,
            kSecValueData as String: valueData as AnyObject,
            kSecAttrAccessible as String: QKeychainAccess.accessible
        ]
        let status = SecItemAdd(queryAdd as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let query: [String: AnyObject] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrAccount as String: itemKey as AnyObject
            ]
            let update: [String: AnyObject] = [
                kSecValueData as String: valueData as AnyObject,
                kSecAttrAccessible as String: QKeychainAccess.accessible
            ]
            _ = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        }
    }

    /// Moves an existing item to AfterFirstUnlockThisDeviceOnly (keeps its value).
    func migrateAccessibility(itemKey: String) {
        let query: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject
        ]
        let update: [String: AnyObject] = [
            kSecAttrAccessible as String: QKeychainAccess.accessible
        ]
        _ = SecItemUpdate(query as CFDictionary, update as CFDictionary)
    }

    func read(itemKey: String) -> ReadResult {
        let queryLoad: [String: AnyObject] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: itemKey as AnyObject,
            kSecReturnData as String: kCFBooleanTrue,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = withUnsafeMutablePointer(to: &result) {
            SecItemCopyMatching(queryLoad as CFDictionary, UnsafeMutablePointer($0))
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        guard status == errSecSuccess else {
            return .unavailable(status)
        }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty else {
            return .notFound
        }
        return .found(value)
    }
}
