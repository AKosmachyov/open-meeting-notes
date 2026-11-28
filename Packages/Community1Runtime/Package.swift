// swift-tools-version: 5.10
import PackageDescription
let package = Package(
    name: "Community1Runtime",
    platforms: [.macOS(.v14)],
    products: [.library(name: "Community1Runtime", targets: ["Community1Runtime"])],
    targets: [
        .target(name: "Community1Runtime", dependencies: ["Community1CoreMLBridge"]),
        .target(
            name: "Community1CoreMLBridge",
            linkerSettings: [.linkedFramework("CoreML")]
        )
    ]
)
