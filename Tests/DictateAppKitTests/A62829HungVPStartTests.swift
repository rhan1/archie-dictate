import AVFoundation
import DictateCore
import Foundation
import Testing
@testable import DictateAppKit

@Suite(.serialized)
struct A62829HungVPStartTests {
    final class Fixture: @unchecked Sendable {
        let gate: DispatchSemaphore
        let entered = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let log: CaptureLeaseRecorderTests.Log
        let rig: V129InPlaceRouteApplyTests.Rig
        let recorder: AudioRecorder
        private let lock = NSLock()
        private var lines: [String] = []
        private var disposedValue = false
        var disposed: Bool { lock.withLock { disposedValue } }
        var notes: [String] { lock.withLock { lines } }
        func note(_ line: String) { lock.withLock { lines.append(line) } }

        init(bluetooth: Bool = false) {
            let rig = V129InPlaceRouteApplyTests.Rig()
            let log = CaptureLeaseRecorderTests.Log()
            let gate = DispatchSemaphore(value: 0)
            self.rig = rig; self.log = log; self.gate = gate
            rig.input = bluetooth ? .bluetooth : .builtin
            var route = rig.probe
            route.isRunningSomewhere = { _ in false }
            recorder = AudioRecorder(builtin: { CaptureLeaseRecorderTests.FakeBuiltin("builtin", log) },
                backend: .engine, broker: CaptureLeaseBroker(), route: route)
            recorder.kind = .conversation
            recorder.offlineConversationEngine = OfflineConversationEngine(native: {
                var native = rig.engine.native
                native.isRunning = { _ = gate.wait(timeout: .now() + 5); return false }
                return native
            }, rebuild: { try rig.rebuild() }, make: { _ in CaptureInputUnit(start: {}, dispose: {}) })
        }

        func make(_ mode: CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit {
            CaptureInputUnit(start: {
                if mode == .vpio {
                    self.entered.signal()
                    _ = self.gate.wait(timeout: .now() + 5)
                }
            }, dispose: { self.lock.withLock { self.disposedValue = true } })
        }

        func startOnEngineQueue() {
            DispatchQueue.global().async {
                _ = self.recorder.offlineConfigurationReattach(at: ProcessInfo.processInfo.systemUptime, completion: {
                    defer { self.finished.signal() }
                    let now = ProcessInfo.processInfo.systemUptime
                    try? self.recorder.offlineStartInput(at: now, now: { now - 2 }, bridge: true, make: self.make)
                })
            }
        }
    }

    @Test func vp_hang_still_logs_verdict() {
        let f = Fixture()
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); f.gate.signal(); AppController.setNoteSink(nil) }
        f.startOnEngineQueue()
        guard f.entered.wait(timeout: .now() + 2) == .success else { Issue.record("VP start did not enter"); return }
        let tick = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { f.recorder.offlineHealthTick(); tick.signal() }
        let returned = tick.wait(timeout: .now() + 1) == .success
        #expect(returned)
        #expect(f.notes.filter { $0.hasSuffix("voice_processing=unavailable reason=start_timeout") }.count == 1)
        if returned {
            let second = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { f.recorder.offlineHealthTick(); second.signal() }
            #expect(second.wait(timeout: .now() + 1) == .success)
            #expect(f.notes.filter { $0.hasSuffix("voice_processing=unavailable reason=start_timeout") }.count == 1)
        }
        _ = f.recorder.stop()
    }

    @Test func chord_close_releases_with_hung_vp() {
        let f = Fixture()
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); AppController.setNoteSink(nil) }
        f.startOnEngineQueue()
        guard f.entered.wait(timeout: .now() + 2) == .success else { Issue.record("VP start did not enter"); return }
        _ = f.recorder.stop()
        let done = DispatchSemaphore(value: 0)
        let result = ResultBox()
        Task { result.set(await f.recorder.awaitRelease()); done.signal() }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(result.value == .released)
        #expect(f.recorder.abandonedVoiceProcessingStart)
        #expect(f.notes.contains { $0.hasSuffix("vp_start_abandoned=1") })
        f.gate.signal()
        #expect(f.finished.wait(timeout: .now() + 2) == .success)
        #expect(f.disposed)
        #expect(f.recorder.stats.voiceProcessing != "on")
    }

    @Test func other_path_unchanged() throws {
        let f = Fixture(bluetooth: true)
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); AppController.setNoteSink(nil) }
        try f.recorder.offlineStartInput(at: ProcessInfo.processInfo.systemUptime, bridge: true, make: f.make)
        _ = f.recorder.stop()
        let done = DispatchSemaphore(value: 0), result = ResultBox()
        Task { result.set(await f.recorder.awaitRelease()); done.signal() }
        #expect(done.wait(timeout: .now() + 3) == .success)
        #expect(result.value == .released)
        #expect(!f.recorder.abandonedVoiceProcessingStart)
        #expect(!f.notes.contains { $0.hasSuffix("vp_start_abandoned=1") })
    }

    final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: CaptureLease.State?
        var value: CaptureLease.State? { lock.withLock { stored } }
        func set(_ value: CaptureLease.State?) { lock.withLock { stored = value } }
    }
}
