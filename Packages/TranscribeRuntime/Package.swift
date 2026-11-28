// swift-tools-version: 5.9
import PackageDescription

// Swift bindings from transcribe.cpp 0.4.1 (5700f127e38dd53c4735ea23ef743b4b538eacd4).
// The release binary is pinned by SHA-256 and is downloaded by SwiftPM.
let package = Package(
    name: "TranscribeRuntime",
    platforms: [.macOS(.v13)],
    products: [.library(name: "TranscribeCpp", targets: ["TranscribeCpp"])],
    targets: [
        .binaryTarget(name: "CTranscribe", url: "https://github.com/handy-computer/transcribe.cpp/releases/download/v0.4.1/TranscribeCpp.xcframework.zip", checksum: "fb5646e564036a6c49659e3efcf72eb567af20da31b8569045c9a08181d35126"),
        .target(name: "TranscribeCpp", dependencies: ["CTranscribe"], linkerSettings: [
            .linkedLibrary("c++"), .linkedLibrary("z"), .linkedFramework("Accelerate"),
            .linkedFramework("Foundation"), .linkedFramework("Metal"), .linkedFramework("MetalKit")
        ])
    ]
)
