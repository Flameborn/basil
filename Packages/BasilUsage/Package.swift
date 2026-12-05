// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BasilUsage",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "BasilUsage", targets: ["BasilUsage"]),
    ],
    dependencies: [
        .package(path: "../BasilCore"),
        .package(path: "../BasilVFS"),
        .package(path: "../BasilOperations"),
        .package(path: "../../Vendor/BLAKE3"),
    ],
    targets: [
        .target(
            name: "BasilUsage",
            dependencies: [
                .product(name: "BasilCore", package: "BasilCore"),
                .product(name: "BasilVFS", package: "BasilVFS"),
                .product(name: "BasilOperations", package: "BasilOperations"),
                .product(name: "BLAKE3", package: "BLAKE3"),
            ]
        ),
        .testTarget(name: "BasilUsageTests", dependencies: ["BasilUsage"]),
    ]
)
