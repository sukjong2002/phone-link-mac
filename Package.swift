// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhoneLinkKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "PhoneLinkKit", targets: ["PLWire", "PLAuth", "PLRelay", "PLNano", "PLFeatures"]),
        .executable(name: "PhoneLinkMac", targets: ["PhoneLinkMac"])
    ],
    targets: [
        .target(name: "PLWire"),
        .target(name: "PLAuth", dependencies: ["PLWire"]),
        .target(name: "PLRelay", dependencies: ["PLWire", "PLAuth"]),
        .target(name: "PLNano", dependencies: ["PLWire"]),
        .target(name: "PLFeatures", dependencies: ["PLWire", "PLAuth", "PLRelay", "PLNano"]),
        .executableTarget(name: "PhoneLinkMac", dependencies: ["PLWire", "PLAuth", "PLFeatures"]),
        .executableTarget(name: "PhoneLinkKitTests", dependencies: ["PLWire", "PLAuth", "PLRelay", "PLNano", "PLFeatures"], path: "Tests/PhoneLinkKitTests", resources: [.copy("Fixtures")])
    ]
)
