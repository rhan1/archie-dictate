import Foundation

/// Thread-safe streaming capture; each cut starts an independent upload.
/// Uploads are encoded in memory (16 kHz FLAC, WAV fallback). No file APIs.
public final class GroqChunkedTranscriber: @unchecked Sendable {
    public static let fillerLeadIn = "Um, so, uh, like, Tuesday, no, Wednesday."
    /// v1.27 (B2): a final chunk shorter than this is transcribed with an EMPTY prompt (no lead-in, no
    /// vocabulary, no previous text): on the near-silence after the finish tap, Whisper answers with prompt
    /// words ("Dictate.", 2026-11-03 03:13). Longer final chunks keep the full prompt, and so does a dictation
    /// that is one short piece (chunk 0: FR1-D).
    public static let shortFinalSeconds = 1.5
    /// 1.29.9 (archie-6276 Fix 2): a chunk Groq has not answered by now is also sent to Scribe (the
    /// fallback Archie 62.7.1 added); the first good answer wins. A fast Groq never pays for Scribe.
    public static let scribeHedgeAfterMs = 2_000
    /// 1.29.22 (Archie 62.8.23 Item 1): dictation starts no duplicate Groq upload (conversation never has): live
    /// 12-01/12-02 every dictation chunk sent one at 700 ms and none of 17 won; it only shares the uplink.
    public static let dictationHedgeAfterMs = 60_000
    /// 1.29.15 (Archie 62.8.8): a host's on-device engine (`local:`) gets this long per chunk; then the cloud path.
    public static let localTimeoutMs = 1_500

    /// A chunk that starts like this is probably the tail of a split "uh, the X".
    /// Keep this small list public so probe runs can tune it in one place.
    public static let rejoinTriggers = ["other ", "it?"]
    /// The previous chunk ending like this is the other half of the R5 "check it? TurnoutWatch this" split.
    static let rejoinSuffixes = ["check it", "check it?"]
    /// Bounded cost: at most this many pair requests per dictation (one per boundary).
    public static let maxRejoins = 2

    /// DICTATE_REJOIN_GUARD=0 turns the guard off; anything else (or unset) leaves it on.
    public static func rejoinGuardEnabled(environment: [String: String]) -> Bool {
        environment["DICTATE_REJOIN_GUARD"] != "0"
    }

    /// v1.11 L1: the v1.10 novelty rule (a long sentence whose words appear in neither the
    /// vocabulary nor the next chunk) deletes valid text — "Hey. Cancel the London booking." lost
    /// its instruction (GPT-6 review §H). Off unless DICTATE_LOW_SPEECH_GUARD=1.
    public static func lowSpeechGuardEnabled(environment: [String: String]) -> Bool {
        environment["DICTATE_LOW_SPEECH_GUARD"] == "1"
    }

    /// DICTATE_EDGE_GUARD=0 turns the v1.11 audio-evidence guard (silent chunks, invented opening and
    /// trailing sentences) off; anything else enables it.
    public static func edgeGuardEnabled(environment: [String: String]) -> Bool {
        environment["DICTATE_EDGE_GUARD"] != "0"
    }

    public static func shouldRejoin(previous: String, current: String,
                                    cutKind: PauseChunker.CutKind, quietRunMs: Int?) -> Bool {
        guard cutKind == .forced || (cutKind == .pause && quietRunMs.map { $0 < 400 } == true) else { return false }
        let before = previous.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let after = String(current.lowercased().drop { $0.isWhitespace || $0.isPunctuation })
        guard !before.isEmpty else { return false }
        // Exact word boundaries avoid triggering on e.g. "doublecheck it". Checked before the
        // sentence-end guard because the fragment itself ends in "?".
        if rejoinSuffixes.contains(where: { before == $0 || before.hasSuffix(" " + $0) }) { return true }
        guard !before.hasSuffix("."), !before.hasSuffix("?"), !before.hasSuffix("!") else { return false }
        return rejoinTriggers.contains { after.hasPrefix($0) }
    }

    public struct RateLimits: Sendable, Equatable {
        public static let names = ["x-ratelimit-limit-requests", "x-ratelimit-remaining-requests",
                                   "x-ratelimit-limit-tokens", "x-ratelimit-remaining-tokens", "retry-after"]
        public let headers: [String: String]
        public init(response: HTTPURLResponse) {
            headers = Dictionary(uniqueKeysWithValues: Self.names.compactMap { name in
                response.value(forHTTPHeaderField: name).map { (name, $0) }
            })
        }
        // Groq's request headers describe requests/day; its token headers
        // describe tokens/minute. They do not report remaining requests/minute.
        public var rpmRemaining: String { "-" }
        public var rpdRemaining: String { count("x-ratelimit-remaining-requests") }
        public func count(_ name: String) -> String {
            guard let value = headers[name], !value.isEmpty,
                  value.allSatisfy({ "0123456789.-".contains($0) }) else { return "-" }
            return value
        }
    }
    public struct Call: Sendable, Equatable {
        public let index: Int
        public let attempt: Int
        public let model: String
        public let isFinal: Bool
        public let isRejoin: Bool
        public let milliseconds: Int
        public let status: Int?
        public let hedgeFired: Bool
        /// 1 = primary, 2 = duplicate, 3 = the Scribe hedge (1.29.9); nil when none succeeded.
        public let winningRequest: Int?
        /// v1.27 (B2): `full` (lead-in + vocabulary + previous text) or `none` (a short final chunk).
        public var prompt: String = "full"
    }
    public struct Result: Sendable {
        public let text: String
        public let chunks: Int
        /// Number of experimental rejoin requests, including failed requests.
        public let rejoins: Int
        public let failedCount: Int
        public let lastChunkMs: Int
        public let sttMs: Int
        public let calls: [Call]
        public let hedges: Int
        public let hedgeWins: Int
        public let rateLimits: RateLimits?
        /// Long sentences removed from low-speech, non-final chunks (v1.10 novelty rule; off by default).
        public let droppedLowSpeechSentences: Int
        /// v1.11 L1: sentences over non-speech after the last speech section (not a known artifact).
        public let droppedTailSentences: Int
        /// v1.11 L1: sentences over non-speech before the first speech section (not a known artifact).
        public let droppedOpeningSentences: Int
        /// v1.11 L1: edge sentences over non-speech that were a known artifact ("Thank you.").
        public let droppedArtifacts: Int
        /// v1.11 L1: chunks with no speech window by the dictation's rule (their whole text).
        public let droppedSilentChunks: Int
        /// M2: Whisper repetition loops collapsed or dropped (counts only).
        public var droppedLoops: Int = 0
        public var scribeChunks: Int = 0
        public var scribeNoKey: Bool = false
        /// 1.29.17 H8: failed chunks NOT verified silent by the dictation's floor (voiced, or no evidence).
        /// A partial text may stand for the whole utterance only when this is 0.
        public var failedVoicedCount: Int = 0
        /// 1.29.15: chunks the on-device engine answered / handed to the cloud (error, empty, timeout).
        public var localChunks: Int = 0
        public var localFallbacks: Int = 0
        /// v1.28 FR5-A: Whisper segments dropped on their own confidence (`stt_dropped_segment_conf`).
        public var droppedSegmentConf: Int = 0

        public init(text: String, chunks: Int, rejoins: Int, failedCount: Int, lastChunkMs: Int, sttMs: Int,
                    calls: [Call], hedges: Int, hedgeWins: Int, rateLimits: RateLimits?,
                    droppedLowSpeechSentences: Int = 0, droppedTailSentences: Int = 0,
                    droppedOpeningSentences: Int = 0, droppedArtifacts: Int = 0, droppedSilentChunks: Int = 0) {
            self.text = text
            self.chunks = chunks
            self.rejoins = rejoins
            self.failedCount = failedCount
            self.lastChunkMs = lastChunkMs
            self.sttMs = sttMs
            self.calls = calls
            self.hedges = hedges
            self.hedgeWins = hedgeWins
            self.rateLimits = rateLimits
            self.droppedLowSpeechSentences = droppedLowSpeechSentences
            self.droppedTailSentences = droppedTailSentences
            self.droppedOpeningSentences = droppedOpeningSentences
            self.droppedArtifacts = droppedArtifacts
            self.droppedSilentChunks = droppedSilentChunks
        }
    }

    private let lock = NSLock()
    private let client: TranscriptionClient
    private let scribeClient: ScribeClient?
    private let local: (any LocalChunkSTT)?
    /// 1.29.19 (Archie 62.8.19): measures only; its answer is never used (`LocalSTTShadow`).
    private let shadow: LocalSTTShadow?
    /// 1.29.20 (Archie 62.8.20 Item 2): the host's speech detector -- ms of speech in a chunk (index, 24 kHz PCM).
    /// A chunk under `minSpeechMs` that the side-by-side Mac engine has ALREADY answered empty adds no text
    /// (Whisper invents words in room noise); its cloud request is unchanged and nothing waits for the Mac.
    private let speechMs: (@Sendable (Int, [Int16]) -> Int)?
    public static let minSpeechMs = 300
    private var localChunks = 0
    private var localFallbacks = 0
    private let vocabulary: String
    private let hedgeAfterMs: Int
    private let clock: any DictateClock
    private let finalSplitSeconds: Double?
    private let leadIn: String
    private let finalModel: String?
    private let rejoinGuard: Bool
    private let lowSpeechGuard: Bool
    private var originalChunks: [Int: PauseChunker.Chunk] = [:]
    private var speechRatios: [Int: Double] = [:]
    /// v1.10 L3: chunks the low-speech guard already judged, and what it dropped from each.
    private var guarded: Set<Int> = []
    private var droppedByIndex: [Int: Int] = [:]
    /// v1.11 L1: each chunk's 50 ms RMS windows (a rejoined pair's on the earlier index), the
    /// indices rejoined into their predecessor, chunks judged for silence, and what was dropped.
    private let edgeGuard: Bool
    private var windowsByIndex: [Int: [Float]] = [:]
    private var rejoined: Set<Int> = []
    private var silenceJudged: Set<Int> = []
    private var droppedSilent = 0
    /// 1.29.20 fix pass (Fable 4): chunks whose text the two-key rule dropped; never rejoined.
    private var noSpeechDropped: Set<Int> = []
    /// M2: repetition-loop runs collapsed + loop chunks dropped (`stt_dropped_loop=<n>`).
    private var loopEvents = 0
    private var scribeChunks = 0
    private var scribeNoKey = false
    private var openingIndex: Int?
    /// v1.28 FR3-A: the opening has been judged on the first chunk that kept text (or the drop budget is spent).
    private var openingDone = false
    private var openingDrops: [EdgeSentenceGuard.Drop] = []
    /// v1.28 FR4-A: Groq's `verbose_json` segments per chunk (chunks with index ≥ 1 ask for them).
    private var segmentsByIndex: [Int: [EdgeSentenceGuard.Segment]] = [:]
    private var tailJudged = false
    private var tailDrops: [EdgeSentenceGuard.Drop] = []
    private var rejoinTask: Task<Void, Never>?
    private var rejoins = 0
    private let onGroqRateLimit: (@Sendable (GroqRateLimit) -> Void)?
    private let onChunkText: (@Sendable (Int, String) -> Void)?
    /// v1.27 (B3): (index, isFinal, prompt `full|none|skipped`, Whisper's raw text) — only with the opt-in trace.
    private let onChunkTrace: (@Sendable (Int, Bool, String, String) -> Void)?
    /// v1.28 FR5-A: (index, `SegmentConfidence.describe` of Whisper's segments, or `none`) — only with the opt-in trace.
    private let onChunkSegments: (@Sendable (Int, String) -> Void)?
    private var droppedSegmentConf = 0
    private var chunker: PauseChunker
    private var tasks: [Task<Void, Never>] = []
    private var texts: [Int: String] = [:]
    private var failures: Set<Int> = []
    private var calls: [Call] = []
    private var limits: RateLimits?
    private var lastResponse: UInt64?
    private var finishAt: UInt64?
    private var closed = false
    private var cancelled = false

    public convenience init(transport: HTTPTransport, apiKey: @escaping @Sendable () throws -> String,
                            scribeAPIKey: (@Sendable () throws -> String)?, prompt: String,
                            fillerLeadIn: Bool = true, leadIn: String? = nil, firstMinimumSeconds: Double = 3.0, firstMaximumSeconds: Double = 4.0,
                            hedgeAfterMs: Int = 700, finalSplitSeconds: Double? = nil,
                            finalModel: String? = nil, rejoinGuard: Bool = false, lowSpeechGuard: Bool = false,
                            edgeGuard: Bool = true,
                            onChunkText: (@Sendable (Int, String) -> Void)? = nil,
                            onChunkTrace: (@Sendable (Int, Bool, String, String) -> Void)? = nil,
                            onChunkSegments: (@Sendable (Int, String) -> Void)? = nil,
                            onGroqRateLimit: (@Sendable (GroqRateLimit) -> Void)? = nil,
                            local: (any LocalChunkSTT)? = nil, shadow: LocalSTTShadow? = nil,
                            speechMs: (@Sendable (Int, [Int16]) -> Int)? = nil,
                            clock: any DictateClock = SystemClock()) {
        self.init(transport: transport, apiKey: apiKey, prompt: prompt, fillerLeadIn: fillerLeadIn, leadIn: leadIn,
                  firstMinimumSeconds: firstMinimumSeconds, firstMaximumSeconds: firstMaximumSeconds,
                  hedgeAfterMs: hedgeAfterMs, finalSplitSeconds: finalSplitSeconds, finalModel: finalModel,
                  rejoinGuard: rejoinGuard, lowSpeechGuard: lowSpeechGuard, edgeGuard: edgeGuard,
                  scribeAPIKey: scribeAPIKey, onChunkText: onChunkText, onChunkTrace: onChunkTrace,
                  onChunkSegments: onChunkSegments, onGroqRateLimit: onGroqRateLimit, local: local, shadow: shadow,
                  speechMs: speechMs, clock: clock)
    }

    public init(transport: HTTPTransport, apiKey: @escaping @Sendable () throws -> String, prompt: String,
                fillerLeadIn: Bool = true, leadIn: String? = nil, firstMinimumSeconds: Double = 3.0, firstMaximumSeconds: Double = 4.0,
                hedgeAfterMs: Int = 700, finalSplitSeconds: Double? = nil,
                finalModel: String? = nil, rejoinGuard: Bool = false, lowSpeechGuard: Bool = false,
                edgeGuard: Bool = true,
                scribeAPIKey: (@Sendable () throws -> String)? = nil,
                onChunkText: (@Sendable (Int, String) -> Void)? = nil,
                onChunkTrace: (@Sendable (Int, Bool, String, String) -> Void)? = nil,
                onChunkSegments: (@Sendable (Int, String) -> Void)? = nil,
                onGroqRateLimit: (@Sendable (GroqRateLimit) -> Void)? = nil,
                local: (any LocalChunkSTT)? = nil, shadow: LocalSTTShadow? = nil,
                speechMs: (@Sendable (Int, [Int16]) -> Int)? = nil,
                clock: any DictateClock = SystemClock()) {
        self.speechMs = speechMs
        self.local = local
        self.shadow = local == nil ? shadow : nil       // 1.29.19: local on = local is the real path, no shadow
        var client = TranscriptionClient(transport: transport, apiKey: apiKey)
        client.endpointURL = TranscriptionClient.groqEndpoint
        client.modelName = "whisper-large-v3-turbo"
        self.client = client
        self.scribeClient = scribeAPIKey.map { ScribeClient(transport: transport, apiKey: $0) }
        self.hedgeAfterMs = max(0, hedgeAfterMs)
        self.clock = clock
        self.finalSplitSeconds = finalSplitSeconds
        // Cap only vocabulary: preserve the lead-in and the bounded previous tail.
        vocabulary = String(prompt.prefix(Vocabulary.maxPromptLength))
        self.leadIn = leadIn ?? (fillerLeadIn ? Self.fillerLeadIn : "")
        self.finalModel = finalModel
        self.rejoinGuard = rejoinGuard
        self.lowSpeechGuard = lowSpeechGuard
        self.edgeGuard = edgeGuard
        self.onGroqRateLimit = onGroqRateLimit
        self.onChunkText = onChunkText
        self.onChunkTrace = onChunkTrace
        self.onChunkSegments = onChunkSegments
        chunker = PauseChunker(firstMinimumSeconds: firstMinimumSeconds, firstMaximumSeconds: firstMaximumSeconds)
    }

    public func append(_ pcm: [Int16]) {
        lock.withLock {
            guard !closed else { return }
            for chunk in chunker.append(pcm) { enqueue(chunk) }
        }
    }

    /// Also accepts already-cut chunks for callers using PauseChunker directly.
    /// Mark every piece returned by that caller's finish() with isFinal.
    @discardableResult
    public func submit(_ chunk: PauseChunker.Chunk, isFinal: Bool = false) -> Task<Void, Never>? {
        lock.withLock {
            guard !closed else { return nil }
            return enqueue(chunk, isFinal: isFinal)
        }
    }

    // Called with the lock held. Detached tasks never inherit the UI executor.
    @discardableResult
    private func enqueue(_ chunk: PauseChunker.Chunk, isFinal: Bool = false) -> Task<Void, Never>? {
        let windows = LowSpeechSentenceGuard.windows(of: chunk.samples)
        if rejoinGuard { originalChunks[chunk.index] = chunk }
        windowsByIndex[chunk.index] = windows
        speechRatios[chunk.index] = windows.isEmpty ? 0 :
            Double(CaptureEvidence.speechWindows(windows).filter { $0 }.count) / Double(windows.count)
        let model = isFinal ? finalModel ?? client.modelName : client.modelName
        // v1.27 (B2): a short final chunk carries no prompt for Whisper to echo. FR1-D: only a residual
        // TAIL (index > 0); a dictation that is one short piece (index 0) keeps the full prompt (its names).
        let emptyPrompt = isFinal && chunk.index > 0 && Self.seconds(chunk.samples.count) < Self.shortFinalSeconds
        let task = Task.detached { [self] in await upload(chunk, model: model, isFinal: isFinal, emptyPrompt: emptyPrompt) }
        tasks.append(task)
        return task
    }

    /// Windowed-sinc low-pass resampling: removes frequencies above 8 kHz
    /// before decimating 24 kHz to 16 kHz (32 taps, Hann window).
    public static func resampleTo16k(_ pcm: [Int16]) -> [Int16] {
        guard !pcm.isEmpty else { return [] }
        return (0..<(pcm.count * 2 / 3)).map { output in
            let position = Double(output) * 1.5
            let center = Int(position)
            // v1.11: an output sits on an input (phase 0) or halfway between two (phase 0.5); the
            // taps for both phases are computed once, with the same formula, in the same order.
            let taps = position == Double(center) ? resampleTaps.whole : resampleTaps.half
            var sum = 0.0, weight = 0.0
            for (offset, coefficient) in taps {
                let input = center + offset
                sum += Double(pcm[min(pcm.count - 1, max(0, input))]) * coefficient
                weight += coefficient
            }
            return Int16(clamping: Int((sum / weight).rounded()))
        }
    }

    /// (input offset from the output's center, coefficient) for each phase, in input order.
    private static let resampleTaps: (whole: [(Int, Double)], half: [(Int, Double)]) = {
        func taps(phase: Double) -> [(Int, Double)] {
            (-15...16).compactMap { offset in
                let distance = Double(offset) - phase
                guard abs(distance) < 16 else { return nil }
                let x = distance * (2.0 / 3.0)
                let sinc = abs(x) < 1e-10 ? 1 : sin(.pi * x) / (.pi * x)
                return (offset, (2.0 / 3.0) * sinc * (0.5 + 0.5 * cos(.pi * distance / 16)))
            }
        }
        return (taps(phase: 0), taps(phase: 0.5))
    }()

    private struct Response: Sendable {
        let text: String?
        let http: HTTPURLResponse?
        var segments: [EdgeSentenceGuard.Segment]? = nil
    }
    private enum RequestEvent: Sendable {
        case response(Int, Response)
        case hedge
        case scribeHedge
    }
    private struct AttemptResult {
        let text: String?
        let status: Int?
        let hedgeFired: Bool
        let winningRequest: Int?
        var segments: [EdgeSentenceGuard.Segment]? = nil
    }

    private func send(_ request: URLRequest, onWire: (@Sendable () -> Void)? = nil) async -> Response {
        do {
            let (data, response): (Data, HTTPURLResponse)
            if let onWire { (data, response) = try await client.transport.send(request, onWire: onWire) }
            else { (data, response) = try await client.transport.send(request) }
            onGroqRateLimit?(GroqRateLimit(response: response, endpoint: .stt))
            guard (200...299).contains(response.statusCode) else { return Response(text: nil, http: response) }
            // v1.28 FR4-A: `verbose_json` adds `segments[]`; a reply without them (or with malformed ones) is text only.
            struct Transcript: Decodable { let text: String }
            struct Segments: Decodable { let segments: [EdgeSentenceGuard.Segment] }
            let text = (try? JSONDecoder().decode(Transcript.self, from: data))?.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let segments = (try? JSONDecoder().decode(Segments.self, from: data))?.segments
            return Response(text: text, http: response, segments: segments)
        } catch { return Response(text: nil, http: nil) }
    }

    private func sendScribe(_ request: URLRequest) async -> Response {
        do {
            let (data, response) = try await client.transport.send(request)
            guard (200...299).contains(response.statusCode) else { return Response(text: nil, http: response) }
            struct Transcript: Decodable { let text: String }
            guard let raw = (try? JSONDecoder().decode(Transcript.self, from: data))?.text else {
                return Response(text: nil, http: response)
            }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return Response(text: nil, http: response) }
            return Response(text: text, http: response)
        } catch { return Response(text: nil, http: nil) }
    }

    /// Unstructured workers let the winner return even if a transport ignores
    /// cancellation. Only this consumer publishes responses; late losers are ignored.
    private func requestAttempt(_ request: URLRequest, hedged: Bool, scribeWAV: Data? = nil) async -> AttemptResult {
        let (events, continuation) = AsyncStream<RequestEvent>.makeStream()
        let queued = clock.now(), wire = WireMark(clock)
        let primary = Task.detached { [self] in
            continuation.yield(.response(1, await send(request, onWire: { wire.mark() })))
        }
        let timer: Task<Void, Never>? = hedged ? Task.detached { [clock, hedgeAfterMs] in
            do {
                try await clock.sleep(until: clock.now().advanced(by: .milliseconds(hedgeAfterMs)))
                if !Task.isCancelled { continuation.yield(.hedge) }
            } catch {}
        } : nil
        // Both Groq attempts get the Scribe hedge (Fable read 2: a fast attempt-1 failure then a slow attempt 2).
        // 1.29.22 (Archie 62.8.23 Item 1): the 2 s are counted from when Groq's request is on the wire (a slow connect
        // is not a slow Groq); a request still not on the wire fires the hedge at twice that from the queue.
        let scribeTimer: Task<Void, Never>? = scribeClient != nil && scribeWAV != nil ? Task.detached { [clock] in
            do {
                let hedge = Duration.milliseconds(Self.scribeHedgeAfterMs)
                try await clock.sleep(until: queued.advanced(by: hedge))
                // On the wire within 50 ms of the queue (a reused connection, a transport that cannot tell): as before.
                // Later: 2 s from the wire; still not on the wire at 4 s from the queue: now (fix pass, Codex 1).
                if wire.at.map({ $0 > queued.advanced(by: .milliseconds(50)) }) ?? true {
                    let backstop = queued.advanced(by: hedge * 2)
                    while wire.at == nil, clock.now() < backstop {
                        try await clock.sleep(until: min(clock.now().advanced(by: .milliseconds(50)), backstop))
                    }
                    if let onWire = wire.at, onWire.advanced(by: hedge) > clock.now() { try await clock.sleep(until: onWire.advanced(by: hedge)) }
                }
                if !Task.isCancelled { continuation.yield(.scribeHedge) }
            } catch {}
        } : nil
        var duplicate: Task<Void, Never>?
        var scribeDuplicate: Task<Void, Never>?
        defer {
            continuation.finish()
            primary.cancel()
            duplicate?.cancel()
            scribeDuplicate?.cancel()
            timer?.cancel()
            scribeTimer?.cancel()
        }
        var fired = false
        var launched = 1
        var completed = 0
        var status: Int?
        for await event in events {
            if Task.isCancelled { break }
            switch event {
            case .hedge:
                guard !fired else { continue }
                fired = true
                launched += 1
                duplicate = Task.detached { [self] in
                    continuation.yield(.response(2, await send(request)))
                }
            case .scribeHedge:
                guard let scribe = scribeClient, let wav = scribeWAV else { continue }
                launched += 1
                scribeDuplicate = Task.detached { [self] in
                    let key = ((try? scribe.apiKey()) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let response = key.isEmpty ? Response(text: nil, http: nil)
                        : await sendScribe(scribe.makeRequest(wav: wav, apiKey: key, boundary: "dictate-\(UUID().uuidString)"))
                    continuation.yield(.response(3, response))
                }
            case .response(let number, let response):
                completed += 1
                status = response.http?.statusCode
                if let http = response.http {
                    lock.withLock {
                        limits = RateLimits(response: http)
                        lastResponse = DispatchTime.now().uptimeNanoseconds
                    }
                }
                if let text = response.text {
                    return AttemptResult(text: text, status: status, hedgeFired: fired, winningRequest: number,
                                         segments: response.segments)
                }
                // Failure before the timer goes straight to today's attempt 2.
                // After a hedge, wait for the other responses to have a chance.
                if completed == launched {
                    return AttemptResult(text: nil, status: status, hedgeFired: fired, winningRequest: nil)
                }
            }
        }
        return AttemptResult(text: nil, status: status, hedgeFired: fired, winningRequest: nil)
    }

    /// 1.29.15: the on-device answer, or nil (error, empty, no answer within `localTimeoutMs`, cancelled) so the
    /// caller runs the cloud path exactly as without a local engine.
    private func localText(_ local: any LocalChunkSTT, pcm16k pcm: [Int16], chunk: PauseChunker.Chunk, isFinal: Bool) async -> String? {
        let start = DispatchTime.now().uptimeNanoseconds
        let answer: String?? = await withTaskGroup(of: String??.self) { [clock] group in
            group.addTask { .some(try? await local.transcribe(pcm16k: pcm)) }
            group.addTask {
                try? await clock.sleep(until: clock.now().advanced(by: .milliseconds(Self.localTimeoutMs)))
                return .none                                    // the deadline won
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if answer == nil, !Task.isCancelled { local.abandon() }     // a late helper is killed, never queued behind
        let answerText = answer ?? nil
        let text = answerText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return lock.withLock { () -> String? in
            guard !cancelled, !Task.isCancelled else { return nil }
            guard !text.isEmpty else { localFallbacks += 1; return nil }
            localChunks += 1
            lastResponse = DispatchTime.now().uptimeNanoseconds
            calls.append(Call(index: chunk.index, attempt: 1, model: local.modelID, isFinal: isFinal, isRejoin: false,
                              milliseconds: Self.ms(from: start), status: 200, hedgeFired: false, winningRequest: 1,
                              prompt: "none"))
            let guarded = RepetitionGuard.guardChunk(text, audioSeconds: Self.seconds(chunk.samples.count))
            texts[chunk.index] = guarded.text
            loopEvents += guarded.loops
            return guarded.text
        }
    }

    private func emitChunk(_ chunk: PauseChunker.Chunk, fallbackText: String) {
        // v1.10 L3: the incremental cleaner cleans a chunk once the next one arrives, so a
        // low-speech chunk's dropped sentence is replaced BEFORE the next chunk is emitted.
        // v1.11 L1: a chunk with no speech, or the opening's invented sentence, is removed
        // before the text is ever streamed.
        let (shouldEmit, replacements, current) = lock.withLock { () -> (Bool, [(Int, String)], String) in
            guard !cancelled else { return (false, [], "") }
            silenceLocked(chunk.index)
            openingLocked()
            let replaced = [chunk.index - 1, chunk.index].compactMap { index in guardLocked(index).map { (index, $0) } }
            return (true, replaced, texts[chunk.index] ?? fallbackText)
        }
        guard shouldEmit, !Task.isCancelled else { return }
        for (index, filtered) in replacements where index < chunk.index { onChunkText?(index, filtered) }
        onChunkText?(chunk.index, current)
    }

    private func upload(_ chunk: PauseChunker.Chunk, model: String, isFinal: Bool, emptyPrompt: Bool = false) async {
        let pcm16k = Self.resampleTo16k(chunk.samples)
        if let local, let text = await localText(local, pcm16k: pcm16k, chunk: chunk, isFinal: isFinal) {
            onChunkTrace?(chunk.index, isFinal, "none", text)
            onChunkSegments?(chunk.index, "none")
            emitChunk(chunk, fallbackText: text)
            return
        }
        let wav = FLACEncoder.upload16k(pcm16k)
        let shadowed = shadow?.begin(index: chunk.index, pcm16k: pcm16k), cloudStart = DispatchTime.now().uptimeNanoseconds
        // 1.29.22 (Archie 62.8.23 Item 3): a chunk the host's speech detector finds under `minSpeechMs` of speech gets the
        // EMPTY prompt, like a short final chunk (12-02: room noise came back as the vocabulary word "Dictate").
        let detectedMs = speechMs?(chunk.index, chunk.samples)
        let noPrompt = emptyPrompt || detectedMs.map { $0 < Self.minSpeechMs } == true
        let voicedMs = shadowed == nil ? nil : detectedMs
        // Called with the lock held where the cloud text is kept: both keys agree -> no text.
        func agreedNoSpeech() -> Bool {
            guard let voicedMs, voicedMs < Self.minSpeechMs, shadowed?.answeredEmpty == true else { return false }
            shadow?.droppedNoSpeech(index: chunk.index, voicedMs: voicedMs)
            noSpeechDropped.insert(chunk.index)
            return true
        }
        for attempt in 1...2 {
            if Task.isCancelled || lock.withLock({ cancelled }) { return }
            let start = DispatchTime.now().uptimeNanoseconds
            let outcome: AttemptResult
            do {
                let key: String
                do { key = try client.apiKey().trimmingCharacters(in: .whitespacesAndNewlines) }
                catch { throw TranscriptionError.missingKey }
                guard !key.isEmpty else { throw TranscriptionError.missingKey }
                let prompt = noPrompt ? "" : lock.withLock {
                    let tail = texts[chunk.index - 1].map { String($0.suffix(200)) } ?? ""
                    return (leadIn.isEmpty ? "" : leadIn + " ") + vocabulary +
                           (tail.isEmpty ? "" : " " + tail)
                }
                var requestClient = client
                requestClient.modelName = model
                // v1.28 FR4-A/FR5-A: every chunk asks for segments (timestamps for the opening after a silent lead-in;
                // Whisper's own confidence for every chunk).
                let request = requestClient.makeRequest(wav: wav, prompt: prompt, apiKey: key,
                                                 boundary: "dictate-\(UUID().uuidString)", includeEmptyPrompt: true,
                                                 responseFormat: "verbose_json")
                outcome = await requestAttempt(request, hedged: attempt == 1, scribeWAV: wav)
            } catch {
                outcome = AttemptResult(text: nil, status: nil, hedgeFired: false, winningRequest: nil)
            }
            if Task.isCancelled || lock.withLock({ cancelled }) { return }
            let viaScribe = outcome.winningRequest == 3
            let accepted: (ok: Bool, segments: String) = lock.withLock {
                guard !cancelled else { return (false, "") }
                calls.append(Call(index: chunk.index, attempt: attempt, model: viaScribe ? scribeClient?.modelID ?? model : model, isFinal: isFinal,
                                  isRejoin: false, milliseconds: Self.ms(from: start),
                                  status: outcome.status, hedgeFired: outcome.hedgeFired || viaScribe,
                                  winningRequest: outcome.winningRequest, prompt: noPrompt || viaScribe ? "none" : "full"))
                guard let text = outcome.text else { return (false, "") }
                if viaScribe { scribeChunks += 1 }
                // v1.28 FR5-A: segments Whisper itself marks as no speech / a loop go before any other guard.
                let windows = windowsByIndex[chunk.index] ?? []
                let confident = SegmentConfidence.filter(text: text, segments: outcome.segments, windows: windows)
                droppedSegmentConf += confident.dropped
                // M2: a Whisper repetition loop is collapsed or dropped before it is streamed or joined.
                let guarded = RepetitionGuard.guardChunk(confident.text, audioSeconds: Self.seconds(chunk.samples.count))
                texts[chunk.index] = agreedNoSpeech() ? "" : guarded.text
                segmentsByIndex[chunk.index] = confident.segments
                loopEvents += guarded.loops
                return (true, onChunkSegments == nil ? "" : SegmentConfidence.describe(outcome.segments, windows: windows))
            }
            if accepted.ok, let text = outcome.text {
                shadow?.finish(shadowed, cloudText: text, cloudMs: Self.ms(from: cloudStart), provider: viaScribe ? "scribe" : "groq")
                onChunkTrace?(chunk.index, isFinal, noPrompt || viaScribe ? "none" : "full", text)
                onChunkSegments?(chunk.index, accepted.segments)
                emitChunk(chunk, fallbackText: text)
                return
            }
        }

        if Task.isCancelled || lock.withLock({ cancelled }) { return }
        guard let scribe = scribeClient else {
            lock.withLock { if !cancelled { _ = failures.insert(chunk.index) } }
            return
        }
        let scribeKey: String
        do {
            scribeKey = try scribe.apiKey().trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            scribeKey = ""
        }
        guard !scribeKey.isEmpty else {
            lock.withLock {
                guard !cancelled else { return }
                scribeNoKey = true
                _ = failures.insert(chunk.index)
            }
            return
        }

        for scribeAttempt in 1...2 {
            if Task.isCancelled || lock.withLock({ cancelled }) { return }
            let start = DispatchTime.now().uptimeNanoseconds
            let request = scribe.makeRequest(wav: wav, apiKey: scribeKey, boundary: "dictate-\(UUID().uuidString)")
            let response = await sendScribe(request)
            if Task.isCancelled || lock.withLock({ cancelled }) { return }
            let accepted: Bool = lock.withLock {
                guard !cancelled else { return false }
                if response.http != nil {
                    lastResponse = DispatchTime.now().uptimeNanoseconds
                }
                calls.append(Call(index: chunk.index, attempt: scribeAttempt, model: scribe.modelID, isFinal: isFinal, isRejoin: false,
                                  milliseconds: Self.ms(from: start), status: response.http?.statusCode,
                                  hedgeFired: false, winningRequest: response.text == nil ? nil : 1))
                if let text = response.text {
                    scribeChunks += 1
                    let guarded = RepetitionGuard.guardChunk(text, audioSeconds: Self.seconds(chunk.samples.count))
                    texts[chunk.index] = agreedNoSpeech() ? "" : guarded.text
                    loopEvents += guarded.loops
                    return true
                }
                if scribeAttempt == 2 {
                    _ = failures.insert(chunk.index)
                }
                return false
            }
            if accepted, let text = response.text {
                shadow?.finish(shadowed, cloudText: text, cloudMs: Self.ms(from: cloudStart), provider: "scribe")
                onChunkTrace?(chunk.index, isFinal, "none", text)    // Scribe takes no prompt
                onChunkSegments?(chunk.index, "none")                // FR5-B: Scribe sends no confidences
                emitChunk(chunk, fallbackText: text)
                return
            }
        }
    }

    public func finish(at finish: DispatchTime = .now()) async -> Result {
        let pending = lock.withLock {
            if finishAt == nil { finishAt = finish.uptimeNanoseconds }
            if !closed {
                closed = true
                let final = chunker.finish(splitOver: finalSplitSeconds)
                // Splitting must preserve even a tiny opening piece. Keep the
                // existing 300 ms floor only for an unsplit final partial.
                let pieces = final.filter { final.count > 1 || $0.samples.count >= 7_200 }
                for chunk in pieces { enqueue(chunk, isFinal: true) }
            }
            return tasks
        }
        for task in pending { await task.value }
        // No candidate boundary -> no task and no extra await on the hot path.
        let guardTask: Task<Void, Never>? = lock.withLock {
            if let rejoinTask { return rejoinTask }
            guard rejoinGuard, local == nil, !cancelled else { return nil }     // 1.29.15: no cloud re-upload of local chunks
            let plan = plannedRejoins()
            guard !plan.isEmpty else { originalChunks.removeAll(); return nil }
            let task = Task.detached { [self] in await rejoinBoundaries(plan) }
            rejoinTask = task
            return task
        }
        await guardTask?.value
        // v1.11 L1: the last chunk's invented ending, judged once every chunk (and rejoin) is in.
        // The incremental cleaner holds the last chunk back until its own finish, which runs after.
        if let (index, filtered) = lock.withLock({ tailLocked() }) { onChunkText?(index, filtered) }
        return lock.withLock {
            let start = finishAt!
            let lastMs = lastResponse.map { $0 > start ? Int(($0 - start) / 1_000_000) : 0 } ?? 0
            for index in texts.keys.sorted() { _ = guardLocked(index) }
            let dropped = droppedByIndex.values.reduce(0, +)
            return Result(text: texts.keys.sorted().compactMap { texts[$0] }.filter { !$0.isEmpty }.joined(separator: " "),
                          chunks: tasks.count, rejoins: rejoins, failedCount: failures.count, lastChunkMs: lastMs,
                          sttMs: Self.ms(from: start), calls: calls,
                          hedges: calls.filter { $0.hedgeFired }.count,
                          hedgeWins: calls.filter { $0.winningRequest == 2 }.count, rateLimits: limits,
                          droppedLowSpeechSentences: dropped,
                          droppedTailSentences: tailDrops.filter { $0 == .lowSpeech }.count,
                          droppedOpeningSentences: openingDrops.filter { $0 == .lowSpeech }.count,
                          droppedArtifacts: (tailDrops + openingDrops).filter { $0 == .artifact }.count,
                          droppedSilentChunks: droppedSilent).withLoops(loopEvents).withScribe(chunks: scribeChunks, noKey: scribeNoKey)
                .withSegmentConf(droppedSegmentConf).withLocal(chunks: localChunks, fallbacks: localFallbacks)
                .withFailedVoiced(failures.filter { !Self.verifiedSilent(windowsByIndex[$0] ?? [], reference: referenceWindowsLocked) }.count)
        }
    }

    private static func seconds(_ samples: Int) -> Double { Double(samples) / Double(PauseChunker.sampleRate) }

    /// 1.29.17 H8 fix pass (Codex): a FAILED chunk is silent only by the dictation's rule AND below an absolute
    /// −46 dBFS (soft speech in a quiet capture can sit under the relative floor; room tone stays below this).
    static let failedSilenceCeiling: Float = 0.005
    static func verifiedSilent(_ windows: [Float], reference: [Float]) -> Bool {
        EdgeSentenceGuard.isSilent(windows, reference: reference) && (windows.max() ?? 1) < failedSilenceCeiling
    }

    /// The first non-empty text after `index`, or nil while an index between them is still in flight.
    private func adjacentNextTextLocked(after index: Int) -> String? {
        guard let last = windowsByIndex.keys.max(), last > index else { return nil }
        for candidate in (index + 1)...last {
            if failures.contains(candidate) { continue }
            guard let text = texts[candidate] else { return nil }
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// Every window of the dictation so far: the reference its contrast threshold is taken from.
    private var referenceWindowsLocked: [Float] {
        windowsByIndex.keys.sorted().flatMap { windowsByIndex[$0] ?? [] }
    }

    /// v1.11 L1: empties chunk `index` when none of its windows is speech by the dictation's rule. Lock held.
    private func silenceLocked(_ index: Int) {
        guard edgeGuard, !silenceJudged.contains(index), let windows = windowsByIndex[index],
              let text = texts[index], !text.isEmpty else { return }
        silenceJudged.insert(index)
        guard EdgeSentenceGuard.isSilent(windows, reference: referenceWindowsLocked) else { return }
        texts[index] = ""
        droppedSilent += 1
    }

    /// v1.11 L1: the dictation's first chunk (index 0) loses an invented opening sentence when its
    /// text arrives. Lock held.
    private func openingLocked() {
        // v1.28 FR3-A (f049157e): the opening is the FIRST chunk that still holds text once every chunk before it ended
        // empty (silent, or wholly invented), not only chunk 0; the silent chunks' time counts as the opening's
        // non-speech (by the FR2-A floor). At most `EdgeSentenceGuard.maxDrops` drops across the whole opening.
        guard edgeGuard, !openingDone else { return }
        let windowSeconds = Double(CaptureEvidence.windowFrames) / CaptureEvidence.rate
        var quiet: TimeInterval = 0
        var candidate = 0
        while !openingDone {
            guard let windows = windowsByIndex[candidate], !failures.contains(candidate), let text = texts[candidate] else { return }
            if text.isEmpty {
                if EdgeSentenceGuard.isSilent(windows, reference: referenceWindowsLocked) { quiet += Double(windows.count) * windowSeconds }
                candidate += 1
                continue
            }
            let budget = EdgeSentenceGuard.maxDrops - openingDrops.count
            guard budget > 0 else { openingDone = true; return }
            // v1.28 FR4-A: after a silent lead-in (candidate > 0) the opening is judged on Groq's segment timestamps;
            // without segments only a known artifact may go. Chunk 0 keeps the letter rule.
            let result = EdgeSentenceGuard.filter(text, edge: .opening, windows: windows, reference: referenceWindowsLocked,
                                                  leadingQuiet: quiet, maxDrops: budget,
                                                  afterSilentLeadIn: candidate > 0, segments: segmentsByIndex[candidate])
            openingIndex = candidate
            openingDrops += result.drops
            texts[candidate] = result.text
            if result.text.isEmpty {                       // the whole chunk was invented: the opening moves on
                quiet += Double(windows.count) * windowSeconds
                candidate += 1
                continue
            }
            openingDone = true
        }
    }

    /// v1.11 L1: judges the last chunk's ending (a rejoined last pair as one) once. Returns the
    /// replacement text when a sentence was dropped. A chunk whose opening was already cut is left
    /// alone (its letters no longer match its audio). Lock held.
    private func tailLocked() -> (Int, String)? {
        guard edgeGuard, !cancelled, !tailJudged, var index = windowsByIndex.keys.max() else { return nil }
        tailJudged = true
        let ownChunk = !rejoined.contains(index)    // B3 F4: a rejoined pair is not a short residual tail
        while rejoined.contains(index) { index -= 1 }
        guard let text = texts[index], !text.isEmpty, let windows = windowsByIndex[index],
              !(index == openingIndex && !openingDrops.isEmpty) else { return nil }
        // 62.7.1 B3 F4 (trace c2e38997): a short residual final tail that is only Whisper's silence phrases
        // ("Thank you.") and never reaches the dictation's own speech level (its loudest window stays
        // `minContrastDB` under the dictation's 95th-percentile window) goes. A loud Mac-mic dictation's room
        // tail clears the speech floor, and a tail under 1.5 s can never hold the 1 s of quiet the rule below needs.
        let sentences = EdgeSentenceGuard.sentences(in: text)
        let reference = referenceWindowsLocked.sorted()
        let speechLevel = reference.isEmpty ? 0 : reference[Int(Double(reference.count - 1) * 0.95)]
        if ownChunk, index > 0, Double(windows.count * CaptureEvidence.windowFrames) / CaptureEvidence.rate < Self.shortFinalSeconds,
           (windows.max() ?? 0) < speechLevel * pow(10, -CaptureEvidence.minContrastDB / 20),
           sentences.count <= EdgeSentenceGuard.maxDrops,
           sentences.allSatisfy({ EdgeSentenceGuard.artifacts.contains(EdgeSentenceGuard.normalized($0)) }) {
            texts[index] = ""
            tailDrops = sentences.map { _ in .artifact }
            return (index, "")
        }
        let result = EdgeSentenceGuard.filter(text, edge: .tail, windows: windows, reference: referenceWindowsLocked)
        guard !result.drops.isEmpty else { return nil }
        texts[index] = result.text
        tailDrops = result.drops
        return (index, result.text)
    }

    /// v1.10 L3: judges chunk `index` once its next non-empty chunk text is known (the last chunk
    /// never is). Stores the filtered text and returns it when a sentence was dropped. Lock held.
    /// v1.11 L1: the comparator is the ADJACENT next text: every index after `index` up to it must
    /// have arrived (or failed), so a later chunk that answers early never stands in for it.
    private func guardLocked(_ index: Int) -> String? {
        guard lowSpeechGuard, index >= 0, !guarded.contains(index), let text = texts[index], !text.isEmpty,
              let next = adjacentNextTextLocked(after: index)
        else { return nil }
        guarded.insert(index)
        // A chunk without a measured ratio is never treated as low speech.
        let result = LowSpeechSentenceGuard.filter(text, speechRatio: speechRatios[index] ?? 1,
                                                   vocabulary: vocabulary, nextText: next)
        guard result.dropped > 0 else { return nil }
        texts[index] = result.text
        droppedByIndex[index] = result.dropped
        return result.text
    }

    /// Boundary indices (the current chunk of each pair) worth one pair request. Adjacent ORIGINAL
    /// chunks only: a chunk in one planned pair is never reused in another. Called with the lock held.
    private func plannedRejoins() -> [Int] {
        var consumed: Set<Int> = []
        var plan: [Int] = []
        for index in originalChunks.keys.sorted() where index >= 1 && plan.count < Self.maxRejoins {
            guard !consumed.contains(index - 1), !consumed.contains(index),
                  !failures.contains(index - 1), !failures.contains(index),
                  !noSpeechDropped.contains(index - 1), !noSpeechDropped.contains(index),
                  let previous = originalChunks[index - 1], originalChunks[index] != nil,
                  let before = texts[index - 1], let after = texts[index],
                  Self.shouldRejoin(previous: before, current: after,
                                    cutKind: previous.cutKind, quietRunMs: previous.quietRunMs) else { continue }
            consumed.formUnion([index - 1, index])
            plan.append(index)
        }
        return plan
    }

    /// One request per planned boundary, no hedge or retry. A failure leaves both chunks intact; a
    /// success replaces them (joined text on index-1, "" on index) and re-emits both through
    /// onChunkText so the incremental cleaner can drop anything it already cleaned from them.
    private func rejoinBoundaries(_ plan: [Int]) async {
        let snapshot = lock.withLock { (originalChunks, texts) }
        for index in plan {
            guard !Task.isCancelled, !lock.withLock({ cancelled }),
                  let previous = snapshot.0[index - 1], let current = snapshot.0[index] else { continue }
            let start = DispatchTime.now().uptimeNanoseconds
            let model = client.modelName
            let response: Response
            do {
                let key = try client.apiKey().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { throw TranscriptionError.missingKey }
                let wav = FLACEncoder.upload16k(Self.resampleTo16k(previous.samples + current.samples))
                let tail = snapshot.1[index - 2].map { String($0.suffix(200)) } ?? ""
                let prompt = (leadIn.isEmpty ? "" : leadIn + " ") + vocabulary + (tail.isEmpty ? "" : " " + tail)
                let request = client.makeRequest(wav: wav, prompt: prompt, apiKey: key,
                    boundary: "dictate-\(UUID().uuidString)", includeEmptyPrompt: true, responseFormat: "verbose_json")
                response = await send(request) // Exactly one request, no hedge or retry.
            } catch { response = Response(text: nil, http: nil) }
            guard !Task.isCancelled else { return }
            let joined: String? = lock.withLock {
                rejoins += 1
                calls.append(Call(index: index, attempt: 1, model: model, isFinal: false, isRejoin: true,
                                  milliseconds: Self.ms(from: start), status: response.http?.statusCode,
                                  hedgeFired: false, winningRequest: response.text == nil ? nil : 1))
                if let http = response.http { limits = RateLimits(response: http) }
                lastResponse = DispatchTime.now().uptimeNanoseconds
                guard let raw = response.text, !raw.isEmpty else { return nil }
                // v1.28 FR5-A: the joined pair's segments are judged on both chunks' windows.
                let confident = SegmentConfidence.filter(text: raw, segments: response.segments,
                    windows: (windowsByIndex[index - 1] ?? []) + (windowsByIndex[index] ?? []))
                droppedSegmentConf += confident.dropped
                let text = confident.text
                let guardedJoin = RepetitionGuard.guardChunk(text, audioSeconds: Self.seconds(previous.samples.count + current.samples.count))
                loopEvents += guardedJoin.loops
                texts[index - 1] = guardedJoin.text
                texts[index] = ""
                if let previousRatio = speechRatios[index - 1], let currentRatio = speechRatios[index] {
                    speechRatios[index - 1] = min(previousRatio, currentRatio)
                }
                windowsByIndex[index - 1, default: []] += windowsByIndex[index] ?? []
                windowsByIndex[index] = []
                rejoined.insert(index)
                guarded.remove(index - 1)          // the joined text is judged afresh at finish
                droppedByIndex[index - 1] = nil
                return text
            }
            if let joined {
                onChunkText?(index - 1, joined)
                onChunkText?(index, "")
            }
        }
        lock.withLock { originalChunks.removeAll() }
    }

    public func cancel() {
        lock.withLock {
            closed = true
            cancelled = true
            originalChunks.removeAll()
            for task in tasks { task.cancel() }
            rejoinTask?.cancel()
            _ = chunker.finish()
        }
    }

    private static func ms(from start: UInt64) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
}

/// The first instant a request was on the wire (1.29.22).
final class WireMark: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: any DictateClock
    private var first: ContinuousClock.Instant?
    init(_ clock: any DictateClock) { self.clock = clock }
    func mark() { let now = clock.now(); lock.withLock { if first == nil { first = now } } }
    var at: ContinuousClock.Instant? { lock.withLock { first } }
}

extension GroqChunkedTranscriber.Result {
    /// M2: the same result with the loop count set (keeps the long memberwise init unchanged).
    func withLoops(_ loops: Int) -> Self { var copy = self; copy.droppedLoops = loops; return copy }
    func withSegmentConf(_ dropped: Int) -> Self { var copy = self; copy.droppedSegmentConf = dropped; return copy }
    func withFailedVoiced(_ count: Int) -> Self { var copy = self; copy.failedVoicedCount = count; return copy }
    func withLocal(chunks: Int, fallbacks: Int) -> Self {
        var copy = self
        copy.localChunks = chunks
        copy.localFallbacks = fallbacks
        return copy
    }
    func withScribe(chunks: Int, noKey: Bool) -> Self {
        var copy = self
        copy.scribeChunks = chunks
        copy.scribeNoKey = noKey
        return copy
    }
}
