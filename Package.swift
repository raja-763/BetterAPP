// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BetterAPP",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "BetterAPP", path: "Sources/BetterAPP")
    ]
)
