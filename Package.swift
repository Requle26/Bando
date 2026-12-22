// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Bando",
    platforms: [.macOS("14.2")],
    products: [.executable(name: "Bando", targets: ["Bando"])],
    targets: [.executableTarget(name: "Bando")]
)
