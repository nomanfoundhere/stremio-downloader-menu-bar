// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StremioDownloader",
    platforms: [
        .macOS(.v15),
    ],
    dependencies: [
        .package(url: "https://github.com/anomalyco/tear", from: "0.3.1"),
    ],
    targets: [
        .target(
            name: "StremioCore",
            path: "Core",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "stremio-tear-host",
            dependencies: [
                "StremioCore",
                .product(name: "TearHost", package: "tear"),
            ],
            path: "TearHost",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
