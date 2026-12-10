// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Dimhop",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "dimhop", targets: ["Dimhop"])],
    dependencies: [
        .package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.19.0")
    ],
    targets: [
        .systemLibrary(name: "CRemoveFile"),
        .target(name: "DimhopCore"),
        .target(name: "ProviderBridge"),
        .executableTarget(name: "DimhopFileProvider", dependencies: ["ProviderBridge"],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])]),
        .executableTarget(
            name: "Dimhop",
            dependencies: [
                "CRemoveFile",
                "ProviderBridge",
                "DimhopCore",
                .product(name: "TOMLDecoder", package: "TOMLDecoder"),
                .product(name: "SwiftTerm", package: "SwiftTerm")
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "DimhopTests", dependencies: ["Dimhop", "DimhopCore", "ProviderBridge"],
                    resources: [.copy("Fixtures/landscape.mp4")])
    ],
    swiftLanguageModes: [.v5]
)
