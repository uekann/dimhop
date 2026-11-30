// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Dimhop",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "dimhop", targets: ["Dimhop"])],
    dependencies: [
        .package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5")
    ],
    targets: [
        .executableTarget(
            name: "Dimhop",
            dependencies: [.product(name: "TOMLDecoder", package: "TOMLDecoder")],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "DimhopTests", dependencies: ["Dimhop"])
    ],
    swiftLanguageModes: [.v5]
)
