// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "manta-sensors",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(name: "manta-sensors", path: "Sources")
    ]
)
