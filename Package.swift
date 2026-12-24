// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "meetingteam",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "meetingteam", targets: ["meetingd"])],
    targets: [
        .executableTarget(
            name: "meetingd",
            path: "Sources/meetingd",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
