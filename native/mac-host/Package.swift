// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "MantaHost",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(name: "MantaHost", path: "Sources/MantaHost")
    ]
)
