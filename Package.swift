// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FanCheck",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "FanCheck", targets: ["FanCheck"]),
        .executable(name: "FanCheckHelper", targets: ["FanCheckHelper"]),
        .executable(name: "FanCheckChecks", targets: ["FanCheckChecks"])
    ],
    targets: [
        .target(name: "CSMC", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "FanCore", dependencies: ["CSMC"]),
        .executableTarget(name: "FanCheck", dependencies: ["FanCore"]),
        .executableTarget(name: "FanCheckHelper", dependencies: ["FanCore", "CSMC"]),
        .executableTarget(name: "FanCheckChecks", dependencies: ["FanCore"], path: "Tests/FanCoreTests")
    ]
)
