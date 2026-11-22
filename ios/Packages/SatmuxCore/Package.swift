// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SatmuxCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "SatmuxCore", targets: ["SatmuxCore"])],
    targets: [
        .target(
            name: "CSatmux",
            linkerSettings: [.linkedLibrary("z", .when(platforms: [.iOS, .macOS]))]
        ),
        .target(name: "SatmuxCore", dependencies: ["CSatmux"]),
        .testTarget(name: "SatmuxCoreTests", dependencies: ["SatmuxCore"]),
    ]
)
