// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "TaskifyNative",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
        .watchOS(.v10),
    ],
    products: [
        .library(name: "TaskifyCore", targets: ["TaskifyCore"]),
        .library(name: "TaskifyWatchShared", targets: ["TaskifyWatchShared"]),
    ],
    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", exact: "1.10.0"),
        .package(
            url: "https://github.com/21-DOT-DEV/swift-secp256k1.git",
            exact: "0.25.1"
        ),
    ],
    targets: [
        .target(name: "TaskifyFileCipher", dependencies: [.product(name: "CryptoSwift", package: "CryptoSwift")]),
        .target(
            name: "TaskifyCore",
            dependencies: [
                "TaskifyWatchShared",
                "TaskifyFileCipher",
                .product(name: "P256K", package: "swift-secp256k1"),
            ],
            path: "Sources/TaskifyCore", resources: [.copy("CallAssets")]
        ),
        .target(
            name: "TaskifyWatchShared",
            dependencies: [
                .product(name: "P256K", package: "swift-secp256k1"),
            ],
            path: "Sources/TaskifyWatchShared"
        ),
        .testTarget(
            name: "TaskifyCoreTests",
            dependencies: ["TaskifyCore", "TaskifyWatchShared"],
            path: "Tests/TaskifyCoreTests"
        ),
        // Compile the Watch transport, store, and image cache for deterministic runtime
        // tests without requiring a paired Watch or changing the Xcode app target.
        .target(
            name: "TaskifyWatchChatRuntime",
            dependencies: ["TaskifyWatchShared"],
            path: "Sources/TaskifyWatchApp",
            exclude: [
                "Info.plist", "TaskifyWatchApp.swift", "TaskifyWatchAppModel.swift",
                "TaskifyWatchRootView.swift", "TaskifyWatchChatView.swift", "TaskifyWatchAudioMessaging.swift",
                "PrivacyInfo.xcprivacy",
            ],
            sources: ["TaskifyWatchChatClient.swift", "TaskifyWatchChatStore.swift", "TaskifyWatchAvatarLoader.swift",
                      "TaskifyWatchPhotoLoader.swift", "TaskifyWatchViewCache.swift", "TaskifyWatchMarkdownCache.swift",
                      "TaskifyWatchIndependentClient.swift"]
        ),
        .testTarget(
            name: "TaskifyWatchChatRuntimeTests",
            dependencies: ["TaskifyWatchChatRuntime", "TaskifyWatchShared"],
            path: "Tests/TaskifyWatchChatRuntimeTests"
        ),
    ]
)
