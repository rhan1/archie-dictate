import Foundation

/// Buffer-boundary source arbitration. The owner serializes calls with PCM delivery;
/// timestamps are host-clock seconds and every frame is 24 kHz mono.
///
/// v1.7 (H1): the headset takes over only after `takeoverSignal` of consecutive frames
/// that are not digital silence. A Bluetooth link whose eSCO channel was dropped delivers
/// injected zeros; then the built-in keeps carrying the dictation.
public struct CaptureBridge {
    public enum Source: Sendable { case builtin, headset }
    public enum DefaultInput: Sendable { case builtin, bluetooth, other }
    /// `fallback`: the built-in carries the rest of the dictation; headset frames are ignored.
    public enum State: Equatable, Sendable { case off, builtinOnly, switched, fallback, builtinSole }
    public enum Event: Equatable, Sendable {
        /// No headset signal within `fallbackAfter` of its first buffer.
        case fallback
        /// Mid-dictation the built-in carries again: the carrying headset went digitally silent while
        /// the built-in witnessed speech (v1.13), its IO stopped, or its engine failed.
        case switchback
        /// v1.9: the headset recovered (`takeoverSignal` of signal) while the built-in carried
        /// after a fallback or switchback; it carries again (`bridge_switch=headset reason=recovered`).
        case recovered
    }
    public struct Decision: Equatable, Sendable {
        public var dropFrames: Int = 0
        public var framesToFeed: Int = 0
        /// Before the second tap, accepted frames go to the owner's pre-roll ring.
        public var framesToRing: Int = 0
        /// The headset took over from the built-in (it may be released).
        public var releaseBuiltin = false
        /// H2: the headset has been digitally silent long enough to restart it once.
        public var restartHeadset = false
        public var event: Event?
        /// v1.8: the headset gave up but the built-in was not fresh, so no fallback was taken
        /// (a dead built-in cannot be a fallback; the health clock decides what happens next).
        public var fallbackRefused = false
    }
    /// A 24 kHz batch whose peak is below this is digital silence (an eSCO drop injects zeros).
    public static let silencePeak: Float = 1e-4
    public static let takeoverSignal: TimeInterval = 0.15
    public static let fallbackAfter: TimeInterval = 1.5
    /// v1.13 (L1): a pause is not a dead headset. 10-13 15:19–15:22 (A1–A4, auhal arm): every cold
    /// run dropped to the built-in for 0.2–0.7 s at the passage's two-second pause — v1.12 switched
    /// back after 0.5 s of headset digital silence alone, and the switchback landed on the first word
    /// after the pause ("We need" → "When you need"). The carrying headset is now presumed dead only on
    /// IO evidence (no buffers for `headsetStaleAfter`, an engine failure, the health clock's stale or
    /// device verdict) or when the built-in is a WITNESS: batch peaks of at least `witnessPeak` for
    /// `CaptureHealth.switchSignal` of consecutive frames while the headset has been digitally silent
    /// for `witnessSilence`. Both quiet is a pause: the headset keeps carrying.
    /// −40 dBFS: the distant built-in carried the user's speech at −44…−46 dBFS RMS (A1–A4 `rms_dbfs=`);
    /// its room floor is far below.
    public static let witnessPeak: Float = 0.01
    public static let witnessSilence: TimeInterval = 0.1
    public static let restartAfter: TimeInterval = 0.7
    /// No headset buffer at all for this long while it carries (IO stopped, not zeros):
    /// longer than `switchbackAfter` because Bluetooth timestamps trail the built-in's.
    public static let headsetStaleAfter: TimeInterval = 1.0
    private static let rate = 24_000.0

    public private(set) var state: State = .off
    public private(set) var bridgeMs: Int?
    public private(set) var bridgeSource = "none"
    public private(set) var skipReason: String?
    public private(set) var epoch = CaptureEpoch()
    /// Second tap → first kept frames available (0 when the ring already held audio).
    public private(set) var firstKeptMs: Int?
    /// Built-in frames accepted (ring or dictation); 0 means the bridge carried nothing.
    public private(set) var builtinFrames = 0
    public private(set) var switchbacks = 0
    /// v1.9: the headset carried again after the built-in had taken over.
    public private(set) var headsetRetakes = 0
    /// v1.8: built-in frames fed while in `.fallback` (bt-proof: `builtin_frames_after_fallback`).
    public private(set) var builtinFramesAfterFallback = 0
    /// H2: nil until a restart was requested, then whether the headset delivered signal after it.
    public private(set) var restart: HeadsetRestartState?
    /// v1.11 L4: which source fed the dictation, in order, as ms from the second tap. A change is
    /// placed at the continuity point (`fedThrough`), where the new source's first frame goes.
    /// 10-13 R4 (41f98dbd): `bridge_ms=1106 bridge_src=builtin` was a headset TAKEOVER —
    /// `bridgeSource` names the bridge, not the carrier — and was read as "built-in from start".
    public private(set) var carriers: [(source: String, startMs: Int)] = []
    private var recordingStart: TimeInterval?
    private var tapTime: TimeInterval?
    private var fedThrough: TimeInterval?
    /// The built-in engine is still running and can carry the dictation again.
    private var builtinAlive = false
    /// The default input is a Bluetooth headset: its digital silence is watched (H1/H2).
    private var bluetooth = false
    private var fallbackReason = "headset_digital_silence"
    private var firstHeadsetTime: TimeInterval?
    private var lastHeadsetEnd: TimeInterval?
    /// The headset delivered ≥ `takeoverSignal` of signal this dictation (its link works).
    private var headsetHadSignal = false
    /// The last switchback was for a headset that stopped delivering (a recovery gap, not
    /// zeros): a headset that returns with signal may take over again.
    private var staleSwitchback = false
    private var headsetSignalFrames = 0
    private var headsetSilentFrames = 0
    private var fallbackRefusedNoted = false
    /// v1.13 (L1): consecutive built-in frames at speech level (`witnessPeak`), and when that run began.
    private var builtinSpeechFrames = 0
    private var builtinSpeechSince: TimeInterval?
    private var lastBuiltinEnd: TimeInterval?
    /// Sample time of the first frame of the headset's current digital-silence run.
    private var headsetSilentSince: TimeInterval?
    private var lastHeadsetPeak: Float = 0
    private var lastBuiltinPeak: Float = 0
    /// Every carrier change since the last `takeSwitchNotes()`, with both sources' latest batch peaks:
    /// `bridge_switch=builtin reason=witness headset_peak=0.00000 builtin_peak=0.03125`.
    private var switchNotes: [String] = []
    /// A witnessed switchback resumes the built-in from here (the headset's silence began; the
    /// zeros it fed carried no speech), not from the continuity point.
    public private(set) var resumeFrom: TimeInterval?
    /// v1.13 (L2): the headset was already on HFP when capture was configured: its link is proven, so
    /// it takes over from its first usable (non-silent) buffer instead of after `takeoverSignal`.
    /// W1 (auhal, warm) carried from 58 ms; the engine arm waited 2431 ms on the same route.
    public private(set) var warmRoute = false
    public init() {}

    public mutating func setWarmRoute() { warmRoute = bluetooth }

    /// v1.13 (L3): seconds the headset's content trails its timestamps; the owner shifts every headset
    /// time by it before calling `buffer`. A change mid-dictation relabels the headset's content-clock
    /// state, and — while it carries — the continuity point, so the next buffer continues exactly
    /// (nothing trimmed, nothing repeated). Stale IO is still judged on its unshifted age.
    public private(set) var headsetLag: TimeInterval = 0
    public mutating func setHeadsetLag(_ lag: TimeInterval) {
        let delta = lag - headsetLag
        guard delta != 0 else { return }
        headsetLag = lag
        lastHeadsetEnd = lastHeadsetEnd.map { $0 - delta }
        headsetSilentSince = headsetSilentSince.map { $0 - delta }
        firstHeadsetTime = firstHeadsetTime.map { $0 - delta }
        if state == .switched, bluetooth { fedThrough = fedThrough.map { $0 - delta } }
    }

    /// v1.13 (L2): a format change on a warm route is IO evidence — a carrying headset hands the
    /// dictation back to the built-in (the owner replays it from standby) until usable frames return.
    /// Returns true when the carrier changed.
    @discardableResult public mutating func headsetFormatChanged() -> Bool {
        guard warmRoute, state != .off else { return false }
        headsetSignalFrames = 0                // only frames after the change count toward a takeover
        guard canSwitchBack else { return false }
        var result = Decision()
        switchBack(&result, reason: "format_changed")
        staleSwitchback = true
        return true
    }

    /// Consecutive signal the headset needs to carry: one usable buffer on a warm route.
    private func takeoverNeeded(frames: Int) -> TimeInterval {
        warmRoute ? Double(frames) / Self.rate : Self.takeoverSignal
    }

    /// Timeline reason: a skip, a fallback, or a bridge whose built-in engine delivered no audio.
    public var reason: String? {
        if let skipReason { return skipReason }
        if bridgeSource == "builtin_fallback" { return fallbackReason }
        return bridgeSource == "builtin" && builtinFrames == 0 ? "builtin_no_audio" : nil
    }

    /// 1.29.21 (archie-62822 Item 1): `voiceProcessing` = a built-in default input whose engine attempts voice
    /// processing: the built-in unit carries until the engine's first buffer, which takes over at the continuity point.
    public mutating func start(defaultInput: DefaultInput, hasBuiltin: Bool,
                               epoch token: CaptureEpoch = CaptureEpoch(),
                               sole: Source? = nil, voiceProcessing: Bool = false) {
        self = CaptureBridge()
        epoch = token
        if sole == .builtin {
            state = .builtinSole
            bridgeSource = "builtin"
            skipReason = "sole_builtin"
            bluetooth = false
            builtinAlive = true
            return
        }
        if defaultInput == .builtin { skipReason = voiceProcessing && hasBuiltin ? nil : "default_builtin" }
        else if defaultInput != .bluetooth { skipReason = "not_bluetooth" }
        else if !hasBuiltin { skipReason = "no_builtin" }
        bluetooth = defaultInput == .bluetooth
        if skipReason == nil { state = .builtinOnly; bridgeSource = "builtin"; builtinAlive = true }
        else { state = .switched }
    }

    /// Both sources discard audio before `time − preRoll`, even when hardware startup
    /// is still in flight. A headset already flowing in prewarm needs no bridge.
    /// Ring frames already accepted stay the continuity point, so live buffers
    /// never duplicate kept pre-roll.
    public mutating func recordingStarted(at time: TimeInterval, preRoll: TimeInterval = 0,
                                          keptFrames: Int = 0) {
        recordingStart = time - preRoll
        tapTime = time
        firstKeptMs = keptFrames > 0 ? 0 : nil
        bridgeMs = state == .switched && bridgeSource == "builtin" ? 0 : nil
        carriers = []
        noteCarrier(reason: nil)
    }

    /// The source feeding the dictation now: `builtin` (the bridge's unit), `headset` (the
    /// Bluetooth default input), or `default_input` (a non-Bluetooth default input, no bridge).
    private var carrier: String? {
        switch state {
        case .off: return nil
        case .builtinOnly, .fallback, .builtinSole: return "builtin"
        case .switched: return bluetooth ? "headset" : "default_input"
        }
    }

    /// `reason` nil: the recording's first carrier (not a switch, nothing logged).
    private mutating func noteCarrier(reason: String?) {
        guard let tap = tapTime, let carrier, carriers.last?.source != carrier else { return }
        let at = Int((((fedThrough ?? tap) - tap) * 1000).rounded())
        if let reason, !carriers.isEmpty {
            switchNotes.append("bridge_switch=\(carrier) reason=\(reason) headset_peak=\(Self.peakText(lastHeadsetPeak))"
                               + " builtin_peak=\(Self.peakText(lastBuiltinPeak))")
        }
        carriers.append((carrier, max(carriers.last?.startMs ?? 0, at)))
    }

    static func peakText(_ peak: Float) -> String { String(format: "%.5f", Double(peak)) }

    /// v1.13 (L1): the carrier changes logged since the last call (the owner prints them).
    public mutating func takeSwitchNotes() -> [String] {
        defer { switchNotes = [] }
        return switchNotes
    }

    /// A witnessed replay starts where the headset went silent, never before the recording's boundary
    /// (pre-roll the second tap discarded stays discarded; review #6).
    private var replayStart: TimeInterval? {
        guard let since = headsetSilentSince else { return nil }
        return max(since, recordingStart ?? since)
    }

    /// v1.13: the health clock's zeros switch defers to the same witness (one rule, one clock).
    public var builtinWitnessesSpeech: Bool { witnessed }

    /// The built-in witnesses speech while the carrying headset is digitally silent (v1.13 L1): on the
    /// shared sample clock, the headset's silence and the built-in's speech overlap for `witnessSilence`
    /// and the built-in's run is at least `CaptureHealth.switchSignal` long. Compared as intervals (L3), a
    /// headset whose buffers trail the built-in's is never "silent" at the next word's onset merely
    /// because its frames have not arrived yet.
    private var witnessed: Bool {
        guard let silentSince = headsetSilentSince, let headsetEnd = lastHeadsetEnd,
              let speechSince = builtinSpeechSince, let builtinEnd = lastBuiltinEnd else { return false }
        let overlap = min(headsetEnd, builtinEnd) - max(silentSince, speechSince)
        return overlap >= Self.witnessSilence - 0.000_001
            && builtinEnd - speechSince >= CaptureHealth.switchSignal - 0.000_001
    }

    /// `builtin:0-1106,headset:1106-15110` (ms from the second tap; the last runs to `endMs`), or `none`.
    public func carrierNote(endMs: Int) -> String {
        guard !carriers.isEmpty else { return "none" }
        return carriers.enumerated().map { index, carrier in
            let end = index + 1 < carriers.count ? carriers[index + 1].startMs : max(carrier.startMs, endMs)
            return "\(carrier.source):\(carrier.startMs)-\(end)"
        }.joined(separator: ",")
    }

    /// Total ms the Bluetooth headset carried, up to `endMs`.
    public func headsetCarriedMs(endMs: Int) -> Int {
        carriers.enumerated().reduce(0) { total, item in
            guard item.element.source == "headset" else { return total }
            let end = item.offset + 1 < carriers.count ? carriers[item.offset + 1].startMs : endMs
            return total + max(0, end - item.element.startMs)
        }
    }

    /// `peak` is the buffer's largest absolute sample; the default treats it as signal.
    /// `builtinFresh` (v1.8): the built-in delivered recently with signal (CaptureHealth); a
    /// fallback or switchback to a built-in that is not fresh is refused.
    public mutating func buffer(source: Source, at time: TimeInterval, frames: Int,
                                arrivedAt: TimeInterval? = nil, epoch token: CaptureEpoch? = nil,
                                peak: Float = 1, builtinFresh: Bool = true) -> Decision {
        if let token, token !== epoch { return Decision() }
        guard state != .off, frames > 0 else { return Decision() }
        var result = Decision()
        resumeFrom = nil
        if source == .builtin {
            lastBuiltinPeak = peak
            // A hole in the built-in's timestamps is not speech: the run restarts (review #8).
            if let end = lastBuiltinEnd, time > end + 0.005 { builtinSpeechFrames = 0; builtinSpeechSince = nil }
            if peak >= Self.witnessPeak {
                if builtinSpeechFrames == 0 { builtinSpeechSince = time }
                builtinSpeechFrames += frames
            } else {
                builtinSpeechFrames = 0
                builtinSpeechSince = nil
            }
            lastBuiltinEnd = time + Double(frames) / Self.rate
        }
        if source == .headset, bluetooth { arbitrate(&result, at: time, frames: frames,
                                                     arrivedAt: arrivedAt, peak: peak, builtinFresh: builtinFresh) }
        else if source == .headset, state == .builtinOnly { takeOver(reason: "engine_started"); result.releaseBuiltin = true }
        // v1.13 (L1): the built-in buffer that completes the witness hands the dictation back; the
        // owner replays it from standby, from where the headset's silence began.
        if source == .builtin, canSwitchBack, bluetooth, witnessed {
            if builtinFresh {
                let since = replayStart
                switchBack(&result, reason: "witness")
                resumeFrom = since
                return result
            } else if !fallbackRefusedNoted { fallbackRefusedNoted = true; result.fallbackRefused = true }
        }
        let end = time + Double(frames) / Self.rate
        if source == .builtin, state == .builtinOnly, builtinFresh, let first = firstHeadsetTime, end - first >= Self.fallbackAfter {
            fallBack(&result)
        }
        // A headset that stops delivering buffers altogether (IO stopped, not zeros).
        if source == .builtin, canSwitchBack, builtinFresh, let last = lastHeadsetEnd, end - (last + headsetLag) > Self.headsetStaleAfter {
            switchBack(&result, reason: "stale_headset")
            staleSwitchback = true
            return result    // the owner replays this buffer from standby, after the frames it missed
        }
        let feeds = (source == .builtin && (state == .builtinOnly || state == .fallback || state == .builtinSole)) ||
                    (source == .headset && state == .switched)
        guard feeds else { return result }
        // Trim all samples before the recording boundary or already delivered by
        // either source. This also handles a whole overlapping headset buffer.
        let boundary = [recordingStart, fedThrough].compactMap { $0 }.max()
        if let boundary {
            result.dropFrames = min(frames, max(0, Int(ceil((boundary - time) * Self.rate - 0.000001))))
        }
        let accepted = frames - result.dropFrames
        if accepted > 0 {
            fedThrough = max(boundary ?? time, time + Double(frames) / Self.rate)
            if source == .builtin { builtinFrames += accepted }
            if source == .builtin, state == .fallback, recordingStart != nil { builtinFramesAfterFallback += accepted }
        }
        guard recordingStart != nil else { result.framesToRing = accepted; return result }
        result.framesToFeed = accepted
        if accepted > 0, firstKeptMs == nil, let tap = tapTime {
            firstKeptMs = max(0, Int((((arrivedAt ?? time) - tap) * 1000).rounded()))
        }
        return result
    }

    /// Headset content decides takeover, fallback, switchback and the one restart.
    private mutating func arbitrate(_ result: inout Decision, at time: TimeInterval, frames: Int,
                                    arrivedAt: TimeInterval?, peak: Float, builtinFresh: Bool) {
        if firstHeadsetTime == nil { firstHeadsetTime = time }
        lastHeadsetEnd = time + Double(frames) / Self.rate
        lastHeadsetPeak = peak
        if peak >= Self.silencePeak {
            headsetSignalFrames += frames
            headsetSilentFrames = 0
            headsetSilentSince = nil
        } else {
            if headsetSilentFrames == 0 { headsetSilentSince = time }
            headsetSilentFrames += frames
            headsetSignalFrames = 0
        }
        let signal = Double(headsetSignalFrames) / Self.rate
        let silent = Double(headsetSilentFrames) / Self.rate
        if signal >= Self.takeoverSignal { headsetHadSignal = true }
        if signal >= Self.takeoverSignal, restart?.restarted == true { restart?.signalAfter = true }
        switch state {
        case .builtinOnly where bridgeSource != "none":
            if signal >= takeoverNeeded(frames: frames) - 0.000_001 {
                state = .switched
                noteCarrier(reason: "takeover")
                result.releaseBuiltin = true
                if let tap = tapTime {
                    bridgeMs = max(0, Int((((arrivedAt ?? time) - tap) * 1000).rounded()))
                }
            } else if let first = firstHeadsetTime,
                      time + Double(frames) / Self.rate - first >= Self.fallbackAfter {
                if builtinFresh { fallBack(&result) }
                else if !fallbackRefusedNoted { fallbackRefusedNoted = true; result.fallbackRefused = true }
            }
        case .switched where builtinAlive && witnessed:
            // v1.13 (L1): digital silence alone is a pause; with the built-in hearing speech it is a dead link.
            if builtinFresh {
                let since = replayStart
                switchBack(&result, reason: "witness")
                resumeFrom = since
            } else if !fallbackRefusedNoted { fallbackRefusedNoted = true; result.fallbackRefused = true }
        case .fallback where signal >= takeoverNeeded(frames: frames) - 0.000_001:
            // v1.9: the recovered headset carries again, whatever ended its turn (stale, digital
            // zeros, or a startup fallback); tonight its second recovery delivered signal ~0.4 s
            // after the 1.5 s fallback and v1.8's latch kept the distant built-in for the whole dictation.
            state = .switched
            noteCarrier(reason: "recovered")
            staleSwitchback = false
            headsetRetakes += 1
            result.event = .recovered
        default: break
        }
        // The one restart runs while the built-in carries; with nothing else to carry, only
        // for a link that never delivered signal (a mid-dictation pause must not be cut).
        if silent >= Self.restartAfter, restart == nil,
           builtinAlive ? state != .switched : !headsetHadSignal {
            restart = HeadsetRestartState()
            result.restartHeadset = true
        }
    }

    private mutating func fallBack(_ result: inout Decision) {
        state = .fallback
        noteCarrier(reason: "fallback")
        bridgeSource = "builtin_fallback"
        result.event = .fallback
    }

    private mutating func switchBack(_ result: inout Decision, reason: String) {
        state = .fallback
        noteCarrier(reason: reason)
        staleSwitchback = false
        switchbacks += 1
        result.event = .switchback
    }

    /// The headset engine failed for good. Returns the event when the built-in carries on
    /// (nil: nothing else can carry the dictation).
    public mutating func headsetFailed() -> Event? {
        guard builtinAlive else { return nil }
        var result = Decision()
        switch state {
        case .builtinOnly:
            fallbackReason = "headset_engine_failed"
            fallBack(&result)
        case .switched: switchBack(&result, reason: "headset_engine_failed")
        case .fallback: return .fallback
        case .off, .builtinSole: return nil
        }
        return result.event
    }

    /// v1.8 (L2): the health clock found the carrying built-in dead or transport-silent and the
    /// headset fresh with signal: the headset carries (either direction; `.fallback` no longer latches).
    public mutating func takeOver(reason: String = "health") {
        guard state == .builtinOnly || state == .fallback else { return }
        state = .switched
        noteCarrier(reason: reason)
        staleSwitchback = false
        if bridgeMs == nil, let tap = tapTime, let last = lastHeadsetEnd { bridgeMs = max(0, Int(((last - tap) * 1000).rounded())) }
    }

    /// v1.8 (L2): the carrying headset went stale or transport-silent on the health clock and a
    /// fresh built-in takes over. A stale (not zero) headset may take over again when it returns.
    public mutating func headsetStalled(stale: Bool, reason: String = "health") {
        guard canSwitchBack else { return }
        var result = Decision()
        switchBack(&result, reason: reason)
        staleSwitchback = stale
    }

    /// v1.8: the built-in died mid-dictation (stale, drift, device lost). Only its liveness
    /// changes: the carrier changes only through `takeOver()` to a source the health clock
    /// found fresh with signal (otherwise the deadline ends the dictation).
    public mutating func builtinDied() {
        builtinAlive = false
    }
    public var builtinIsAlive: Bool { builtinAlive }

    /// The headset carries and the built-in could take over again.
    public var canSwitchBack: Bool { state == .switched && builtinAlive }
    public var fedThroughTime: TimeInterval? { fedThrough }
    public var isRecording: Bool { recordingStart != nil }

    /// v1.13 (L3): headset history frames the owner fed ahead of a takeover buffer (a leading headset).
    public mutating func resumedHeadset(through end: TimeInterval) {
        fedThrough = max(fedThrough ?? end, end)
    }

    /// Standby built-in frames that continue the dictation exactly at the switchback.
    public mutating func resumedBuiltin(frames: Int, through end: TimeInterval) {
        fedThrough = max(fedThrough ?? end, end)
        builtinFrames += frames
    }

    /// The owner restarted the headset engine (H2); later signal marks the retry a success.
    public mutating func headsetRestarted(started: Bool = true) {
        restart?.restarted = started
        restart?.failed = !started
        headsetSignalFrames = 0
    }

    /// Returns the release effect only if the bridge still owns the built-in input.
    @discardableResult public mutating func cancel() -> Bool {
        let release = state == .builtinOnly || state == .fallback || state == .builtinSole
        state = .off
        epoch = CaptureEpoch()
        recordingStart = nil
        tapTime = nil
        fedThrough = nil
        builtinAlive = false
        restart = nil
        switchbacks = 0
        headsetRetakes = 0
        staleSwitchback = false
        return release
    }

    /// Failure of the optional bridge never prevents normal headset capture.
    public mutating func builtinFailed() {
        builtinAlive = false
        switch state {
        case .builtinOnly:
            state = .switched
            bridgeSource = "none"
            skipReason = "builtin_start_failed"
        case .fallback:
            // Nothing else can carry the dictation: the headset, even silent, is the source again.
            state = .switched
            skipReason = "builtin_failed_after_fallback"
        default: break
        }
        noteCarrier(reason: "builtin_failed")
    }
}

/// H2: at most one clean headset restart per dictation; `result` is the timeline value.
/// v1.11 L4: a restart that was requested but never ran (coalesced into another recovery,
/// skipped, or still queued at the end) is `skipped` — R4's `still_silent` came from one, on a
/// dictation the headset carried for 14 s.
public struct HeadsetRestartState: Equatable, Sendable {
    public var restarted = false
    public var failed = false
    public var signalAfter = false
    public var result: String { failed ? "failed" : !restarted ? "skipped" : signalAfter ? "signal" : "still_silent" }
}
