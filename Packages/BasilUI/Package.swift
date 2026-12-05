// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BasilUI",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "BasilUI", targets: ["BasilUI"]),
    ],
    dependencies: [
        .package(path: "../BasilCore"),
        .package(path: "../BasilVFS"),
        .package(path: "../BasilOperations"),
        .package(path: "../BasilIntegrations"),
        .package(path: "../BasilGit"),
        .package(path: "../BasilSearch"),
        .package(path: "../BasilPlugins"),
        .package(path: "../BasilSync"),
        .package(path: "../BasilUsage"),
    ],
    targets: [
        .target(
            name: "BasilUI",
            dependencies: [
                .product(name: "BasilCore", package: "BasilCore"),
                .product(name: "BasilVFS", package: "BasilVFS"),
                .product(name: "BasilOperations", package: "BasilOperations"),
                .product(name: "BasilIntegrations", package: "BasilIntegrations"),
                .product(name: "BasilGit", package: "BasilGit"),
                .product(name: "BasilSearch", package: "BasilSearch"),
                .product(name: "BasilPlugins", package: "BasilPlugins"),
                .product(name: "BasilSync", package: "BasilSync"),
                .product(name: "BasilUsage", package: "BasilUsage"),
            ]
        ),
        .testTarget(name: "BasilUITests", dependencies: ["BasilUI"]),
    ]
)
