// swift-tools-version:6.0
import PackageDescription

// archie-62822 hardware probe: the conversation capture graph with voice processing on the default input/output.
// Built from the SAME DictateKit graph builder the recorder uses (`VoiceProcessingGraph`). The architect runs it;
// it opens the microphone, so no build lane or test ever does.
let package = Package(
    name: "vp-start",
    platforms: [.macOS("26.0")],
    dependencies: [.package(name: "Dictate", path: "../../..")],
    targets: [
        .executableTarget(name: "vp-start", dependencies: [.product(name: "DictateKit", package: "Dictate")]),
    ],
    swiftLanguageModes: [.v5]
)
