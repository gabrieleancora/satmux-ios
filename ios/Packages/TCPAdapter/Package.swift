// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TCPAdapter",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "TCPAdapter", targets: ["TCPAdapter"])],
    targets: [
        .target(
            name: "CTCPAdapter",
            exclude: ["lwip/COPYING"],
            cSettings: [.headerSearchPath("port"), .headerSearchPath("lwip/src/include")]
        ),
        .target(name: "TCPAdapter", dependencies: ["CTCPAdapter"])
    ]
)
