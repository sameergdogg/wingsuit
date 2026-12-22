// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Wingsuit",
    platforms: [.macOS(.v15)],
    targets: [
        // AppKit-free and tested: tool catalog, approval rules, key names, screen outline, JSON, socket.
        .target(name: "SuitCore"),
        // The menu-bar app. Swift 5 mode: Carbon hot keys, NSEvent monitors, AX and Process callbacks.
        .executableTarget(name: "Wingsuit", dependencies: ["SuitCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // MCP stdio server that `claude` starts; relays tool calls to the app.
        .executableTarget(name: "wingsuit-mcp", dependencies: ["SuitCore"]),
        .testTarget(name: "SuitCoreTests", dependencies: ["SuitCore"]),
    ]
)
