import DictateCore
import Foundation
import Testing
@testable import DictateAppKit

@Suite(.serialized)
struct F4bNoVoiceProcessingTests {
    private func makeRecorder(
        input: CaptureBridge.DefaultInput = .builtin,
        outputBluetooth: Bool? = false,
        kind: CaptureKind = .conversation
    ) -> AudioRecorder {
        let log = CaptureLeaseRecorderTests.Log()
        let recorder = AudioRecorder(
            builtin: { CaptureLeaseRecorderTests.FakeBuiltin("builtin", log) },
            broker: CaptureLeaseBroker(),
            route: CaptureRouteProbe(
                eligibility: { (input, true) },
                defaultInput: { 81 },
                uid: { _ in "fixture" },
                defaultInputName: { "fixture" },
                outputIsBluetooth: { outputBluetooth }
            )
        )
        recorder.kind = kind
        return recorder
    }

    @Test func conversationCaptureUsesOnlyPlainUnit() throws {
        final class StateBox: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [ConversationCaptureState] = []
            func append(_ state: ConversationCaptureState) { lock.withLock { values.append(state) } }
            var all: [ConversationCaptureState] { lock.withLock { values } }
        }

        let recorder = makeRecorder(input: .builtin, outputBluetooth: false, kind: .conversation)
        let states = StateBox()
        recorder.onConversationCaptureState = { states.append($0) }

        var units: [CaptureVoiceProcessing.Unit] = []
        var started = 0
        let make: (CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit = { unit in
            units.append(unit)
            return CaptureInputUnit(start: { started += 1 }, dispose: {})
        }

        try recorder.offlineStartInput(at: 0, bridge: true, make: make)
        try #require(units == [.halout])
        try #require(started == 1)
        try #require(recorder.stats.voiceProcessing == "off")
        try #require(recorder.stats.startupFields.contains("voice_processing=off"))

        let delivered = recorder.offlineInputFrames([Float](repeating: 0.05, count: 2_400), at: 0.1)
        try #require(delivered.count == 2_400)

        recorder.observeConversationRoute(invalidated: true)
        let applied = try recorder.reconfigureConversationInput(at: 0.5, make: make)
        try #require(applied)
        try #require(units == [.halout, .halout])
        try #require(started == 2)
        try #require(recorder.stats.voiceProcessing == "off")
        try #require(states.all == [
            .routeChangePending(generation: 1),
            .routeSettled(generation: 1, voiceProcessing: "off")
        ])

        _ = recorder.stop()
        try #require(recorder.stats.voiceProcessing == "off")
        try #require(recorder.stats.bridgeSource == "none")
        try #require(recorder.stats.bridgeReason == "default_builtin")

        let vpioUnits = units.filter { $0 != .halout }.count
        try #require(vpioUnits == 0)
        print("P GREEN conversation_capture_plain_only vpio_units=\(vpioUnits)")
    }

    @Test func bluetoothConversationKeepsBridgeAndPlainUnit() throws {
        let recorder = makeRecorder(input: .bluetooth, outputBluetooth: true, kind: .conversation)
        var units: [CaptureVoiceProcessing.Unit] = []
        var started = 0
        try recorder.offlineStartInput(at: 0, bridge: true) { unit in
            units.append(unit)
            return CaptureInputUnit(start: { started += 1 }, dispose: {})
        }
        try #require(units == [.halout])
        try #require(started == 1)
        try #require(recorder.stats.voiceProcessing == "off")
        _ = recorder.stop()
        try #require(recorder.stats.bridgeSource == "builtin")
        try #require(recorder.stats.voiceProcessing == "off")
    }
}
