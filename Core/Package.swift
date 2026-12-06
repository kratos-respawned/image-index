// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ImageIndexCore",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "ImageIndexCore", targets: ["ImageIndexCore"]),
        .executable(name: "imageindex-cli", targets: ["imageindex-cli"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0")
    ],
    targets: [
        .target(
            name: "ImageIndexCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")],
            resources: [
                .copy("Resources/clip-merges.txt"),
                .copy("Resources/models-manifest.json"),
                .copy("Resources/geonames-cities.tsv"),
                .copy("Resources/geonames-admin1.tsv"),
            ]
        ),
        .executableTarget(name: "imageindex-cli", dependencies: ["ImageIndexCore"]),
        .testTarget(
            name: "ImageIndexCoreTests",
            dependencies: ["ImageIndexCore"],
            resources: [.copy("Resources/e2e-vectors.json")]
        ),
    ]
)
