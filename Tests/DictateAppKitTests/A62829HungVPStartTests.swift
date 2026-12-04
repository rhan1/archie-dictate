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
        private var startReturnedValue = false
        var startReturned: Bool { lock.withLock { startReturnedValue } }
        let gateStage: String
        var disposed: Bool { lock.withLock { disposedValue } }
        var notes: [String] { lock.withLock { lines } }
        func note(_ line: String) { lock.withLock { lines.append(line) } }

        init(bluetooth: Bool = false, gateStage: String = "start") {
            self.gateStage = gateStage
            let rig = V129InPlaceRouteApplyTests.Rig()
            let log = CaptureLeaseRecorderTests.Log()
            let gate = DispatchSemaphore(value: 0)
            self.rig = rig; self.log = log; self.gate = gate
            rig.input = bluetooth ? .bluetooth : .builtin
            var route = rig.probe
            route.isRunningSomewhere = { _ in false }
            // Production bridges the built-in during a VP start (bridge_src=builtin reason=vp_start): eligible built-in default input.
            if !bluetooth { route.eligibility = { (.builtin, true) } }
            recorder = AudioRecorder(builtin: { CheckedBuiltin(log) },
                backend: .engine, broker: CaptureLeaseBroker(), route: route)
            recorder.kind = .conversation
            recorder.offlineConversationEngine = OfflineConversationEngine(native: {
                var native = rig.engine.native
                native.isRunning = { _ = gate.wait(timeout: .now() + 5); return false }
                return native
            }, rebuild: { try rig.rebuild() }, make: { _ in CaptureInputUnit(start: {}, dispose: {}) })
        }

        func park() {
            entered.signal()
            _ = gate.wait(timeout: .now() + 5)
        }

        func make(_ mode: CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit {
            if mode == .vpio, gateStage == "make" { park() }
            return CaptureInputUnit(start: {
                if mode == .vpio {
                    if self.gateStage == "start" { self.park() }
                    self.lock.withLock { self.startReturnedValue = true }
                }
            }, dispose: { self.lock.withLock { self.disposedValue = true } }, configure: { _ in
                if mode == .vpio, self.gateStage == "configure" { self.park() }
            })
        }

        func startOnEngineQueue(backdate: TimeInterval = 2) {
            DispatchQueue.global().async {
                _ = self.recorder.offlineConfigurationReattach(at: ProcessInfo.processInfo.systemUptime, completion: {
                    defer { self.finished.signal() }
                    let now = ProcessInfo.processInfo.systemUptime
                    try? self.recorder.offlineStartInput(at: now, now: { now - backdate }, bridge: true, make: self.make)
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

    @Test(arguments: [false, true])
    func chord_close_releases_with_hung_vp(stopBeforeBound: Bool) {
        let f = Fixture()
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); f.gate.signal(); AppController.setNoteSink(nil) }
        f.startOnEngineQueue(backdate: stopBeforeBound ? 0 : 2)
        guard f.entered.wait(timeout: .now() + 2) == .success else { Issue.record("VP start did not enter"); return }
        let stopped = ProcessInfo.processInfo.systemUptime
        // The overdue sub-case clears the verdict deadline before stop: the retained start deadline must survive.
        if !stopBeforeBound {
            let tick = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { f.recorder.offlineHealthTick(); tick.signal() }
            #expect(tick.wait(timeout: .now() + 1) == .success)
        }
        _ = f.recorder.stop()
        let done = DispatchSemaphore(value: 0)
        let result = ResultBox()
        Task { result.set(await f.recorder.awaitRelease()); done.signal() }
        if stopBeforeBound { #expect(done.wait(timeout: .now() + 0.1) == .timedOut) }
        #expect(done.wait(timeout: .now() + 2.5) == .success)
        #expect(ProcessInfo.processInfo.systemUptime - stopped < 3)
        #expect(result.value == .released)
        #expect(!f.startReturned && !f.disposed) // Still genuinely hung when release is acknowledged.
        #expect(f.recorder.abandonedVoiceProcessingStart)
        #expect(f.notes.filter { $0.hasSuffix("vp_start_abandoned=1") }.count == 1)
        f.gate.signal()
        #expect(f.finished.wait(timeout: .now() + 2) == .success)
        #expect(f.disposed)
        #expect(f.recorder.stats.voiceProcessing != "on")
    }

    @Test func normal_start_stop_waits_for_start() {
        let f = Fixture()
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); f.gate.signal(); AppController.setNoteSink(nil) }
        f.startOnEngineQueue(backdate: 0)
        guard f.entered.wait(timeout: .now() + 2) == .success else { Issue.record("VP start did not enter"); return }
        _ = f.recorder.stop()
        let done = DispatchSemaphore(value: 0), result = ResultBox()
        Task {
            result.set(await f.recorder.awaitRelease())
            f.note("release startReturned=\(f.startReturned) disposed=\(f.disposed)")
            done.signal()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { f.gate.signal() }
        #expect(done.wait(timeout: .now() + 0.1) == .timedOut)
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(result.value == .released)
        #expect(f.notes.contains("release startReturned=true disposed=true"))
        #expect(!f.recorder.abandonedVoiceProcessingStart)
        #expect(!f.notes.contains { $0.hasSuffix("vp_start_abandoned=1") })
        // Let the single scheduled deadline check run too; a completed start must stay un-abandoned.
        let checked = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) { checked.signal() }
        #expect(checked.wait(timeout: .now() + 1.5) == .success)
        #expect(!f.recorder.abandonedVoiceProcessingStart)
        #expect(!f.notes.contains { $0.hasSuffix("vp_start_abandoned=1") })
    }

    @Test(arguments: ["start", "make", "configure"])
    func in_flight_health_keeps_builtin_checks(stage: String) {
        let f = Fixture(gateStage: stage)
        AppController.setNoteSink { f.note($0) }
        defer { f.gate.signal(); f.gate.signal(); AppController.setNoteSink(nil) }
        f.startOnEngineQueue()
        guard f.entered.wait(timeout: .now() + 2) == .success else { Issue.record("VP attempt did not enter"); return }
        let before = f.log.all.filter { $0 == "builtin.check" }.count
        #expect(before > 0) // Positive control: this fake's device read-back is active.
        let tick = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { f.recorder.offlineHealthTick(); tick.signal() }
        #expect(tick.wait(timeout: .now() + 1) == .success)
        #expect(f.log.all.filter { $0 == "builtin.check" }.count == before + 1)
        #expect(f.notes.filter { $0.hasSuffix("voice_processing=unavailable reason=start_timeout") }.count == 1)
        _ = f.recorder.stop()
        let done = DispatchSemaphore(value: 0), result = ResultBox()
        Task { result.set(await f.recorder.awaitRelease()); done.signal() }
        #expect(done.wait(timeout: .now() + 1) == .success)
        #expect(result.value == .released && f.recorder.abandonedVoiceProcessingStart)
        f.gate.signal()
        #expect(f.finished.wait(timeout: .now() + 1) == .success)
        #expect(f.disposed)
        #expect(f.startReturned == (stage == "start")) // Stopped make/configure never enters native start.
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

    final class CheckedBuiltin: BuiltinCapture, @unchecked Sendable {
        let base: CaptureLeaseRecorderTests.FakeBuiltin
        let log: CaptureLeaseRecorderTests.Log
        init(_ log: CaptureLeaseRecorderTests.Log) {
            self.log = log; base = CaptureLeaseRecorderTests.FakeBuiltin("builtin", log)
        }
        var onFrames: (([Float], TimeInterval, CaptureEpoch) -> Void)? {
            get { base.onFrames }
            set { base.onFrames = newValue }
        }
        var onDeviceLost: ((CaptureEpoch) -> Void)? {
            get { base.onDeviceLost }
            set { base.onDeviceLost = newValue }
        }
        func start(epoch: CaptureEpoch) throws { try base.start(epoch: epoch) }
        func stop() { base.stop() }
        func stop(epoch: CaptureEpoch) { base.stop(epoch: epoch) }
        var isDelivering: Bool { base.isDelivering }
        var started: Bool { base.started }
        var currentDeviceID: UInt32? { log.append("builtin.check"); return base.currentDeviceID }
        var expectedDeviceID: UInt32? { base.expectedDeviceID }
        var lastBufferTime: TimeInterval? { base.lastBufferTime }
        var backend: String { base.backend }
    }

    final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: CaptureLease.State?
        var value: CaptureLease.State? { lock.withLock { stored } }
        func set(_ value: CaptureLease.State?) { lock.withLock { stored = value } }
    }
}
