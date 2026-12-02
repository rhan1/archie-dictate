import AVFoundation
import ProbeObjC

/// One VPIO unit serves input AND output; Apple refuses to initialize it (`AUVPAggregate: client-side input and
/// output formats do not match`, -10875) when the capture tap's client format differs from mainMixer → output's.
/// `.base` = DictateKit 1.29.21's product graph (62.8.21): enable VP, implicit mixer → output at the output's own
/// layout, nil tap (the unit's 48 kHz/9 ch). `.fixed` = mono at the unit's own client rate on BOTH sides.
/// Returns the tap format (nil = the node's own). Moved out of the product by the archie-62822 size ruling.
enum VoiceProcessingGraph: String {
    case base, fixed
    func build(on io: VoiceProcessingIO) throws -> AVAudioFormat? {
        guard try io.enable() else { throw NSError(domain: "vp-start", code: 2, userInfo: [NSLocalizedDescriptionKey: "enable_refused"]) }
        guard self == .fixed else { io.connectOutput(nil); return nil }
        let rate = [io.inputClient().sampleRate, io.outputHardware().sampleRate].first { $0 > 0 } ?? 48_000
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            throw NSError(domain: "vp-start", code: 3, userInfo: [NSLocalizedDescriptionKey: "no mono format"])
        }
        io.connectOutput(format)
        return format
    }
}

/// The engine calls the graph makes. `connectOutput(nil)` = the implicit mixer → output (touching `mainMixerNode`).
struct VoiceProcessingIO {
    var enable: () throws -> Bool
    var inputClient: () -> AVAudioFormat
    var outputHardware: () -> AVAudioFormat
    var connectOutput: (AVAudioFormat?) -> Void

    init(engine: AVAudioEngine) {
        enable = {
            if !engine.inputNode.isVoiceProcessingEnabled { try engine.inputNode.setVoiceProcessingEnabled(true) }
            return engine.inputNode.isVoiceProcessingEnabled
        }
        inputClient = { engine.inputNode.outputFormat(forBus: 0) }
        outputHardware = { engine.outputNode.outputFormat(forBus: 0) }
        connectOutput = { format in
            let mixer = engine.mainMixerNode
            if let format { engine.connect(mixer, to: engine.outputNode, format: format) }
        }
    }
}

/// DictateKit's `captureObjC`, for this tool: Objective-C exceptions become thrown errors.
func captureObjC<T>(_ operation: () throws -> T) throws -> T {
    var result: Result<T, Error>?
    var exception: NSError?
    let returned = ProbeTryObjC({ result = Result { try operation() } }, &exception)
    guard returned else { throw exception ?? NSError(domain: "vp-start.objc", code: 1) }
    return try result!.get()
}
