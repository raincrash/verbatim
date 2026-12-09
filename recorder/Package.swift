// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "verbatim-rec",
    platforms: [.macOS("14.4")],
    targets: [
        .executableTarget(
            name: "verbatim-rec",
            path: "Sources/verbatim-rec",
            exclude: ["Info.plist"]
        ),
        // Menu bar app (Verbatim.app): start/stop `verbatim record`, call-start reminders. Bundled by build-app.sh.
        .executableTarget(
            name: "verbatim-bar",
            path: "Sources/verbatim-bar",
            exclude: ["Info.plist"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
