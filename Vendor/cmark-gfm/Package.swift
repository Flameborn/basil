// swift-tools-version: 6.0
// GitHub's cmark-gfm (CommonMark with GitHub's extensions: tables, strikethrough, autolinks,
// task lists, the tag filter, footnotes), vendored unmodified from
// https://github.com/github/cmark-gfm tag 0.29.0.gfm.14. See VERSION.
import PackageDescription

let package = Package(
    name: "cmark-gfm",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "CmarkGFM", targets: ["CmarkGFM"]),
    ],
    targets: [
        .target(
            name: "CCmarkGFM",
            exclude: ["case_fold_switch.inc", "entities.inc"],
            cSettings: [
                .headerSearchPath("."),
                .define("CMARK_GFM_STATIC_DEFINE"),
                .define("CMARK_GFM_EXTENSIONS_STATIC_DEFINE"),
                .unsafeFlags(["-O3", "-w"]),
            ]
        ),
        .target(name: "CmarkGFM", dependencies: ["CCmarkGFM"]),
        .testTarget(name: "CmarkGFMTests", dependencies: ["CmarkGFM"]),
    ]
)
