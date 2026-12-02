import Foundation
import AVFoundation
import DictateCore

/// One capture-unit factory boundary. The engine arm supplies an input-node
/// VPIO implementation and its existing HAL implementation. Tests supply
/// units that never instantiate AVAudioEngine or touch devices.
struct CaptureInputUnit {
    var start: () throws -> Void
    var dispose: () -> Void
    var configure: (AVAudioVoiceProcessingOtherAudioDuckingConfiguration) throws -> Void = { _ in }
    /// Read AFTER configure: enabling VP can replace mono hardware with an aggregate input.
    var hardwareChannels: () throws -> AVAudioChannelCount = { 1 }
}

enum CaptureVoiceProcessing {
    enum Unit: String { case halout, vpio }
    enum State: String { case off, on, unavailable, fallback }
    struct Refusal: Error { let reason: String; var code: Int? = nil }
    /// 1.29.21 (archie-62822 Item 1): an unsettled VP attempt is abandoned this long after it began (the built-in
    /// carries meanwhile). 12-01's whole refusal took 790 ms and still reports its own code; 1.0 s = the ruling's ceiling.
    static let startBound: TimeInterval = 1.0

    /// Best effort: release VPIO's aggregate before the engine is discarded, even on refusal.
    static func disableBeforeTeardown(_ disable: () throws -> Void, note: (String) -> Void) {
        do {
            try captureObjC(disable)
            note("vp_disabled_before_teardown=1")
        } catch {
            note("vp_disable_error=\((error as NSError).code)")
        }
    }

    /// A refusal discards the entire possibly-mutated VPIO graph before a
    /// fresh legacy graph is started. There is no toggle-back on a poisoned
    /// unit, and errors starting the fallback still propagate to the host.
    /// `settle` (1.29.21): false once the bound abandoned this attempt — its late result is disposed, never adopted.
    static func start(requested: Bool, builtin: Bool, bluetooth: Bool?,
                      fallbackEnabled: Bool = true,
                      make: (Unit) throws -> CaptureInputUnit,
                      note: (String) -> Void, stateChanged: (State) -> Void = { _ in },
                      settle: () -> Bool = { true }) throws -> State {
        guard requested else { stateChanged(.off); try make(.halout).start(); return .off }
        let reason: String?
        if bluetooth == true { reason = "bluetooth_route" }
        else if bluetooth == nil { reason = "route_unknown" }
        else if !builtin { reason = "unsupported_route" }
        else { reason = nil }
        if let reason {
            stateChanged(.unavailable)
            note("voice_processing=unavailable reason=\(reason)")
            try make(.halout).start()
            return .unavailable
        }
        var processed: CaptureInputUnit?
        do {
            let unit = try make(.vpio)
            processed = unit
            try unit.configure(AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min))
            if fallbackEnabled, try unit.hardwareChannels() > 2 {
                throw Refusal(reason: "multichannel_input")
            }
            try unit.start()
            guard settle() else { throw Refusal(reason: "start_timeout") }
            stateChanged(.on)
            note("voice_processing=on")
            return .on
        } catch {
            processed?.dispose()
            let reason = (error as? Refusal)?.reason ?? "unit_failed"
            let settled = settle()
            if reason == "multichannel_input", settled {
                return try startFallback(reason: reason, make: make, note: note, stateChanged: stateChanged)
            }
            let code = (error as? Refusal).map { $0.code } ?? (error as NSError).code
            let line = "reason=\(reason)" + (code.map { " err=\($0)" } ?? "")
            if settled { stateChanged(.unavailable) }
            // The bound already wrote this attempt's one unavailable line.
            note(settled ? "voice_processing=unavailable \(line)" : "voice_processing_abandoned \(line)")
            try make(.halout).start()
            return .unavailable
        }
    }

    /// The health clock owns this retry, before it can emit mic_dead. A real tap callback
    /// (including quiet PCM) disarms it; stale/zero audio after a callback keeps normal health policy.
    static func firstBufferExpired(state: State, receivedBuffer: Bool,
                                   health: CaptureHealth, at now: TimeInterval) -> Bool {
        guard state == .on, !receivedBuffer, let boundary = health.boundary else { return false }
        return now >= boundary + CaptureHealth.failAfter
    }

    static func startFallback(reason: String, make: (Unit) throws -> CaptureInputUnit,
                              note: (String) -> Void, stateChanged: (State) -> Void = { _ in }) throws -> State {
        stateChanged(.fallback)
        note("voice_processing=fallback reason=\(reason)")
        do { try make(.halout).start() }
        catch {
            let reason = CaptureBuiltInSelector.isFormatNotReady(error)
                ? "format_not_ready" : "select_err=\((error as NSError).code)"
            let native = error as NSError
            note("voice_processing=fallback_failed reason=\(reason)")
            note("voice_processing=fallback_error domain=\(native.domain) code=\(native.code) phase=plain_start")
            throw error
        }
        return .fallback
    }
}

/// 1.29.21 (archie-62822 Item 2): one VPIO unit serves input AND output, and Apple refuses to initialize it
/// (`client-side input and output formats do not match`, -10875) when the tap's client format differs from the
/// mainMixer → output connection's. `.base` = 62.8.21 (nil tap = 48 kHz/9 ch vs the output's own layout);
/// `.fixed` = mono at the unit's own client rate on BOTH sides. Shared with `tools/probes/vp-start`; returns the tap format.
public enum VoiceProcessingGraph: String, Sendable {
    case base, fixed
    public func build(on io: VoiceProcessingIO) throws -> AVAudioFormat? {
        guard try io.enable() else { throw CaptureVoiceProcessing.Refusal(reason: "enable_refused") }
        guard self == .fixed else { io.connectOutput(nil); return nil }
        let rate = [io.inputClient().sampleRate, io.outputHardware().sampleRate].first { $0 > 0 } ?? 48_000
        let format = try NativePCM.format(.pcmFormatFloat32, rate: rate, channels: 1, interleaved: false)
        io.connectOutput(format)
        return format
    }
}

/// The engine calls the graph makes (tests: a fake unit). `connectOutput(nil)` = the implicit mixer → output (62.8.21).
public struct VoiceProcessingIO {
    var enable: () throws -> Bool
    var inputClient: () -> AVAudioFormat
    var outputHardware: () -> AVAudioFormat
    var connectOutput: (AVAudioFormat?) -> Void
}

extension VoiceProcessingIO {
    public init(engine: AVAudioEngine) {
        self.init(enable: {
            if !engine.inputNode.isVoiceProcessingEnabled { try engine.inputNode.setVoiceProcessingEnabled(true) }
            return engine.inputNode.isVoiceProcessingEnabled
        }, inputClient: { engine.inputNode.outputFormat(forBus: 0) },
           outputHardware: { engine.outputNode.outputFormat(forBus: 0) },
           connectOutput: { format in
            let mixer = engine.mainMixerNode
            if let format { engine.connect(mixer, to: engine.outputNode, format: format) }
        })
    }
}
