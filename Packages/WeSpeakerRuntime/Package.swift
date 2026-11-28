// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "WeSpeakerRuntime", platforms: [.macOS(.v14)], products: [.library(name: "WeSpeakerRuntime", targets: ["WeSpeakerRuntime"])], targets: [.target(name: "WeSpeakerRuntime")])
