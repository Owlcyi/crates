// swift-tools-version: 6.0
// Tools version 6.0 compiles every target in the Swift 6 language mode (strict concurrency checking).

import PackageDescription

let package = Package(
    name: "CratesCore",
    platforms: [.macOS(.v15)],
    products: [
        // The only thing the app imports. Everything else in the package stays internal.
        .library(name: "CratesCore", targets: ["CratesCore"]),
    ],
    dependencies: [
        // GRDB is the package's only external dependency (MIT). `from:` accepts 7.12.1 up to, not including, 8.0.0.
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(
            name: "CratesCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            // `.copy` keeps the folder and the files byte for byte; `.process` would flatten the folder.
            resources: [.copy("Storage/Migrations")]
        ),
        .testTarget(
            name: "CratesCoreTests",
            dependencies: ["CratesCore", .product(name: "GRDB", package: "GRDB.swift")],
            // Data directories written by the legacy app; tests only ever open copies.
            resources: [.copy("Fixtures")]
        ),
    ]
)
