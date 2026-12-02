// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ForConnectCore",
    platforms: [.macOS("15.0"), .iOS("18.0")],
    products: [.library(name: "ForConnectCore", targets: ["ForConnectCore"])],
    targets: [
        .target(name: "ForConnectCore"),
        .testTarget(name: "ForConnectCoreTests", dependencies: ["ForConnectCore"])
    ]
)
