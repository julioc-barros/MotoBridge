// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "MotoBridgeProtocol",
    platforms: [
        .iOS(.v15),
        .macOS(.v12) // permite rodar os testes de framing em macOS/Linux sem CoreBluetooth
    ],
    products: [
        .library(name: "MotoBridgeProtocol", targets: ["MotoBridgeProtocol"])
    ],
    targets: [
        .target(
            name: "MotoBridgeProtocol",
            path: "Sources/MotoBridgeProtocol"
        ),
        .testTarget(
            name: "MotoBridgeProtocolTests",
            dependencies: ["MotoBridgeProtocol"],
            path: "Tests/MotoBridgeProtocolTests"
        )
    ]
)
