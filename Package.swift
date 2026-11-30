// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DeckLinkPlayer",
    platforms: [.macOS(.v13)],
    targets: [
        // Objective-C++ wrapper around the Blackmagic DeckLink SDK.
        .target(
            name: "DeckLinkBridge",
            path: "Sources/DeckLinkBridge",
            cSettings: [
                .headerSearchPath("../../ThirdParty/DeckLinkSDK/include"),
            ],
            cxxSettings: [
                .headerSearchPath("../../ThirdParty/DeckLinkSDK/include"),
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("QuartzCore"),
            ]
        ),
        // SwiftUI app.
        .executableTarget(
            name: "DeckLinkPlayer",
            dependencies: ["DeckLinkBridge"],
            path: "Sources/DeckLinkPlayer",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaToolbox"),
            ]
        ),
    ],
    cxxLanguageStandard: .cxx17
)
