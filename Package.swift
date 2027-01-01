// swift-tools-version:5.9
import PackageDescription

var products: [Product] = [.executable(name: "tinypxe", targets: ["tinypxe"])]
var targets: [Target] = [
    .target(name: "TinyPXECore"),
    .executableTarget(name: "tinypxe", dependencies: ["TinyPXECore"]),
    .testTarget(name: "TinyPXECoreTests", dependencies: ["TinyPXECore"]),
]
#if os(macOS)
products.append(.executable(name: "TinyPXEApp", targets: ["TinyPXEApp"]))
targets.append(.executableTarget(name: "TinyPXEApp", dependencies: ["TinyPXECore"]))
#endif

let package = Package(name: "TinyPXE", platforms: [.macOS(.v14)], products: products, targets: targets)
