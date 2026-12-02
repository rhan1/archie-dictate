import Foundation
import Testing
import DictateCore

/// archie-62823 (1.29.22): Item 1 (dictation chunks as fast as conversation chunks; the Scribe hedge clock starts
/// when Groq's request is on the wire) and Item 3 (a chunk the host's detector finds quiet gets the empty prompt).
private final class A62823Uplink: HTTPTransport, @unchecked Sendable {
    /// One uplink: a request waits while another body is going out (queued wait), the first one also opens the
    /// connection (`connectMs`); then the body (`uploadMs`), then the server (`serverMs`). Cancellation frees the uplink.
    let connectMs: Int, uploadMs: Int, serverMs: Int
    /// Item 1 hedge tests: ms before the body goes out (nil = never) and whether onWire is reported at all.
    let wireDelayMs: Int?
    let scribeText: String
    private let lock = NSLock()
    private var busyUntil = ContinuousClock.now
    private var connected = false
    private(set) var groq = 0, scribe = 0
    private(set) var prompts: [Int: String] = [:]
    /// Modelled ms each Groq request waited for the uplink behind other bodies (excludes its own connect).
    private(set) var queuedMs: [Int] = []
    private(set) var groqAt: [ContinuousClock.Instant] = [], scribeAt: [ContinuousClock.Instant] = []
    let echoPromptWord: Bool

    init(connectMs: Int = 0, uploadMs: Int = 0, serverMs: Int = 0, wireDelayMs: Int? = 0,
         scribeText: String = "Scribe words.", echoPromptWord: Bool = false) {
        self.connectMs = connectMs; self.uploadMs = uploadMs; self.serverMs = serverMs
        self.wireDelayMs = wireDelayMs; self.scribeText = scribeText; self.echoPromptWord = echoPromptWord
    }

    static func ok(_ url: URL, _ text: String) throws -> (Data, HTTPURLResponse) {
        (try JSONSerialization.data(withJSONObject: ["text": text]), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    static func field(_ name: String, in body: Data?) -> String? {
        guard let body, let text = String(data: body.prefix(4_000), encoding: .isoLatin1),
              let start = text.range(of: "name=\"\(name)\"\r\n\r\n"),
              let end = text.range(of: "\r\n--", range: start.upperBound..<text.endIndex) else { return nil }
        return String(text[start.upperBound..<end.lowerBound])
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { try await send(request, onWire: {}) }

    func send(_ request: URLRequest, onWire: @escaping @Sendable () -> Void) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        if url == ScribeClient.endpoint {
            lock.withLock { scribe += 1; scribeAt.append(.now) }
            return try Self.ok(url, scribeText)
        }
        let n = lock.withLock { () -> Int in groq += 1; groqAt.append(.now); return groq }
        let prompt = Self.field("prompt", in: request.httpBody) ?? ""
        let tag = n
        lock.withLock { prompts[n] = prompt }
        if let wireDelayMs {
            try await Task.sleep(for: .milliseconds(wireDelayMs))
        } else {
            try await Task.sleep(for: .seconds(60))          // never on the wire
        }
        // The uplink: wait for the body in front, then send ours.
        let start: ContinuousClock.Instant = lock.withLock {
            let connect = connected ? 0 : connectMs
            connected = true
            let now = ContinuousClock.now
            let start = max(now, busyUntil).advanced(by: .milliseconds(connect))
            queuedMs.append(max(0, Int((busyUntil - now) / .milliseconds(1))))
            busyUntil = start.advanced(by: .milliseconds(uploadMs))
            return start
        }
        try await Task.sleep(until: start, clock: .continuous)
        onWire()
        try await Task.sleep(for: .milliseconds(uploadMs + serverMs))
        let words = (echoPromptWord && !prompt.isEmpty ? "Dictate " : "") + "Groq words \(tag)."
        return try Self.ok(url, words)
    }
}

@Suite("A62823Tests", .serialized)
struct A62823Tests {
    static let vocabulary = "Politrace, Limpar, DB99, Archie, Dictate"
    static func noise(_ seconds: Double, seed: Int) -> [Int16] {
        var state = UInt32(truncatingIfNeeded: seed &* 2_654_435_761 &+ 1)
        return (0..<Int(seconds * 24_000)).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int16(truncatingIfNeeded: Int(state >> 16) % 6_000 - 3_000)
        }
    }

    /// Three chunks cut 1 s apart while he speaks, through one shared uplink (a body already reserved keeps its place:
    /// a cancelled duplicate still cost the line its bytes). Returns the modelled uplink wait each chunk paid.
    func run(hedgeAfterMs: Int) async -> (queued: Int, groq: Int) {
        let http = A62823Uplink(connectMs: 300, uploadMs: 600, serverMs: 400)
        let engine = GroqChunkedTranscriber(transport: http, apiKey: { "fixture" }, prompt: Self.vocabulary,
                                            hedgeAfterMs: hedgeAfterMs)
        for index in 0..<3 {
            if index > 0 { try? await Task.sleep(for: .milliseconds(1_000)) }
            engine.submit(PauseChunker.Chunk(index: index, samples: Self.noise(1, seed: index)), isFinal: index == 2)
        }
        _ = await engine.finish()
        return (http.queuedMs.prefix(3).reduce(0, +), http.groq)
    }

    @Test func dictation_request_not_slower_than_conversation() async {
        let dictation = await run(hedgeAfterMs: GroqChunkedTranscriber.dictationHedgeAfterMs)
        let conversation = await run(hedgeAfterMs: 60_000)                 // Archie's GroqEarTranscriber
        let ok = dictation.groq == 3 && conversation.groq == 3 && dictation.queued <= conversation.queued + 150
        print("P \(ok ? "GREEN" : "RED") dictation_request_not_slower_than_conversation dictation_uplink_wait_ms=\(dictation.queued) conversation_uplink_wait_ms=\(conversation.queued) groq_requests=\(dictation.groq)/3 (conversation \(conversation.groq)/3)")
        #expect(ok)
    }

    /// One chunk, Scribe hedge armed: Groq answers `serverMs` after its body is on the wire.
    func hedge(wireDelayMs: Int?, serverMs: Int = 800) async -> (text: String, scribe: Int, scribeAfterMs: Int?) {
        let http = A62823Uplink(serverMs: serverMs, wireDelayMs: wireDelayMs)
        let engine = GroqChunkedTranscriber(transport: http, apiKey: { "fixture" }, scribeAPIKey: { "fixture" },
                                            prompt: Self.vocabulary, hedgeAfterMs: GroqChunkedTranscriber.dictationHedgeAfterMs)
        engine.submit(PauseChunker.Chunk(index: 0, samples: Self.noise(1, seed: 9)), isFinal: true)
        let result = await engine.finish()
        let after = http.scribeAt.first.flatMap { s in http.groqAt.first.map { Int((s - $0) / .milliseconds(1)) } }
        return (result.text, http.scribe, after)
    }

    @Test func hedge_clock_starts_on_the_wire() async {
        let slowConnect = await hedge(wireDelayMs: 1_500)                  // on the wire at 1.5 s, Groq answers at 2.3 s
        let reused = await hedge(wireDelayMs: 0, serverMs: 2_300)          // genuinely slow Groq: Scribe still at 2 s
        let lateWire = await hedge(wireDelayMs: 2_800, serverMs: 1_600)    // on the wire at 2.8 s, answers at 4.4 s (< wire + 2 s)
        let ok = slowConnect.text.hasPrefix("Groq words") && slowConnect.scribe == 0
            && reused.text == "Scribe words." && reused.scribe == 1
            && lateWire.text.hasPrefix("Groq words") && lateWire.scribe == 0
        print("P \(ok ? "GREEN" : "RED") hedge_clock_starts_on_the_wire=\(ok ? 1 : 0) slow_connect_text=\(slowConnect.text.hasPrefix("Groq") ? "groq" : "scribe") slow_connect_scribe=\(slowConnect.scribe) slow_groq_text=\(reused.text.hasPrefix("Groq") ? "groq" : "scribe") slow_groq_scribe=\(reused.scribe) slow_groq_scribe_after_ms=\(reused.scribeAfterMs.map(String.init) ?? "-") late_wire_text=\(lateWire.text.hasPrefix("Groq") ? "groq" : "scribe") late_wire_scribe=\(lateWire.scribe)")
        #expect(ok)
    }

    @Test func hedge_backstop_when_never_on_the_wire() async {
        let stuck = await hedge(wireDelayMs: nil)
        let ok = stuck.text == "Scribe words." && stuck.scribe == 1 && (3_900...4_900).contains(stuck.scribeAfterMs ?? 0)
        print("P \(ok ? "GREEN" : "RED") hedge_backstop_when_never_on_the_wire=\(ok ? 1 : 0) scribe=\(stuck.scribe) scribe_after_ms=\(stuck.scribeAfterMs.map(String.init) ?? "-")")
        #expect(ok)
    }

    /// Item 3: chunk 0 is 1 s of room noise the host detector calls quiet, chunk 1 is speech; Whisper echoes a prompt word.
    final class Texts: @unchecked Sendable { let lock = NSLock(); var byIndex: [Int: String] = [:] }
    func quiet(detector: (@Sendable (Int, [Int16]) -> Int)?) async -> (text: String, prompts: [Int: String], chunk0: String) {
        let http = A62823Uplink(echoPromptWord: true)
        let texts = Texts()
        let engine = GroqChunkedTranscriber(transport: http, apiKey: { "fixture" }, prompt: Self.vocabulary,
                                            hedgeAfterMs: 60_000, edgeGuard: false,
                                            onChunkText: { index, text in texts.lock.withLock { texts.byIndex[index] = text } },
                                            speechMs: detector)
        _ = engine.submit(PauseChunker.Chunk(index: 0, samples: Self.noise(1, seed: 1), cutKind: .forced))
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(100))
        engine.submit(PauseChunker.Chunk(index: 1, samples: Self.noise(2, seed: 2)), isFinal: true)
        let result = await engine.finish()
        return (result.text, http.prompts, texts.lock.withLock { texts.byIndex[0] ?? "" })
    }

    @Test func quiet_chunk_gets_no_prompt() async {
        let gated = await quiet(detector: { index, _ in index == 0 ? 40 : 3_000 })
        let quietHasWord = gated.chunk0.contains("Dictate")
        let ok = !quietHasWord && gated.prompts.values.filter(\.isEmpty).count == 1
        print("P \(ok ? "GREEN" : "RED") quiet_chunk_gets_no_prompt quiet_chunk_text=\"\(gated.chunk0)\" dictate_in_quiet_chunk=\(quietHasWord ? 1 : 0) empty_prompts=\(gated.prompts.values.filter(\.isEmpty).count)/2")
        #expect(ok)
    }

    @Test func speech_chunk_keeps_full_prompt() async {
        let full = GroqChunkedTranscriber.fillerLeadIn + " " + Self.vocabulary
        let gated = await quiet(detector: { _, _ in 3_000 })                 // both chunks speech
        let none = await quiet(detector: nil)                                 // a host without a detector
        let ok = gated.prompts.values.allSatisfy { $0.hasPrefix(full) } && none.prompts.values.allSatisfy { $0.hasPrefix(full) }
            && gated.prompts.count == 2 && none.prompts.count == 2
        print("P \(ok ? "GREEN" : "RED") speech_chunk_keeps_full_prompt=\(ok ? 1 : 0) gated_full=\(gated.prompts.values.filter { $0.hasPrefix(full) }.count)/2 no_detector_full=\(none.prompts.values.filter { $0.hasPrefix(full) }.count)/2")
        #expect(ok)
    }
}
