// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ReiNeoKit",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [.library(name: "ReiNeoKit", targets: ["ReiNeoKit"])],
    targets: [
        .target(name: "ReiNeoKit"),
        .testTarget(name: "ReiNeoKitTests", dependencies: ["ReiNeoKit"]),
    ]
)
