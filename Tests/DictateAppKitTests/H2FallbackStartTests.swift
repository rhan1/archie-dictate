import AVFoundation
import CoreAudio
import DictateCore
import Foundation
import Testing
@testable import DictateAppKit

@Suite(.serialized)
struct H2FallbackStartTests {
    /// Native operations are closures: no engine, device lookup, real sleep or home-path IO.
    final class Fixture {
        let recorder: AudioRecorder
        var now: TimeInterval = 0
        var selects = 0
        var starts = 0
        var frames = 0
        var waits: [TimeInterval] = []
        var events: [String] = []
        var notes: [String] = []

        init(input: CaptureBridge.DefaultInput = .builtin, kind: CaptureKind = .conversation) {
            let log = CaptureLeaseRecorderTests.Log()
            recorder = AudioRecorder(
                builtin: { CaptureLeaseRecorderTests.FakeBuiltin("builtin", log) },
                broker: CaptureLeaseBroker(),
                route: CaptureRouteProbe(
                    eligibility: { (input, true) },
                    defaultInput: { 81 },
                    uid: { _ in "fixture" },
                    defaultInputName: { "fixture" },
                    outputIsBluetooth: { false }
                )
            )
            recorder.kind = kind
        }
        func make(_ mode: CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit {
            events.append("make_\(mode.rawValue)")
            return CaptureInputUnit(start: {
                self.recorder.offlineInputStarted {
                    self.events.append("start_\(mode.rawValue)")
                    self.starts += 1
                }
            }, dispose: {})
        }
        func start() throws {
            try recorder.offlineStartInput(at: now, now: { self.now }, note: { self.notes.append($0) }, make: make)
        }
        func deliver() {
            now += 0.1
            frames += recorder.offlineInputFrames([Float](repeating: 0.05, count: 2_400), at: now).count
        }
        func finish() -> [Float] { recorder.stop() }
    }

    @Test func validHardwareMismatchDoesNotBecomeTransientAndOrdinaryPlanIsUnchanged() throws {
        let hardware = TapFormatPlan.Format(sampleRate: 48_000, channels: 1)
        let output = TapFormatPlan.Format(sampleRate: 44_100, channels: 2)
        let mismatch = TapFormatPlan.Mismatch(hardware: hardware, output: output)
        var waits = 0, rebuilds = 0, selects = 0
        let selector = CaptureBuiltInSelector(defaultIsBuiltIn: { false }, sleep: { _ in waits += 1 })
        var caught: Error?
        do {
            try selector.startFallback(hardwareFormatValid: { true }, select: { selects += 1 },
                rebuild: { rebuilds += 1 }, start: { throw mismatch }, note: { _ in })
        } catch { caught = error }
        try #require(caught as? TapFormatPlan.Mismatch == mismatch)
        try #require(selects == 1 && rebuilds == 0 && waits == 0)
        try #require(!CaptureBuiltInSelector.isFormatNotReady(mismatch))

        var reads = 0
        caught = nil
        do {
            _ = try TapFormatPlan.run(device: .builtIn, formats: {
                reads += 1
                return (.init(sampleRate: 0, channels: 0), output)
            }, align: { Issue.record("Invalid format must not align") }, rebuild: { rebuilds += 1 })
        } catch { caught = error }
        try #require(caught.map(CaptureBuiltInSelector.isFormatNotReady) == true)
        try #require(reads == 2 && rebuilds == 1 && waits == 0)
        let ready = try TapFormatPlan.run(device: .builtIn, formats: { (hardware, hardware) },
            align: { Issue.record("Ready format must not align") }, rebuild: { Issue.record("Ready format must not rebuild") })
        try #require(ready == .ready(aligned: false, rebuilt: false))
    }

    @Test func bluetoothRouteUnchanged() throws {
        let f = Fixture(input: .bluetooth)
        try f.start()
        f.deliver()
        let captured = f.finish()
        try #require(f.selects == 0 && f.waits.isEmpty && f.starts == 1)
        try #require(f.recorder.stats.voiceProcessing == "off" && captured.count == 2_400)
        try #require(f.recorder.stats.builtinFramesAfterFallback == 0)
        try #require(f.events == ["make_halout", "start_halout"])
        print("H2 CONTROL bluetooth_route unchanged=1")
    }

    @Test func dictationUnchanged() throws {
        let f = Fixture(kind: .dictation)
        try f.start()
        f.deliver()
        let captured = f.finish()
        try #require(f.selects == 0 && f.waits.isEmpty && f.starts == 1)
        try #require(f.recorder.stats.voiceProcessing == "off" && captured.count == 2_400)
        try #require(f.recorder.stats.builtinFramesAfterFallback == 0)
        try #require(f.events == ["make_halout", "start_halout"])
        print("H2 CONTROL dictation unchanged=1")
    }

    @Test func hostPreferenceOffNeverRequestsVPAndDelivers() throws {
        let f = Fixture(kind: .dictation)
        try f.start()
        f.deliver()
        let captured = f.finish()
        try #require(f.events == ["make_halout", "start_halout"] && f.recorder.stats.voiceProcessing == "off")
        try #require(captured.count == 2_400 && f.selects == 0 && f.waits.isEmpty)
        print("H2 CONTROL pref=off vp_requested=0 frames>0")
    }

    @Test func everyHALStatusRetriesButOtherErrorsDoNot() throws {
        let statuses: [OSStatus] = [kAudioHardwareNotRunningError, kAudioHardwareUnspecifiedError,
            kAudioHardwareUnknownPropertyError, kAudioHardwareBadPropertySizeError,
            kAudioHardwareIllegalOperationError, kAudioHardwareBadObjectError, kAudioHardwareBadDeviceError,
            kAudioHardwareBadStreamError, kAudioHardwareUnsupportedOperationError, kAudioHardwareNotReadyError]
        for status in statuses {
            var selects = 0
            var waits: [TimeInterval] = []
            let selector = CaptureBuiltInSelector(defaultIsBuiltIn: { false }, sleep: { waits.append($0) })
            try selector.run(select: {
                selects += 1
                if selects == 1 { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
            }, note: { _ in })
            try #require(selects == 2 && waits == [0.15])
        }
        for (domain, code) in [(NSOSStatusErrorDomain, -50), ("Other", 560227702)] {
            var calls = 0, waits = 0
            let selector = CaptureBuiltInSelector(defaultIsBuiltIn: { false }, sleep: { _ in waits += 1 })
            var caught = false
            do {
                try selector.run(select: { calls += 1; throw NSError(domain: domain, code: code) }, note: { _ in })
            } catch { caught = true }
            try #require(caught && calls == 1 && waits == 0)
        }
    }

    @Test func rebuildSelectionSharesTheSameTenAttemptBudget() throws {
        let budget = CaptureBuiltInSelector.Budget()
        var calls = 0, waits = 0
        let selector = CaptureBuiltInSelector(defaultIsBuiltIn: { false }, sleep: { _ in waits += 1 })
        try selector.run(budget: budget, select: { calls += 1 }, note: { _ in })
        var caught = false
        do {
            try selector.run(budget: budget, select: {
                calls += 1; throw NSError(domain: NSOSStatusErrorDomain, code: 560947818)
            }, note: { _ in })
        } catch { caught = true }
        try #require(caught && calls == 10 && waits == 8 && budget.attempts == 10)
    }
}
