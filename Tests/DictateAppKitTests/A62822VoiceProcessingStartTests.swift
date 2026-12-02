import AVFoundation
import DictateCore
import Foundation
import Testing
@testable import DictateAppKit

/// archie-62822 (DictateKit 1.29.21). Item 1: a refused/hung voice-processing start costs no listening time on the
/// Mac mic (the built-in bridge carries; the engine's first buffer takes over at the continuity point; one bounded
/// `voice_processing=unavailable`). Item 2: one client format on both sides of the VPIO unit.
/// Fakes only: no AVAudioEngine, no device, no real sleep. Times are exact binary fractions (integer t0, 125 ms
/// buffers = 3 000 frames at 24 kHz), so every frame count below is exact.
@Suite(.serialized)
struct A62822VoiceProcessingStartTests {
    static let buffer: TimeInterval = 0.125
    static let frames = 3_000

    final class Fixture: @unchecked Sendable {
        let t0 = floor(ProcessInfo.processInfo.systemUptime)
        let recorder: AudioRecorder
        let builtinLog = CaptureLeaseRecorderTests.Log()
        private let lock = NSLock()
        private var _notes: [String] = []
        private var _events: [String] = []
        var now: TimeInterval = 0
        var kept = 0
        var firstKeptEnd: TimeInterval?
        var outputQueries = 0
        /// What the fake VP unit's start does (runs inside the policy, i.e. while the start path is blocked).
        var vpStart: () throws -> Void = {}
        var notes: [String] { lock.withLock { _notes } }
        var events: [String] { lock.withLock { _events } }
        func note(_ line: String) { lock.withLock { _notes.append(line) } }
        func event(_ line: String) { lock.withLock { _events.append(line) } }

        init(input: CaptureBridge.DefaultInput = .builtin, outputBluetooth: Bool? = false,
             kind: CaptureKind = .conversation, voiceProcessing: Bool = true) {
            let log = builtinLog
            final class Box: @unchecked Sendable { weak var fixture: Fixture? }
            let box = Box()
            recorder = AudioRecorder(builtin: { CaptureLeaseRecorderTests.FakeBuiltin("builtin", log) },
                broker: CaptureLeaseBroker(), route: CaptureRouteProbe(eligibility: { (input, true) },
                    defaultInput: { 81 }, uid: { _ in "fixture" }, defaultInputName: { "fixture" },
                    outputIsBluetooth: { box.fixture?.outputQueries += 1; return outputBluetooth }))
            recorder.kind = kind
            recorder.conversationVoiceProcessingEnabled = voiceProcessing
            box.fixture = self
            now = t0
        }

        func make(_ mode: CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit {
            event("make_\(mode.rawValue)")
            return CaptureInputUnit(start: {
                self.event("start_\(mode.rawValue)")
                if mode == .vpio { try self.vpStart() }
            }, dispose: { self.event("dispose_\(mode.rawValue)") },
               configure: { _ in self.event("configure_vpio") }, hardwareChannels: { 1 })
        }

        func start() throws {
            try recorder.offlineStartInput(at: t0, now: { self.now }, note: { self.note($0) }, bridge: true, make: make)
        }

        /// One buffer [start, start + length) arriving at its end; the health clock ticks at that arrival.
        func deliver(_ source: CaptureBridge.Source, at start: TimeInterval, frames: Int = A62822VoiceProcessingStartTests.frames) throws {
            let end = start + Double(frames) / 24_000
            now = max(now, end)
            let fed = recorder.offlineInputFrames([Float](repeating: source == .builtin ? 0.05 : 0.07, count: frames),
                                                  at: start, source: source).count
            kept += fed
            if fed > 0, firstKeptEnd == nil { firstKeptEnd = end }
            try tick()
        }

        func tick() throws {
            let out = try recorder.offlineInputHealthTick(at: now, make: make)
            out.notes.forEach(note)
        }

        func ms(_ t: TimeInterval?) -> Int { t.map { Int((($0 - t0) * 1000).rounded()) } ?? -1 }
        var unavailableLines: [String] { notes.filter { $0.hasPrefix("voice_processing=unavailable") } }
    }

    /// The fake VP unit refuses after 3 s (12-02: 2.7 s creation + -10875). RED on the base (mutation M1:
    /// configureBridge's `voiceProcessing` forced false = 1.29.20's `default_builtin` skip): first kept ≥ 3000 ms.
    @Test func refused_vp_start_costs_no_capture() throws {
        let f = Fixture()
        f.vpStart = {
            for i in 0..<24 { try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer) }   // 0 … 3.0 s
            throw CaptureVoiceProcessing.Refusal(reason: "start_refused", code: -10875)
        }
        try f.start()
        for i in 24..<32 {                                    // 3.0 … 4.0 s: plain engine beside the built-in
            try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer)
            try f.deliver(.headset, at: f.t0 + Double(i) * Self.buffer)
        }
        let expected = 32 * Self.frames
        let firstMs = f.ms(f.firstKeptEnd)
        let green = firstMs <= 250 && f.kept == expected
        print("P \(green ? "GREEN" : "RED") refused_vp_start_costs_no_capture first_kept_ms=\(firstMs) frames=\(f.kept) expected=\(expected)"
              + " unavailable_lines=\(f.unavailableLines.count) vp=\(f.recorder.stats.voiceProcessing)")
        print("P NOTE refused_vp_start notes=\(f.notes.filter { $0.hasPrefix("voice_processing") }) events=\(f.events)")
        #expect(firstMs <= 250)
        #expect(f.kept == expected)
        #expect(f.unavailableLines == ["voice_processing=unavailable reason=start_timeout"])
        #expect(f.notes.contains("voice_processing_abandoned reason=start_refused err=-10875"))
        #expect(f.recorder.stats.voiceProcessing == "unavailable")
        #expect(f.events == ["make_vpio", "configure_vpio", "start_vpio", "dispose_vpio", "make_halout", "start_halout"])
        _ = f.recorder.stop()
    }

    /// 12-01's shape: the refusal comes back inside the bound (750 ms): it is THE one line, with Apple's code.
    @Test func refusal_inside_bound_reports_its_code_once() throws {
        let f = Fixture()
        f.vpStart = {
            for i in 0..<6 { try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer) }    // 0 … 0.75 s
            throw CaptureVoiceProcessing.Refusal(reason: "start_refused", code: -10875)
        }
        try f.start()
        for i in 6..<16 {
            try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer)
            try f.deliver(.headset, at: f.t0 + Double(i) * Self.buffer)
        }
        print("P GREEN refusal_inside_bound_one_line=1 line=\"\(f.unavailableLines.first ?? "-")\" frames=\(f.kept) expected=\(16 * Self.frames)")
        #expect(f.unavailableLines == ["voice_processing=unavailable reason=start_refused err=-10875"])
        #expect(f.kept == 16 * Self.frames && f.ms(f.firstKeptEnd) <= 250)
        _ = f.recorder.stop()
    }

    /// The fake VP start never returns (until the test releases it at 3 s, as a late success): the built-in carries,
    /// one unavailable line at the bound, and the late result is disposed — never adopted, never retried.
    @Test func hung_vp_start_bounded() throws {
        let f = Fixture()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        f.vpStart = { entered.signal(); _ = release.wait(timeout: .now() + 10) }
        final class Failure: @unchecked Sendable { var error: Error? }
        let failure = Failure()
        DispatchQueue.global().async {
            do { try f.start() } catch { failure.error = error }
            done.signal()
        }
        #expect(entered.wait(timeout: .now() + 5) == .success)
        var timeoutAtMs = -1
        for i in 0..<24 {
            try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer)
            if timeoutAtMs < 0, !f.unavailableLines.isEmpty { timeoutAtMs = f.ms(f.now) }
        }
        let carried = f.kept, stateWhileHung = f.recorder.stats.voiceProcessing
        release.signal()                                       // the hung start returns "success" at 3 s
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(failure.error == nil)
        for i in 24..<32 {
            try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer)
            try f.deliver(.headset, at: f.t0 + Double(i) * Self.buffer)
        }
        let bounded = timeoutAtMs >= 1000 && timeoutAtMs <= Int(CaptureVoiceProcessing.startBound * 1000) + 125
        let ok = bounded && carried == 24 * Self.frames && f.unavailableLines == ["voice_processing=unavailable reason=start_timeout"]
            && f.recorder.stats.voiceProcessing == "unavailable" && !f.notes.contains("voice_processing=on")
            && f.events == ["make_vpio", "configure_vpio", "start_vpio", "dispose_vpio", "make_halout", "start_halout"]
            && f.kept == 32 * Self.frames
        print("P \(ok ? "GREEN" : "RED") hung_vp_start_bounded=\(ok ? 1 : 0) bound_ms=\(Int(CaptureVoiceProcessing.startBound * 1000))"
              + " unavailable_at_ms=\(timeoutAtMs) line=\"\(f.unavailableLines.first ?? "-")\" state_while_hung=\(stateWhileHung)"
              + " carried_frames=\(carried) late=\"\(f.notes.first { $0.hasPrefix("voice_processing_abandoned") } ?? "-")\""
              + " frames=\(f.kept) expected=\(32 * Self.frames)")
        #expect(ok)
        // Never retried in the same conversation: a later start of this capture's input goes plain at once.
        try f.recorder.startCaptureInput(now: { f.now }, note: { f.note($0) }, make: f.make)
        #expect(f.events.suffix(2) == ["make_halout", "start_halout"] && f.unavailableLines.count == 1)
        print("P GREEN vp_never_retried_after_refusal=1 events_tail=\(Array(f.events.suffix(2)))")
        _ = f.recorder.stop()
    }

    /// VP comes up at 0.5 s; its first buffer starts 31.25 ms after the built-in's last fed frame (between two built-in
    /// arrivals). Gap = exactly that (≤ one buffer), no duplicated frame, state `on`.
    @Test func vp_start_ok_handover_gapless() throws {
        let f = Fixture()
        f.vpStart = { for i in 0..<4 { try f.deliver(.builtin, at: f.t0 + Double(i) * Self.buffer) } }   // up at 0.5 s
        try f.start()
        // Arrival order after 0.5 s: VP [0.53125, 0.59375) arrives at 0.59375, before built-in [0.5, 0.625) at 0.625.
        let vpFrames = 1_500, vpLength = Double(1_500) / 24_000, vpStart = f.t0 + 0.53125
        var vp = 0, builtin = 4
        while vp < 16 {
            let vpEnd = vpStart + Double(vp + 1) * vpLength, builtinEnd = f.t0 + Double(builtin + 1) * Self.buffer
            if vpEnd <= builtinEnd { try f.deliver(.headset, at: vpStart + Double(vp) * vpLength, frames: vpFrames); vp += 1 }
            else { try f.deliver(.builtin, at: f.t0 + Double(builtin) * Self.buffer); builtin += 1 }
        }
        let end = vpStart + 16 * vpLength
        let span = Int(((end - f.t0) * 24_000).rounded()), gap = Int((0.03125 * 24_000).rounded())
        let ok = f.kept == span - gap && f.recorder.stats.voiceProcessing == "on" && f.unavailableLines.isEmpty
        print("P \(ok ? "GREEN" : "RED") vp_start_ok_handover_gapless=\(ok ? 1 : 0) gap_ms=\(Int(0.03125 * 1000)) buffer_ms=\(Int(Self.buffer * 1000))"
              + " frames=\(f.kept) expected=\(span - gap) duplicated=\(max(0, f.kept - (span - gap))) state=\(f.recorder.stats.voiceProcessing)"
              + " first_kept_ms=\(f.ms(f.firstKeptEnd))")
        #expect(ok)
        #expect(gap <= Self.frames)
        _ = f.recorder.stop()
    }

    /// Headset/Bluetooth/dictation/VP-off fixtures: the unit calls, the built-in bridge decision and every literal are
    /// the base's (run under mutation M1 too: identical output).
    @Test func other_path_unchanged() throws {
        struct Row: Equatable { var events: [String]; var notes: [String]; var builtin: [String]; var bridge: String; var vp: String }
        func run(_ name: String, _ f: Fixture) throws -> Row {
            try f.start()
            try f.deliver(.headset, at: f.t0)
            let row = Row(events: f.events, notes: f.notes, builtin: f.builtinLog.all.filter { $0.hasSuffix(".start") },
                          bridge: "\(f.recorder.stats.bridgeSource)/\(f.recorder.stats.bridgeReason ?? "-")",
                          vp: f.recorder.stats.voiceProcessing)
            _ = f.recorder.stop()
            let after = Row(events: row.events, notes: row.notes, builtin: row.builtin,
                            bridge: "\(f.recorder.stats.bridgeSource)/\(f.recorder.stats.bridgeReason ?? "-")", vp: row.vp)
            print("P NOTE other_path \(name) events=\(after.events) notes=\(after.notes) builtin_starts=\(after.builtin.count)"
                  + " bridge=\(after.bridge) vp=\(after.vp) output_route_reads=\(f.outputQueries)")
            return after
        }
        let bt = try run("bluetooth_headset", Fixture(input: .bluetooth, outputBluetooth: true))
        let btOut = try run("builtin_mic_bluetooth_output", Fixture(input: .builtin, outputBluetooth: true))
        let dictation = try run("dictation_builtin", Fixture(kind: .dictation))
        let off = try run("conversation_vp_off", Fixture(voiceProcessing: false))
        let plain = ["make_halout", "start_halout"]
        #expect(bt == Row(events: plain, notes: ["voice_processing=unavailable reason=bluetooth_route"],
                          builtin: ["builtin.start"], bridge: bt.bridge, vp: "unavailable"))
        #expect(bt.bridge.hasPrefix("builtin"))
        #expect(btOut == Row(events: plain, notes: ["voice_processing=unavailable reason=bluetooth_route"],
                             builtin: [], bridge: "none/default_builtin", vp: "unavailable"))
        #expect(dictation == Row(events: plain, notes: [], builtin: [], bridge: "none/default_builtin", vp: "off"))
        #expect(off == Row(events: plain, notes: [], builtin: [], bridge: "none/default_builtin", vp: "off"))
        print("P GREEN other_path_unchanged=1 rows=4")
    }

    // MARK: Item 2 — Apple's refusal modelled on a fake unit

    /// Apple's AUVPAggregate initialize: the input side's client format (the tap, else the unit's own 48 kHz/9 ch) and
    /// the output side's (mainMixer → output, else the output hardware's 48 kHz/6 ch on 12-02) must match, else -10875.
    final class FakeVPIO {
        var enabled = false
        var inputClient = FakeVPIO.discrete(48_000, 9)
        let outputHardware = FakeVPIO.discrete(48_000, 6)
        var outputClient: AVAudioFormat?
        var connections = 0
        lazy var io = VoiceProcessingIO(enable: { self.enabled = true; return true },
            inputClient: { self.inputClient }, outputHardware: { self.outputHardware },
            connectOutput: { self.connections += 1; self.outputClient = $0 ?? self.outputHardware })
        func initialize(tap: AVAudioFormat?) -> Int {
            let input = tap ?? inputClient, output = outputClient ?? outputHardware
            return enabled && input.sampleRate == output.sampleRate && input.channelCount == output.channelCount ? 0 : -10875
        }
        /// A deinterleaved Float32 format of `channels` discrete channels (the aggregate's 9 ch / the speakers' 6 ch).
        static func discrete(_ rate: Double, _ channels: UInt32) -> AVAudioFormat {
            AVAudioFormat(standardFormatWithSampleRate: rate,
                          channelLayout: AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels)!)
        }
        static func show(_ f: AVAudioFormat?) -> String { f.map { "\(Int($0.sampleRate))/\($0.channelCount)" } ?? "nil" }
    }

    @Test func vp_graph_client_formats_match() throws {
        let base = FakeVPIO(), fixed = FakeVPIO()
        let baseTap = try VoiceProcessingGraph.base.build(on: base.io)
        let fixedTap = try VoiceProcessingGraph.fixed.build(on: fixed.io)
        let red = base.initialize(tap: baseTap), green = fixed.initialize(tap: fixedTap)
        print("P RED vp_graph_client_formats_match graph=base err=\(red) in_fmt=\(FakeVPIO.show(baseTap ?? base.inputClient)) out_fmt=\(FakeVPIO.show(base.outputClient))")
        print("P GREEN vp_graph_client_formats_match graph=fixed err=\(green) in_fmt=\(FakeVPIO.show(fixedTap)) out_fmt=\(FakeVPIO.show(fixed.outputClient))")
        #expect(red == -10875 && green == 0)
        #expect(fixedTap?.channelCount == 1 && fixedTap?.sampleRate == 48_000)   // mono at the unit's rate, never 9 ch
        // The unit reports no usable client rate yet (12-02: hw=0Hz/0ch): the output hardware's rate, still mono.
        let cold = FakeVPIO()
        cold.inputClient = FakeVPIO.discrete(44_100, 9)
        let coldTap = try VoiceProcessingGraph.fixed.build(on: cold.io)
        #expect(cold.initialize(tap: coldTap) == 0 && coldTap?.sampleRate == 44_100)
    }

    /// The host's speech goes to the mixer of the engine `voiceProcessedOutputEngine()` returns: the SAME engine whose
    /// input node the graph enabled (the recorder builds on `requireEngine()`). On that unit, mixer → output now carries
    /// exactly the capture's client format, so her speech is the echo reference VPIO cancels.
    @Test func speech_reference_through_vp_unit() throws {
        let unit = FakeVPIO()
        let tap = try VoiceProcessingGraph.fixed.build(on: unit.io)
        let same = unit.outputClient.map { $0 == tap } ?? false
        print("P GREEN speech_reference_through_vp_unit=\(same && unit.connections == 1 && unit.initialize(tap: tap) == 0 ? 1 : 0)"
              + " out_fmt=\(FakeVPIO.show(unit.outputClient)) tap_fmt=\(FakeVPIO.show(tap)) connections=\(unit.connections)")
        #expect(same && unit.connections == 1 && unit.initialize(tap: tap) == 0)
        // Off (no VP running) the host gets no VP engine at all, so it never routes speech to a non-VP graph.
        let r = Fixture().recorder
        #expect(r.voiceProcessedOutputEngine() == nil)
    }
}
