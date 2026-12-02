// swift-tools-version:6.0
import PackageDescription

// archie-62822 hardware probe: the conversation capture graph with voice processing on the default input/output,
// in two variants — `base` (DictateKit 1.29.21's product graph = 62.8.21's) and `fixed` (one client format on both
// sides of the VPIO unit; the next build's candidate, kept here as tool code). Self-contained: no DictateKit dependency.
// The architect runs it; it opens the microphone, so no build lane or test ever does.
let package = Package(
    name: "vp-start",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "ProbeObjC"),
        .executableTarget(name: "vp-start", dependencies: ["ProbeObjC"]),
    ],
    swiftLanguageModes: [.v5]
)
