import AVFoundation
import Foundation

// vp-start --graph base|fixed [--no-channel-guard]   (architect only: opens the default input/output with voice processing; plays NOTHING)
// Prints exactly one line and exits 0 (started) or 1 (refused):
// VP_PROBE result=<started|refused> err=<code|-> in_fmt=<rate/ch> out_fmt=<rate/ch> first_buffer_ms=<n|-> init_ms=<n>
// Order = DictateKit's conversation VP start (graph code in Graph.swift): graph (enable + client formats) → minimum ducking → the >2-channel
// guard → tap → prepare → start. `in_fmt` = the input node's bus-0 client format after the tap, `out_fmt` = the
// mainMixer → output connection's. Both ms are from the probe's start (before enabling), like tap2 → first kept.
let t0 = ProcessInfo.processInfo.systemUptime
let args = CommandLine.arguments
let value = args.firstIndex(of: "--graph").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? "fixed"
guard let graph = VoiceProcessingGraph(rawValue: value) else {
    FileHandle.standardError.write(Data("usage: vp-start --graph base|fixed [--no-channel-guard]\n".utf8))
    exit(2)
}
func show(_ format: AVAudioFormat?) -> String {
    format.map { "\(Int($0.sampleRate))/\($0.channelCount)" } ?? "-"
}
func ms(_ t: TimeInterval) -> Int { Int(((t - t0) * 1000).rounded()) }

final class FirstBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var at: TimeInterval?
    func mark() { lock.withLock { if at == nil { at = ProcessInfo.processInfo.systemUptime } } }
    var value: TimeInterval? { lock.withLock { at } }
}

let engine = AVAudioEngine()
let first = FirstBuffer()
var err = "-", inFormat = "-", outFormat = "-", started = false
var initAt = t0
do {
    try captureObjC {
        let tap = try graph.build(on: VoiceProcessingIO(engine: engine))
        let input = engine.inputNode
        input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        if !args.contains("--no-channel-guard"), input.inputFormat(forBus: 0).channelCount > 2 {
            err = "multichannel_input"
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: tap) { _, _ in first.mark() }
        inFormat = show(input.outputFormat(forBus: 0))
        outFormat = show(engine.outputNode.inputFormat(forBus: 0))
        engine.prepare()
        try engine.start()
        started = true
    }
} catch {
    err = String((error as NSError).code)
}
initAt = ProcessInfo.processInfo.systemUptime
if started { Thread.sleep(forTimeInterval: 3) }
_ = try? captureObjC {
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    try engine.inputNode.setVoiceProcessingEnabled(false)
}
let firstMs = first.value.map { String(ms($0)) } ?? "-"
print("VP_PROBE result=\(started ? "started" : "refused") err=\(err) in_fmt=\(inFormat) out_fmt=\(outFormat)"
      + " first_buffer_ms=\(firstMs) init_ms=\(ms(initAt))")
exit(started ? 0 : 1)
