// swift-tools-version: 5.6
// The swift-tools-version declares the minimum version of Swift required to build this package.
import PackageDescription

let package = Package(
    name: "QiscusCore",
     platforms: [
            // macOS 10.15 / iOS 13: minimum for QiscusRealtime 1.10.0 (Phoenix client uses URLSessionWebSocketTask)
            .macOS(.v10_15),
            .iOS(.v13),
    ],
    products: [
        .library(
            name: "QiscusCore",
            targets: ["QiscusCore"]),
    ],
    dependencies: [
       .package(url: "https://github.com/qiscus/QiscusRealtime-iOS.git", .upToNextMajor(from: "1.10.0")),
 	.package(url: "https://github.com/SwiftyJSON/SwiftyJSON.git", from: "5.0.2")
    ],
    targets: [
        .target(
            name: "QiscusCore",
            dependencies: [
	    .product(name: "QiscusRealtime", package: "QiscusRealtime-iOS"),
	    .product(name: "SwiftyJSON", package: "SwiftyJSON")],
	    path: "Source"),
        // Unit tests of the realtime transport rules and the ported V2 fixes (no network).
        // The other files in QiscusCoreTests use Quick/Nimble from CocoaPods and are not part
        // of this target.
        .testTarget(
            name: "QiscusCoreTests",
            dependencies: [
                "QiscusCore",
                .product(name: "QiscusRealtime", package: "QiscusRealtime-iOS"),
                .product(name: "SwiftyJSON", package: "SwiftyJSON")],
            path: "QiscusCoreTests",
            exclude: ["Info.plist", "ConfigTests.swift", "QiscusCoreTests.swift"],
            sources: ["RealtimeTransportTests.swift", "V2SyncTests.swift", "RequestSessionTests.swift"]),
    ]
)
