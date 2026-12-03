import AVFoundation
import DictateCore
import Foundation
import Testing
@testable import DictateAppKit

@Suite(.serialized)
struct A62825VPGuardTests {
    @Test func vp_not_refused_by_channel_count() throws {
        var events: [String] = [], notes: [String] = []
        let state = try CaptureVoiceProcessing.start(requested: true, builtin: true, bluetooth: false, make: { mode in
            events.append("make_\(mode.rawValue)")
            return CaptureInputUnit(start: { events.append("start_\(mode.rawValue)") },
                dispose: { events.append("dispose") },
                configure: { _ in events.append("configure_\(mode.rawValue)") },
                hardwareChannels: { 9 })
        }, note: { notes.append($0) })
        #expect(state == .on)
        #expect(events == ["make_vpio", "configure_vpio", "start_vpio"])
        #expect(notes == ["voice_processing=on"])
        print("P \(state == .on ? "GREEN" : "RED") vp_not_refused_by_channel_count state=\(state.rawValue) notes=\(notes)")
    }

    @Test func no_buffers_still_falls_back() throws {
        let f = H1VoiceProcessingFallbackTests.RecorderFixture(channels: 9)
        defer { f.lifecycle.end(.cancel) }
        #expect(f.lifecycle.beginRecording(at: 0))
        try f.tick(to: 0.999)
        #expect(f.recorder.stats.voiceProcessing == "on" && f.failure == nil)
        try f.tick(to: 1.0)
        #expect(f.recorder.stats.voiceProcessing == "fallback" && f.failure == nil)
        #expect(f.events == ["make_vpio", "configure_vpio", "start_vpio", "make_halout", "dispose_vpio", "start_halout"])
        try f.tick(to: 1.1, deliver: true)
        #expect(f.kept > 0 && f.failure == nil)
        let ok = f.events.contains("start_vpio") && f.recorder.stats.voiceProcessing == "fallback" && f.kept > 0 && f.failure == nil
        print("P \(ok ? "GREEN" : "RED") no_buffers_still_falls_back=\(ok ? 1 : 0) vp=\(f.recorder.stats.voiceProcessing)")
    }

    @Test func late_vp_success_adopted() throws {
        let f = A62822VoiceProcessingStartTests.Fixture()
        f.vpStart = {
            // 0 .. 1.125 s: past startBound (1.0 s) while the built-in bridge carries.
            for i in 0..<9 { try f.deliver(.builtin, at: f.t0 + Double(i) * A62822VoiceProcessingStartTests.buffer) }
        }
        try f.start()
        #expect(f.unavailableLines == ["voice_processing=unavailable reason=start_timeout"])
        #expect(f.recorder.stats.voiceProcessing == "on")
        #expect(f.notes.contains("voice_processing=on"))
        #expect(f.events == ["make_vpio", "configure_vpio", "start_vpio"])
        // Hand over cleanly once from built-in to VP, with no duplicate or missing frames, and stay on past +1.0 s.
        for i in 9..<20 {
            try f.deliver(.builtin, at: f.t0 + Double(i) * A62822VoiceProcessingStartTests.buffer)
            try f.deliver(.headset, at: f.t0 + Double(i) * A62822VoiceProcessingStartTests.buffer)
        }
        #expect(f.recorder.stats.voiceProcessing == "on")
        #expect(f.kept == 20 * A62822VoiceProcessingStartTests.frames)
        let adoptedVP = f.recorder.stats.voiceProcessing
        _ = f.recorder.stop()
        let runs = f.recorder.stats.carrier.components(separatedBy: ",")
        #expect(runs.count == 2 && runs[0].hasPrefix("builtin:0-") && runs[1].hasPrefix("default_input:"))

        // Cancellation while VP start is in flight: late return is disposed, never adopted or logged.
        let c = A62822VoiceProcessingStartTests.Fixture()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var error: Error? }
        let box = Box()
        c.vpStart = { entered.signal(); _ = release.wait(timeout: .now() + 5) }
        DispatchQueue.global().async {
            do { try c.start() } catch { box.error = error }
            done.signal()
        }
        #expect(entered.wait(timeout: .now() + 5) == .success)
        _ = c.recorder.stop()
        release.signal()
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(box.error is CancellationError)
        #expect(c.events == ["make_vpio", "configure_vpio", "start_vpio", "dispose_vpio"])
        #expect(!c.notes.contains("voice_processing=on"))
        let ok = adoptedVP == "on" && box.error is CancellationError
        print("P \(ok ? "GREEN" : "RED") late_vp_success_adopted=\(ok ? 1 : 0) vp_after_bound=\(adoptedVP)")
    }

    @Test func other_path_unchanged() throws {
        struct Row: Equatable { var events: [String]; var notes: [String]; var bridge: String; var vp: String; var outputReads: Int }
        func run(_ f: A62822VoiceProcessingStartTests.Fixture) throws -> Row {
            try f.start()
            try f.deliver(.headset, at: f.t0)
            _ = f.recorder.stop()
            return Row(events: f.events, notes: f.notes,
                       bridge: "\(f.recorder.stats.bridgeSource)/\(f.recorder.stats.bridgeReason ?? "-")",
                       vp: f.recorder.stats.voiceProcessing, outputReads: f.outputQueries)
        }
        let plain = ["make_halout", "start_halout"]
        let bt = try run(A62822VoiceProcessingStartTests.Fixture(input: .bluetooth, outputBluetooth: true))
        let btOut = try run(A62822VoiceProcessingStartTests.Fixture(input: .builtin, outputBluetooth: true))
        let dictation = try run(A62822VoiceProcessingStartTests.Fixture(kind: .dictation))
        let vpOff = try run(A62822VoiceProcessingStartTests.Fixture(voiceProcessing: false))
        #expect(bt.events == plain && bt.notes == ["voice_processing=unavailable reason=bluetooth_route"]
                && bt.vp == "unavailable" && bt.bridge.hasPrefix("builtin"))
        #expect(btOut == Row(events: plain, notes: ["voice_processing=unavailable reason=bluetooth_route"],
                             bridge: "none/default_builtin", vp: "unavailable", outputReads: btOut.outputReads))
        #expect(dictation == Row(events: plain, notes: [], bridge: "none/default_builtin", vp: "off", outputReads: 0))
        #expect(vpOff == Row(events: plain, notes: [], bridge: "none/default_builtin", vp: "off", outputReads: 0))
        let ok = bt.events == plain && btOut.events == plain && dictation.events == plain && vpOff.events == plain && dictation.vp == "off" && vpOff.vp == "off"
        print("P \(ok ? "GREEN" : "RED") other_path_unchanged=\(ok ? 1 : 0)")
    }
}
