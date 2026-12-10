// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "revyl-rex-pane",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "revyl-rex-pane", path: "Sources/revyl-rex-pane"),
    ]
)
