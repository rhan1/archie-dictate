import Foundation
import Testing
import DictateCore

/// archie-62820 Item 2 (Dictate 1.29.20): a chunk the host's speech detector finds no speech in, and the Mac
/// engine already answered empty, adds no text (12-01: room noise came back as "TKyo? Dictate TKyo? I love you.").
private actor InventingCloud: HTTPTransport {
    let text: String
    init(text: String = "I love you.") { self.text = text }
    private(set) var requests = 0
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests += 1
        try await Task.sleep(for: .milliseconds(300))      // the Mac engine has answered by now
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private struct SilentMac: LocalChunkSTT {
    let text: String
    var modelID: String { "fake-local" }
    func transcribe(pcm16k: [Int16]) async throws -> String { text }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    func add(_ i: Int) { lock.withLock { items.append(i) } }
    var sorted: [Int] { lock.withLock { items.sorted() } }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

@Suite("A62820NoSpeechGateTests", .serialized)
struct A62820NoSpeechGateTests {
    /// Chunk 0 is speech (1500 ms by the detector), chunks 1–2 are room noise (0 ms); the cloud answers every
    /// request "I love you.".
    static func run(gate: Bool, local: String = "") async -> (text: String, requests: Int, asked: [Int], emitted: [Int], lines: [String]) {
        let cloud = InventingCloud(), asked = Seen(), emitted = Seen(), logged = Lines()
        let shadow = LocalSTTShadow(path: "test", engine: SilentMac(text: local), mic: { "builtin" }, log: { logged.add($0) })
        let detector: @Sendable (Int, [Int16]) -> Int = { index, _ in asked.add(index); return index == 0 ? 1_500 : 0 }
        let onText: @Sendable (Int, String) -> Void = { index, _ in emitted.add(index) }
        let engine = GroqChunkedTranscriber(
            transport: cloud, apiKey: { "groq-key" }, scribeAPIKey: nil, prompt: "Archie", fillerLeadIn: false,
            onChunkText: onText, shadow: shadow, speechMs: gate ? detector : nil)
        for index in 0 ..< 3 {
            engine.submit(PauseChunker.Chunk(index: index, samples: [Int16](repeating: 900, count: 24_000), cutKind: .pause, quietRunMs: 250))
        }
        let result = await engine.finish()
        return (result.text, await cloud.requests, asked.sorted, emitted.sorted, logged.all.filter { $0.contains("dropped_by") })
    }

    /// RED (mutation: `agreedNoSpeech` never true): every noise chunk's invention is in the text. GREEN: the
    /// two noise chunks (no speech, the Mac engine empty) add nothing; the speech chunk's text stays; uploads unchanged.
    @Test func noise_chunks_never_reach_the_text() async {
        let r = await Self.run(gate: true)
        let ok = r.text == "I love you." && r.requests == 3 && r.asked == [0, 1, 2] && r.emitted == [0, 1, 2]
            && r.lines.sorted() == ["stt_chunk=1 dropped_by=no_speech_agreed voiced_ms=0", "stt_chunk=2 dropped_by=no_speech_agreed voiced_ms=0"]
        print("P \(ok ? "GREEN" : "RED") dk_noise_chunks_never_reach_the_text=\(ok ? 1 : 0) text=\"\(r.text)\" cloud_requests=\(r.requests) lines=\(r.lines.count)")
        #expect(ok)
    }

    /// Fix pass (Fable 4): a dropped noise chunk is never re-uploaded with its neighbour by the dictation rejoin
    /// guard (a chunk ending "check it" before it). RED (mutation: the rejoin plan ignores drops): one rejoin.
    @Test func dropped_chunk_never_rejoined() async {
        let cloud = InventingCloud(text: "please check it"), logged = Lines()
        let shadow = LocalSTTShadow(path: "test", engine: SilentMac(text: ""), mic: { "builtin" }, log: { logged.add($0) })
        let engine = GroqChunkedTranscriber(transport: cloud, apiKey: { "groq-key" }, prompt: "Archie", fillerLeadIn: false,
                                            rejoinGuard: true, shadow: shadow, speechMs: { index, _ in index == 0 ? 1_500 : 0 })
        for index in 0 ..< 2 {
            engine.submit(PauseChunker.Chunk(index: index, samples: [Int16](repeating: 900, count: 24_000), cutKind: .pause, quietRunMs: 250))
        }
        let result = await engine.finish()
        let ok = result.rejoins == 0 && result.text == "please check it" && logged.all.contains { $0.contains("stt_chunk=1 dropped_by=no_speech_agreed") }
        print("P \(ok ? "GREEN" : "RED") dropped_chunk_never_rejoined=\(ok ? 1 : 0) rejoins=\(result.rejoins) text=\"\(result.text)\"")
        #expect(ok)
    }

    /// No detector, or the Mac engine heard words: unchanged, every chunk's text is kept.
    @Test func one_key_keeps_the_text() async {
        let none = await Self.run(gate: false), heard = await Self.run(gate: true, local: "words")
        #expect(none.requests == 3 && none.text == "I love you. I love you. I love you." && none.lines.isEmpty)
        #expect(heard.text == "I love you. I love you. I love you." && heard.lines.isEmpty)
    }
}
