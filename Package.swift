// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ClipV",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ClipV", targets: ["ClipV"])
    ],
    targets: [
        .executableTarget(
            name: "ClipV",
            path: "Sources/ClipV",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
