// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ZaKray",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ZaKray", targets: ["ZaKray"])],
    targets: [
        .target(
            name: "VirtualDisplayBridge",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        .executableTarget(name: "ZaKray", dependencies: ["VirtualDisplayBridge"])
    ]
)
