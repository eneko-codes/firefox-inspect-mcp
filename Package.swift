// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "firefox-inspect-mcp",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "FirefoxInspectCore"),
        .executableTarget(
            name: "firefox-inspect-mcp",
            dependencies: ["FirefoxInspectCore"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Resources/Info.plist",
                ])
            ]
        ),
        .testTarget(name: "FirefoxInspectCoreTests", dependencies: ["FirefoxInspectCore"]),
    ]
)
