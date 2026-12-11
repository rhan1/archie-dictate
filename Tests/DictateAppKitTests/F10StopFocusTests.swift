import AppKit
import Testing
import DictateCore
@testable import DictateAppKit

private final class F10Panel: EnginePanelDriving {
    var onCancel: (() -> Void)?
    var onFinish: (() -> Void)?
    var isOnScreen = false
    var frame = NSRect.zero
    func show(_ mode: PillPanel.Mode, held: Bool, status: String?) {}
    func hide() {}
    func push(level: Double) {}
}

private final class F10Recorder: EngineRecorder {
    var isRunning = false
    var onLevel: ((Double) -> Void)?
    var onPCMChunk: (([Int16]) -> Void)?
    var onFirstBuffer: (() -> Void)?
    var onCaptureFailure: ((CaptureFailure) -> Void)?
    var stats = AudioRecorder.CaptureStats()
    var ready = false
    var isAllocated = false
    var bridgeHasAudio = false
    func release() { isAllocated = false; isRunning = false }
    func start(device: MicChoice) throws { isAllocated = true; isRunning = true; onFirstBuffer?() }
    func startAsync(device: MicChoice) async throws { try start(device: device) }
    func rebuild() throws {}
    func rebuildAsync() async throws {}
    func resetCapture() { ready = true }
    func stop() -> [Float] {
        isRunning = false
        onPCMChunk?([Int16](repeating: 1000, count: 9600))
        return [Float](repeating: 0.1, count: 9600)
    }
}
private struct F10Apple: EngineAppleSession {
    func start() async throws {}
    func append(_ samples: [Int16]) {}
    func finish() async throws -> String { "A sample sentence for insertion." }
    func cancel() {}
}
private actor F10HTTP: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let text = "A sample sentence for insertion."
        let payload: [String: Any] = request.url!.path.contains("transcriptions") ? ["text": text] :
            ["choices": [["finish_reason": "stop", "message": ["content": text]]]]
        return (try JSONSerialization.data(withJSONObject: payload), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
private final class F10Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.withLock { lines.append(line) } }
    func contains(_ value: String) -> Bool { lock.withLock { lines.contains { $0.contains(value) } } }
}

@Suite("F10StopFocusTests", .serialized) @MainActor
struct F10StopFocusTests {
    let slack = InsertionTarget(pid: 101, bundleID: "com.tinyspeck.slackmacgap")
    let warp = InsertionTarget(pid: 202, bundleID: "dev.warp.Warp-Stable")
    let safari = InsertionTarget(pid: 303, bundleID: "com.apple.Safari")

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            if ContinuousClock.now >= deadline { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
    private func run(legacy: Bool, stop: InsertionTarget, after: InsertionTarget,
                     slowDestinationRead: Bool = false, waitLegacy: Bool = false) async throws -> (Bool, Bool, Bool, Bool) {
        AppController.f10LegacyForTesting = legacy
        AppController.f10PendingWaitLegacyForTesting = waitLegacy
        defer { AppController.f10LegacyForTesting = false; AppController.f10PendingWaitLegacyForTesting = false }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("f10-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = KeyStore(reader: { _ in "fixture" })
        keys.prefetch(services: ["groq-api"])
        try await wait { keys.key(for: "groq-api") != nil }
        let pb = NSPasteboard(name: .init("f10-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        var target = slack
        var field: [String]? = [""]
        var pastes = 0
        let recorder = F10Recorder()
        let http = F10HTTP()
        let inserter = TextInserter(pasteboard: pb, postKeystroke: {
            pastes += 1
            field = [pb.string(forType: .string) ?? ""]
        }, pollInterval: 0.01, axReader: { field })
        var deps = EngineDependencies(recorder: recorder, makeApple: { F10Apple() }, sttTransport: http,
            groqCleanupTransport: http, localCleanupTransport: http, inserter: inserter,
            panelFactory: { F10Panel() }, requestMicrophoneAccess: { $0(true) },
            frontmostTarget: { target }, manageMedia: false)
        let notes = F10Notes()
        deps.f10Note = { notes.add($0) }
        if slowDestinationRead {
            // The real AX read runs on a background queue; this one takes 300 ms and finds the same window.
            deps.focusDestination = { Thread.sleep(forTimeInterval: 0.3); return FocusDestination(pid: 202, window: AnyHashable("w1"), document: nil) }
        }
        let controller = AppController(keyStore: keys, paths: AppPaths(home: root), surface: .none, mode: .dictate,
            dependencies: deps, quotaFileURL: root.appendingPathComponent("quota.json"), keytermsURL: root.appendingPathComponent("keyterms.txt"))
        let engine = DictationEngine(controller: controller)
        defer { engine.cancel() }
        var ends: [String] = []
        controller.onSessionNote = { if $0.contains("event=end") { ends.append($0) } }
        engine.start()
        try await wait { recorder.ready && recorder.isRunning && !controller.micStartPending }
        target = stop
        engine.finish()
        target = after
        try await wait { !ends.isEmpty }
        return (pastes == 1, ends.contains { $0.contains("held:focus_changed") },
                notes.contains("paste_target=stop_focus app=dev.warp.Warp-Stable"), notes.contains("held_reason=moved_after_stop"))
    }
    @Test func started_in_slack_stopped_in_warp_pastes_in_warp() async throws {
        let red = try await run(legacy: true, stop: warp, after: warp)
        #expect(!red.0 && red.1)
        print("P RED started_in_slack_stopped_in_warp_pastes_in_warp outcome=held")
        let green = try await run(legacy: false, stop: warp, after: warp)
        #expect(green.0 && !green.1 && green.2)
        print("P GREEN started_in_slack_stopped_in_warp_pastes_in_warp outcome=pasted app=dev.warp.Warp-Stable")
    }
    @Test func focus_moves_after_stop_holds() async throws {
        let red = try await run(legacy: true, stop: warp, after: safari)
        #expect(!red.0 && red.1 && !red.3)
        print("P RED focus_moves_after_stop_holds held_reason=-")
        let green = try await run(legacy: false, stop: warp, after: safari)
        #expect(!green.0 && green.1 && green.3)
        print("P GREEN focus_moves_after_stop_holds held_reason=moved_after_stop")
    }
    @Test func same_window_pastes() async throws {
        let red = try await run(legacy: true, stop: slack, after: slack)
        let green = try await run(legacy: false, stop: slack, after: slack)
        #expect(red.0 && !red.1 && green.0 && !green.1)
        print("P GREEN same_window_pastes=1")
    }
    @Test func slow_destination_read_still_pastes() async throws {
        let red = try await run(legacy: false, stop: warp, after: warp, slowDestinationRead: true, waitLegacy: true)
        #expect(!red.0 && red.1)
        print("P RED slow_destination_read_still_pastes outcome=held")
        let green = try await run(legacy: false, stop: warp, after: warp, slowDestinationRead: true)
        #expect(green.0 && !green.1)
        print("P GREEN slow_destination_read_still_pastes outcome=pasted")
    }
}
