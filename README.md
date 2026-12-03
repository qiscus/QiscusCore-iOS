# [QiscusCore](https://github.com/qiscus) - Messaging and Chat Core API for iOS
[Qiscus](https://qiscus.com) Enable custom in-app messaging in your Mobile App and Web using Qiscus Chat SDK and Messaging API

[![Platform](https://img.shields.io/badge/platform-iOS-orange.svg)](https://cocoapods.org/pods/QiscusCore)
[![Languages](https://img.shields.io/badge/language-Objective--C%20%7C%20Swift-orange.svg)](https://github.com/qiscus)
[![CocoaPods](https://img.shields.io/badge/pod-v3.0.109-green.svg)](https://cocoapods.org/pods/QiscusCore)


## Installation Cocoapods

[CocoaPods](https://cocoapods.org) is a dependency manager for Cocoa projects. You can install it with the following command:

```bash
$ gem install cocoapods
```

To integrate QiscusCore into your Xcode project using CocoaPods, specify it in your `Podfile`:

```ruby
source 'https://github.com/CocoaPods/Specs.git'
platform :ios, '13.0'
use_frameworks!

target '<Your Target Name>' do
    pod 'QiscusCore'
end
```

Then, run the following command:

```bash
$ pod install
```

## Installation Swift Package Manager (SPM)
You can use The Swift Package Manager to install QiscusCore by adding the proper description to your Package.swift file:

```
import PackageDescription

let package = Package(
    name: "YOUR_PROJECT_NAME",
    dependencies: [
        .package(url: "https://github.com/qiscus/QiscusCore-iOS.git", from: "1.13.1"),
    ]
)
```

## Installation Carthage 
[Carthage](https://github.com/Carthage/Carthage) is a decentralized dependency manager that builds your dependencies and provides you with binary frameworks. To integrate QiscusCore into your Xcode project using Carthage, specify it in your Cartfile:

```bash
$ github "qiscus/QiscusCore-iOS" "carthage-support"
```

## Setup

### Init AppId
Initiate qiscus with app id

```
QiscusCore.setup(WithAppID: "yourAppId")
```


## Authentication

### Authentication with UserID & UserKey

```
QiscusCore.login(userID: userID, userKey: key) { (result, error) in
    if result != nil {
        print("success")
    }else {
        print("error \(String(describing: error?.message))")
    }
}
```

### Authentication with JWT

```
QiscusCore.login(withIdentityToken: identityToken, completion: { (result, error) in
     if result != nil {
        print("success")
     }else{
        print("error \(String(describing: error?.message))")
    }
})
```


## Realtime transport

The realtime transport is chosen per app by the server (`realtime_transport` in `/config`), no code change is needed:

| Transport | Messages, status, typing | Presence, custom events | Channel room comments |
|-----------|--------------------------|-------------------------|-----------------------|
| `mqtt` (default, also for an unknown value) | MQTT | MQTT | MQTT |
| `both` | Phoenix (falls back to MQTT for the session when Phoenix fails 3 times in a row before its first successful join) | MQTT | MQTT |
| `phoenix` | Phoenix | not available (no-op) | not realtime, they arrive through the periodic sync |

Typing is published on both transports in `both`. In `phoenix` there is no MQTT fallback: while Phoenix is reconnecting, or when the realtime url is missing, messages arrive through the periodic sync. Requires iOS 13 or later.


## Docs

for other documents can be viewed on this page, [Qiscus Docs](https://documentation.qiscus.com/chat-sdk-ios)


## Example

You can download example how to use QiscusCore with advance usage from [QiscusCore Example](https://github.com/qiscus/qiscus-chat-sdk-ios-sample).

## Security Disclosure / Question / Other

If you any security disclosure, question, or other, you can make [Ticket](https://support.qiscus.com/hc/en-us/requests/new)


