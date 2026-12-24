// swift-tools-version: 6.2
import PackageDescription

// What "Approachable Concurrency" turns on in an Xcode project, so that the reader
// means the same when it is copied into one.
let swiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
    .enableUpcomingFeature("MemberImportVisibility"),
]

let dependencies: [Target.Dependency] = [
    .product(name: "TrimlyMuxKit", package: "TrimlyMuxKit"),
    .product(name: "TrimlySMBKit", package: "TrimlySMBKit"),
]

let package = Package(
    name: "SMBPlayer",
    platforms: [.macOS(.v15), .iOS(.v18), .tvOS(.v18), .visionOS(.v2)],
    products: [
        .library(name: "SMBFileSource", targets: ["SMBFileSource"]),
        .executable(name: "SMBPlayer", targets: ["SMBPlayer"]),
    ],
    dependencies: [
        // The name is stated, so that it does not depend on the folder the library
        // was checked out into.
        .package(name: "TrimlyMuxKit", path: "../.."),
        .package(url: "https://github.com/zshbleaker/TrimlySMBKit", from: "1.2.2"),
    ],
    targets: [
        // The reader, on its own so that it can be copied into an app.
        .target(name: "SMBFileSource", dependencies: dependencies, swiftSettings: swiftSettings),
        .executableTarget(
            name: "SMBPlayer",
            dependencies: dependencies + ["SMBFileSource"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SMBPlayerTests",
            dependencies: dependencies + ["SMBFileSource", "SMBPlayer"],
            swiftSettings: swiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
