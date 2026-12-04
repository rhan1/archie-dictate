import AVFoundation
import DictateCore

/// AVAudioEngine capture of the default input (the headset), plus — when the default input is
/// Bluetooth — the built-in microphone as an owned raw AUHAL (v1.8 L1, `BuiltinCaptureUnit`),
/// converted live to 24 kHz mono pcm16 (the rate the batch STT fallbacks receive) and kept in
/// memory only. Nothing is ever written to disk.
///
/// v1.8: an independent 100 ms health clock (L2) watches every carrying source and ends a
/// dictation that hears nothing with `mic_dead`; one Bluetooth recovery episode (L3) admits
/// every headset restart; PCM leaves the state lock in sequence order (GPT-6 B1).
/// Capture purpose, also written as `kind=` on the session-end line.
/// `.conversation` opts the built-in input into Apple voice processing; dictation does not.
public enum CaptureKind: String, Sendable { case dictation, conversation }

public enum ConversationCaptureState: Sendable, Equatable {
    case routeChangePending(generation: UInt64)
    case routeSettled(generation: UInt64, voiceProcessing: String)
}

public final class AudioRecorder: CaptureEngine {
    /// Set before capture. Dictation retains its historical full recording by default.
    public var retainsCapturedSamples = true
    public var conversationVoiceProcessingEnabled = true
    public var onConversationCaptureState: ((ConversationCaptureState) -> Void)? {
        get { lock.withLock { conversationStateHandler } }
        set { lock.withLock { conversationStateHandler = newValue } }
    }
    private var conversationStateHandler: ((ConversationCaptureState) -> Void)?
    private var conversationRouteWatch: AnyObject?
    private var observedRoute: String?
    private var routeGeneration: UInt64 = 0
    private var appliedRouteGeneration: UInt64 = 0
    private var routeApplying = false
    /// 1.29: the input the current conversation engine was activated on (ID + full UID, recorded only when the
    /// engine's own read-back agreed), and how many consecutive applies restarted that engine in place.
    /// Cleared by `stop()`, by every engine disposal (`teardownEngine`) and by any non-eligible activation.
    private var boundInput: ConversationRouteReplacement.Bound?
    private var inPlaceApplies = 0
    /// 1.29 (diagnostics/tests): the last engine-arm apply's `conv_apply=` line ("none": no apply yet).
    private var lastConversationApply = "none"
    var conversationApplyNote: String { lock.withLock { lastConversationApply } }
    /// 1.29.2 D1 (diagnostics/tests, like `conversationApplyNote`): this recorder's last `headset_restart=1 path=…`
    /// line, and how many restarts ran, `headset_restart_error=` lines it wrote and dictation restart requests it made.
    private var lastHeadsetRestart = "none"
    private var headsetRestartCounts = (restarts: 0, errors: 0, requests: 0)
    var headsetRestartNote: String { lock.withLock { lastHeadsetRestart } }
    var headsetRestartDiagnostics: (restarts: Int, errors: Int, requests: Int) { lock.withLock { headsetRestartCounts } }
    /// 1.29.3 recorder-local copies of retap notes; concurrent suites never share a note sink.
    private var retapNotes: [String] = []
    private var retapErrors: [(domain: String, code: Int)] = []
    var retapErrorDiagnostics: [(domain: String, code: Int)] { lock.withLock { retapErrors } }
    var retapDiagnostics: [String] { lock.withLock { retapNotes } }
    private func noteRetap(_ line: String) {
        lock.withLock { retapNotes.append(line) }
        AppController.note(line)
    }
    private func noteRetapError(_ error: Error) {
        let native = error as NSError
        lock.withLock { retapErrors.append((native.domain, native.code)) }
        noteRetap("config_retap_error=\(native)")
    }
    /// 1.29 test seam: nil in production (this recorder's AVAudioEngine).
    var offlineConversationEngine: OfflineConversationEngine?
    /// 1.29.8 test seam (false in production): the engine arm's `start(device:)` runs on the offline fake, whose running state is `isRunning`.
    var offlineEngineArmStarts = false
    private var failureReported = false
    private var keptFrameCount = 0
    /// Eight queued 100 ms callbacks plus one partial batch. 62.7.1 B3 F2: an overflow drops the OLDEST
    /// queued audio and capture continues; it is never a capture failure (was terminal `capture_overrun`).
    static let maximumPendingFrames = 21_600
    private var overrunDropped = 0
    var overrunDroppedFrames: Int { lock.withLock { overrunDropped } }
    var retainedFrameCount: Int { lock.withLock { samples.count } }
    var pendingFrameCount: Int { lock.withLock { pendingPCM.count + delivery.pendingCount * Self.chunkSamples } }

    public static let sampleRate: Double = 24_000
    /// 100 ms of pcm16 per streamed chunk (v1.1 A1).
    public static let chunkSamples = 2_400

    /// Called on the main queue with the mean level of each nonempty 150 ms batch.
    public var onLevel: ((Double) -> Void)?
    /// Called with each 100 ms pcm16 chunk in order, outside the recorder's state lock, and once
    /// more from `stop()` with the remainder. Must be thread-safe; it may call back into the recorder.
    public var onPCMChunk: (([Int16]) -> Void)? {
        get { lock.withLock { pcmCallback } }
        set { lock.withLock { pcmCallback = newValue } }
    }
    private var pcmCallback: (([Int16]) -> Void)?
    /// 1.29.17 M8: the epoch `stop()` is flushing — chunks it admitted before the stop still reach their own session, in order.
    private var flushEpoch: CaptureEpoch?
    /// Fix pass (Fable M8-a, Codex): the built-in conversation chunks' tap fence, when they were verified at stop.
    private var flushBuiltinTap: CaptureEpoch?
    /// 1.29.12 (Archie 62.8.3): DISPLAY ONLY — the pcm16 frames the IO buffers kept, at least 32 ms at a time (the
    /// built-in unit's 256-frame buffers three at a time; an AVAudioEngine tap's ≈ 100 ms one each), for a meter that
    /// need not wait for a 100 ms chunk. Never the transcribers'
    /// audio: chunks, their size and order are unchanged. In order, on a private serial queue; nil = no copy made.
    public var onDisplayPCM: (([Int16]) -> Void)? {
        get { lock.withLock { displayCallback } }
        set { lock.withLock { displayCallback = newValue } }
    }
    private var displayCallback: (([Int16]) -> Void)?
    private let displayQueue = DispatchQueue(label: "dictate.display-pcm", qos: .userInteractive)
    /// Shorter IO buffers (the built-in unit's 256) are handed over in ≥ 768-frame (32 ms) batches: one hop per
    /// 10.7 ms buffer cost ×1.9 the meter's CPU (archie-6283 `logs/cpu4.log`); a 100 ms tap goes one per buffer.
    static let displayMinimumFrames = 768
    private var displayPending: [Int16] = []
    private var displayPendingFence: (CaptureEpoch, CaptureEpoch)?
    private var pendingPCM: [Int16] = []
    private let delivery = OrderedDelivery<[Int16]>()

    /// What the capture did, for the per-dictation stderr timeline.
    public struct CaptureStats {
        public var device = ""
        public var startFormat = ""
        public var voiceProcessing = "off"
        /// 1.29.21 (archie-62822 Item 1): this capture's VP attempt was refused or abandoned; it is never retried.
        var voiceProcessingGivenUp = false
        public var engineStartMs = 0
        public var firstBufferMs: Int?
        public var formatChanges = 0
        public var configChanges = 0
        public var bridgeMs: Int?
        public var bridgeSource = "none"
        public var bridgeReason: String?
        /// Second tap → first kept frames (0 when the first-tap ring already held them).
        public var tap2ToFirstKeptMs: Int?
        /// v1.7: the headset went digital-zero mid-dictation and the built-in took over again.
        public var bridgeSwitchback = 0
        /// v1.7: the one headset restart's result (`signal` | `still_silent`), when one ran.
        /// v1.11 (L4): `skipped` when it was requested but never ran.
        public var headsetRestart: String?
        /// v1.8: kept sample-time intervals (ms from the recording boundary) and speech sections.
        public var captureIntervals = "none"
        public var speechSections = 0
        public var recordingMs = 0
        public var builtinFramesAfterFallback = 0
        public var builtinBackend: String?
        /// v1.10 (L1): the engine operations this dictation performed on the headset, and the
        /// ones the hands-off window held back (`HeadsetIOGuard`).
        public var ioOps = HeadsetIOGuard(bluetooth: false).note
        public var ioHeld = HeadsetIOGuard(bluetooth: false).heldNote
        /// v1.11 (L4): the carrying source over time (`builtin:0-1106,headset:1106-15110`, ms from
        /// the second tap) and the ms the Bluetooth headset carried.
        public var carrier = "none"
        public var headsetCarriedMs = 0
        /// v1.11 (L4): `capture_intervals` hit CaptureEvidence's cap; its last interval absorbed the
        /// rest, so it is not coverage.
        public var captureIntervalsTruncated = false
        /// v1.11 (L2): the session's kind (the recorder's `kind` when it stopped).
        public var kind: CaptureKind = .dictation
        /// v1.12 (L1): exact per-frame source runs (`carrier_frames=`; gaps shown), and the lease.
        public var carrierFrames = "carrier_frames=none"
        public var lease = "lease=-"
        /// v1.12 (L3): the A/B instrumentation, identical in both headset arms.
        public var instrumentation = CaptureInstrumentation().note(boundary: nil)
        /// v1.28 (B1): the start found HFP up less than `HeadsetIOGuard.warmAfter` (cold-on-HFP; the timeline's
        /// `warm=0 reason=transient`).
        public var transientHFP = false
        /// v1.28 FR3-D: `bt_route=<cold|warm|transient> since_release_ms=<n|none>` for a Bluetooth capture (timeline).
        public var btRoute: String?
        public init() {}

        /// The capture part of the session-end line (counts only), shared by Dictate and hosts:
        /// `kind=… recording_ms=… capture_intervals=… [capture_intervals_truncated=1] speech_sections=…
        /// builtin_frames_after_fallback=… [builtin_backend=…] carrier=… headset_carried_ms=… io_ops=… io_held=…`.
        /// Shared with AppController's timeline and a hosted conversation's
        /// session-end line, so the first live session exposes the same clock
        /// fields beside the actual native processing state.
        public var startupFields: String {
            "engine_start_ms=\(engineStartMs) first_buffer_ms=\(firstBufferMs.map(String.init) ?? "-") voice_processing=\(voiceProcessing)"
        }

        public var sessionEndFields: String {
            var line = "kind=\(kind.rawValue) recording_ms=\(recordingMs) capture_intervals=\(captureIntervals)"
            if captureIntervalsTruncated { line += " capture_intervals_truncated=1" }
            line += " speech_sections=\(speechSections) builtin_frames_after_fallback=\(builtinFramesAfterFallback)"
            if let backend = builtinBackend { line += " builtin_backend=\(backend)" }
            line += " carrier=\(carrier) headset_carried_ms=\(headsetCarriedMs)"
            // v1.12: the split io_ops / obligations, exact frame runs, the lease and the A/B fields.
            // C1: the startup clock + voice-processing state go LAST, so the frozen host-contract
            // adjacency `… carrier=… headset_carried_ms=… io_ops=…` (HostContractTests) is unchanged.
            return line + " \(ioOps) \(ioHeld) \(carrierFrames) \(lease) \(instrumentation) \(startupFields)"
        }
    }
    /// Set by a host before `startAsync`. Conversation requests Apple AEC on a
    /// built-in, non-Bluetooth route. Dictation keeps its existing levels and IO.
    public var kind: CaptureKind {
        get { lock.withLock { captureKind } }
        set { lock.withLock { captureKind = newValue } }
    }
    private var captureKind: CaptureKind = .dictation
    private var voiceProcessingStartInFlight = false
    private var voiceProcessingStartDeadline: TimeInterval?, voiceProcessingStartEpoch: CaptureEpoch?
    private var abandonedVoiceProcessingStartValue = false
    /// Sticky for this recorder: a host must retire it after an overdue start is abandoned.
    public var abandonedVoiceProcessingStart: Bool { lock.withLock { abandonedVoiceProcessingStartValue } }
    public private(set) var stats = CaptureStats()
    /// Called on the main queue when the first headset buffer arrives after `start()`
    /// (a Bluetooth headset can take ~1.6 s to deliver it).
    public var onFirstBuffer: (() -> Void)?
    /// v1.8: why capture ended on its own (`mic_dead` from the health clock, or an engine failure).
    public var onCaptureFailure: ((CaptureFailure) -> Void)?
    public var isRunning: Bool {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            return isBuiltinConversationRunning
        }
        let state = lock.withLock { (captureRunning, engine, restarting && restartEpoch === engineEpoch,
                                     headsetUnitActive ? headsetUnit : nil) }
        if state.2 { return true }    // H2: this dictation's headset restart is in flight
        if let unit = state.3 { return state.0 && unit.isRunning }
        if offlineEngineArmStarts, let offline = offlineConversationEngine { return state.0 && offline.native().isRunning() == true }
        return state.0 && ((try? captureObjC { state.1?.isRunning ?? false }) ?? false)
    }
    public var isAllocated: Bool { lock.withLock { engine != nil || builtinActive || headsetUnitActive } }
    /// A short dictation can finish through the bridge while headset startup is
    /// still in flight; its captured samples are already in the shared pipeline.
    public var bridgeHasAudio: Bool {
        lock.withLock { feed.bridge.bridgeSource.hasPrefix("builtin") && keptFrameCount > 0 }
    }
    private var captureRunning = false
    private var startedAt = DispatchTime.now()
    private var recording = false
    private var configObserver: NSObjectProtocol?

    private var engine: AVAudioEngine?
    private var engineIdentity = CaptureEpoch()
    private var tapInstalled = false
    private var selectedDevice: MicChoice = .default
    private let engineQueue = DispatchQueue(label: "dictate.capture.engine")
    private var engineEpoch = CaptureEpoch()
    private var tapEpoch = CaptureEpoch()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    /// The engine arm's native-call boundary for headset conversion (test seams nil in production).
    let headsetNative = HeadsetNativeBoundary()
    private var meter = WisprLevel() // persists for this app-lifetime recorder
    private var levelTimer: DispatchSourceTimer?

    // v1.8 L1: the owned built-in unit, on its own serial queue (replaced when that queue wedges).
    private var builtin: BuiltinCapture
    private let makeBuiltin: () -> BuiltinCapture
    private var builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
    private var builtinActive = false
    private var builtinDriftNoted = false
    /// v1.27 (B1): this session already replaced a lost/drifted built-in once.
    private var builtinRebuilt = false
    /// v1.27 (B1): the last device read-back was unreadable (logged once per streak).
    private var builtinUnreadable = false
    /// v1.27 FR1-C: queues of built-in units replaced under this lease; the built-in part of the release
    /// is acknowledged only after each of their queued teardowns completed.
    private var retiredBuiltinQueues: [DispatchQueue] = []
    // Arbitration, health and the first-tap pre-roll ring, serialized by `lock`.
    private var feed = CaptureFeed()
    private var bridgeConfigured = false
    private var watch = CaptureExecutorWatch()
    private var builtinWatch = CaptureExecutorWatch()
    /// Built-in setup finishes before the headset start triggers its Bluetooth
    /// profile switch (D-b); a stuck setup never delays the headset longer.
    static let builtinSetupWait: TimeInterval = 0.25
    private var captureBoundary: TimeInterval?
    // v1.8 L2: the health clock (never driven by tap callbacks).
    private let healthQueue = DispatchQueue(label: "dictate.capture.health")
    private var healthTimer: DispatchSourceTimer?
    // H1: one same-session VP → plain replacement; health pauses while it is on the executor.
    private var voiceProcessingFallbackPending = false
    /// 1.29.21 (Item 1): when the health clock abandons the eligible VP attempt (nil: none pending). Under `lock`.
    private var voiceProcessingDeadline: TimeInterval?
    private var voiceProcessingBufferDeadline: TimeInterval?
    // v1.8 L3: one recovery episode per dictation, across engine replacements (state under `lock`).
    private var episode = BluetoothRecoveryEpisode(bluetooth: false)
    /// v1.10 (L1): this dictation's engine operations and the hands-off window (state under `lock`).
    private var ioGuard = HeadsetIOGuard(bluetooth: false)
    /// The headset device the dictation started on: the busy check polls it, never a re-resolved default.
    private var headsetDevice: AudioDeviceID?
    /// BT1 (v1.19): this Bluetooth dictation's default-input watch (released by `stop()`), and whether
    /// the default input left the headset and the built-in took over (nothing re-opens the old device).
    private var defaultInputWatch: AnyObject?
    private var inputMoved = false
    private var restarting = false
    private var restartEpoch = CaptureEpoch()
    /// L3: the admitted attempt being verified (frames within 1 s), bound to its own token.
    /// v1.9: `firstSignal` = the first buffer with signal; zeros alone settle as `silent_frames`.
    /// v1.12 (L2): `firstSignal` = when SUSTAINED usable signal was reached (`SustainedSignal`).
    private struct Verification {
        let token: CaptureEpoch
        let since: TimeInterval
        /// v1.28 FR1-A: which attempt is verified (a restart answers a coalesced escalation; a re-attach does not).
        var path: RecoveryPath = .configuration
        var firstFrame: TimeInterval?
        var firstSignal: TimeInterval?
        var signal = SustainedSignal()
    }
    private var verifying: Verification?
    /// A lifecycle retry the episode queued: `start()` begins it when the lifecycle runs it.
    private var lifecycleAttemptPending = false
    /// 62.7.7 Fix 1: when this capture's Bluetooth headset IO last started (nil: none running of ours).
    private var headsetIOStartedAt: TimeInterval?

    // v1.12 (L1): the session-scoped capture lease (state under `lock`).
    private let broker: CaptureLeaseBroker
    private var lease: CaptureLease?
    /// The engine epoch the lease was granted for (a stale start never reuses it).
    private var leaseEpoch: CaptureEpoch?
    private var lastReleased: CaptureLease?
    /// v1.28 (B1): uptime at which this recorder last released a Bluetooth capture (the HFP link it held then
    /// drops back to A2DP over the next ~1 s). The route probe cannot tell since when HFP is up; this is the criterion.
    /// FR1-B: stamped when that session's headset client COMPLETED its teardown (not at `stop()`'s entry), before
    /// the broker hears the release, by the lease's serial (a late completion of an older lease never overwrites).
    private var lastBluetoothReleaseAt: TimeInterval?
    private var lastBluetoothReleaseSerial = Int.min
    /// v1.28 FR1-B (diagnostics/tests): the last start's classification, `warm=<0|1> route=<…> since_release_ms=<n|->`.
    private var lastClassification = "none"
    var classificationNote: String { lock.withLock { lastClassification } }
    /// v1.28 FR3-D: this capture's `bt_route=<cold|warm|transient> since_release_ms=<n|none>` (nil: not Bluetooth).
    private var startRouteNote: String?
    // v1.12 (L3): the headset client arm, and the A/B instrumentation (state under `lock`).
    public let headsetBackend: HeadsetBackend
    private let makeHeadset: () -> HeadsetCapture
    private var headsetUnit: HeadsetCapture?
    private var headsetUnitActive = false
    private var instrumentation = CaptureInstrumentation()
    private let route: CaptureRouteProbe

    public convenience init() { self.init(builtin: { BuiltinCaptureUnit() }) }
    /// v1.12 (L3): a host choosing the headset arm explicitly (`DICTATE_HEADSET_BACKEND` otherwise).
    public convenience init(headsetBackend: HeadsetBackend) {
        self.init(builtin: { BuiltinCaptureUnit() }, backend: headsetBackend)
    }
    init(builtin make: @escaping () -> BuiltinCapture,
         headset makeHeadset: @escaping () -> HeadsetCapture = { HeadsetCaptureUnit() },
         backend: HeadsetBackend = .choose(), broker: CaptureLeaseBroker = .shared,
         route: CaptureRouteProbe = .system) {
        makeBuiltin = make
        builtin = make()
        self.makeHeadset = makeHeadset
        headsetBackend = backend
        self.broker = broker
        self.route = route
    }

    /// v1.12 (L1): the live session's lease (nil when idle).
    public var currentLease: CaptureLease? { lock.withLock { lease } }

    /// v1.12 (L1): awaits the hardware release of the last stopped session — `.released` once the
    /// built-in unit and the headset client acknowledged teardown, `.quarantined` if they never
    /// did (nil: nothing was ever released). `stop()` returns before this.
    public func awaitRelease() async -> CaptureLease.State? {
        guard let last = lock.withLock({ lastReleased }) else { return nil }
        return await last.settled()
    }

    /// Runs on the headset executor, and starts the built-in unit on its own queue BEFORE the
    /// potentially blocking Bluetooth profile transition (first ⌥ tap).
    /// 1.29.4 (H): `initialStart` = the capture's own start (`start(device:)`), never a route apply or retry.
    private func configureBridge(device: MicChoice, epoch: CaptureEpoch, initialStart: Bool = false) {
        guard lock.withLock({ !bridgeConfigured }) else { return }
        let eligibility = device == .default ? route.eligibility() : nil
        let bluetooth = eligibility?.0 == .bluetooth
        // 1.29.21 (archie-62822 Item 1): a VP-eligible conversation on the Mac mic is carried by the built-in unit while
        // the engine attempts voice processing (refused, hung or up). Headset routes and dictation never get here.
        // (Read before `start` resets stats: never gate on this capture's VP verdict here.)
        let voiceProcessing = eligibility?.0 == .builtin && kind == .conversation && conversationVoiceProcessingEnabled
            && route.outputIsBluetooth() == false
        let startupPolicy = Self.startupPolicy(initialStart: initialStart, bluetooth: bluetooth)
        let headset = bluetooth ? route.defaultInput() : nil
        let headsetUID = headset.flatMap(route.uid)
        // v1.13 (L2): the voice link was already up before this dictation's client started.
        // v1.28 (B1): … and up long enough to be a warm route — HFP found within `HeadsetIOGuard.warmAfter` of our
        // previous Bluetooth capture's release is that capture's link collapsing back to A2DP (cold-on-HFP).
        let hfp = bluetooth && route.hfpAlready()
        let sinceRelease = lock.withLock { lastBluetoothReleaseAt }.map { ProcessInfo.processInfo.systemUptime - $0 }
        let startRoute: HeadsetIOGuard.StartRoute = bluetooth ? HeadsetIOGuard.startRoute(hfp: hfp, sinceRelease: sinceRelease) : .cold
        let warmRoute = startRoute == .warm
        lock.withLock {
            // v1.28 FR3-D: every Bluetooth start's criterion goes on the timeline (`bt_route=… since_release_ms=…`).
            startRouteNote = bluetooth ? "bt_route=\(startRoute.rawValue) since_release_ms="
                + (sinceRelease.map { String(Int(($0 * 1000).rounded())) } ?? "none") : nil
            lastClassification = "warm=\(warmRoute ? 1 : 0) route=\(startRoute.rawValue) since_release_ms="
                + (sinceRelease.map { String(Int(($0 * 1000).rounded())) } ?? "-")
        }
        if startRoute == .transient {
            AppController.note("bt_start=\(hfp ? "hfp" : "not_hfp") warm=0 reason=transient since_release_ms=\(Int(((sinceRelease ?? 0) * 1000).rounded()))")
        }
        var abandonedMs: Int?
        let unit: BuiltinCapture? = lock.withLock {
            guard engineEpoch === epoch else { return nil }
            if let busy = builtinWedgedMsLocked() {
                abandonedMs = busy
                builtin = makeBuiltin()
                builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
                builtinWatch = CaptureExecutorWatch()
            }
            bridgeConfigured = true
            feed.start(defaultInput: eligibility?.0 ?? .other, hasBuiltin: eligibility?.1 ?? false, epoch: epoch,
                       startupPolicy: startupPolicy, voiceProcessing: voiceProcessing)
            episode = BluetoothRecoveryEpisode(bluetooth: bluetooth)
            ioGuard = HeadsetIOGuard(bluetooth: bluetooth, warmRoute: warmRoute, transientRoute: startRoute == .transient)
            if warmRoute { feed.setWarmRoute() }
            headsetDevice = headset
            inputMoved = false
            instrumentation = CaptureInstrumentation(backend: headsetUnitArm(device: device, bluetooth: bluetooth) ? .auhal : .engine)
            instrumentation.routeUID = headsetUID
            builtinDriftNoted = false
            builtinRebuilt = false
            builtinUnreadable = false
            if let captureBoundary { _ = feed.recordingStarted(at: captureBoundary) }
            guard feed.bridge.state == .builtinOnly else { return nil }
            // v1.12 (L1): the lease waits for this unit's teardown acknowledgement.
            guard lease?.started(.builtin) == true else { return nil }
            // v1.27 (B1): the built-in's health grace starts when its start returns (startBuiltin).
            builtinActive = true
            return builtin
        }
        if kind == .conversation {
            if lock.withLock({ conversationRouteWatch == nil }) { installConversationRouteWatch(epoch: epoch) }
        } else if bluetooth, let headset {
            watchDefaultInput(headset: headset, epoch: epoch)
        }
        if let abandonedMs { AppController.note("bridge_abandoned=1 busy_ms=\(abandonedMs)") }
        guard let unit else {
            let reason = lock.withLock { engineEpoch === epoch ? feed.bridge.skipReason : nil }
            if let reason { AppController.note("bridge_src=none reason=\(reason)") }
            return
        }
        if voiceProcessing { AppController.note("bridge_src=builtin reason=vp_start") }   // fix pass: before its first frame
        let ready = startBuiltin(unit, epoch: epoch, queue: lock.withLock { builtinQueue })
        _ = ready.wait(timeout: .now() + Self.builtinSetupWait)
    }

    /// Starts `unit` on `queue` for `epoch`; signals when the start returned (or was skipped).
    /// v1.27 (B1): the built-in joins the health clock only when its own start has returned.
    private func startBuiltin(_ unit: BuiltinCapture, epoch: CaptureEpoch, queue: DispatchQueue) -> DispatchSemaphore {
        // v1.12 (L1): per-callback identity — the unit stamps every callback with the epoch it was
        // started for; a reused unit's late callback from an earlier session never enters this one.
        // v1.27 FR1-B/E: and only the CURRENT unit (identity, checked under the recorder lock) — a replaced
        // unit's late frames never enter the dictation; the unit is captured weakly (no retain cycle).
        unit.onFrames = { [weak self, weak unit] chunk, time, stamped in
            guard stamped === epoch, let unit else { return }
            self?.acceptConverted(chunk, at: time, source: .builtin, epoch: epoch, builtinUnit: unit)
        }
        unit.onDeviceLost = { [weak self, weak unit] _ in
            guard let unit else { return }
            self?.builtinLost(unit, epoch: epoch)
        }
        let ready = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            guard let self else { ready.signal(); return }
            self.lock.withLock { if self.builtinQueue === queue { self.builtinWatch.began(at: ProcessInfo.processInfo.systemUptime) } }
            defer { self.lock.withLock { if self.builtinQueue === queue { self.builtinWatch.ended() } } }
            guard self.lock.withLock({ self.engineEpoch === epoch }) else { ready.signal(); return }
            do {
                try unit.start(epoch: epoch)
                let id = unit.expectedDeviceID.map(String.init) ?? "?"
                AppController.note("builtin_backend=\(unit.backend) device=\(id) \(unit.deviceCheck()?.note ?? "bridge_device_check=unreadable")")
                let current = self.lock.withLock { () -> Bool in
                    guard self.engineEpoch === epoch, self.builtinActive, self.builtin === unit else { return false }
                    self.feed.sourceStarted(.builtin, at: ProcessInfo.processInfo.systemUptime)
                    return true
                }
                // stop() (or a later rebuild) may have run while the unit was starting.
                if !current { unit.stop(epoch: epoch) }
            } catch {
                // v1.27 FR1-B: a replaced unit's failed start only concerns that unit.
                if self.lock.withLock({ self.builtin === unit }) { self.bridgeFailed(epoch: epoch, error: error) }
                else { unit.stop(epoch: epoch) }
            }
            ready.signal()
        }
        return ready
    }

    /// v1.27 (B1): the built-in's device disappeared (listener). Rebuilt once while the headset is
    /// still starting; otherwise (and the second time) dead, as in v1.8.
    private func builtinLost(_ unit: BuiltinCapture, epoch: CaptureEpoch) {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            builtinConversationProblem(unit, reason: .lost, epoch: epoch)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        var retired = false
        let replace: BuiltinReplacement? = lock.withLock {
            guard engineEpoch === epoch else { return nil }
            // v1.27 FR1-B: a replaced unit's late device-lost never touches its replacement.
            guard builtin === unit else { retired = true; return nil }
            guard builtinActive else { feed.deviceProblem(.builtin, .lost); return nil }
            switch BuiltinWatch.judge(problem: .lost, headsetStarting: feed.health.headsetStarting(at: now), rebuilt: builtinRebuilt) {
            case .rebuild: return prepareBuiltinRebuildLocked()
            default: feed.deviceProblem(.builtin, .lost); return nil
            }
        }
        if retired { return }
        AppController.note("bridge_device_check=lost")
        if let replace { rebuildBuiltin(replace, reason: .lost, epoch: epoch) }
    }

    /// v1.27 (B1): the lost unit and its queue, and the new unit with its own queue.
    private typealias BuiltinReplacement = (old: BuiltinCapture, oldQueue: DispatchQueue, new: BuiltinCapture, queue: DispatchQueue)

    /// v1.27 (B1): replaces the current built-in with a new unit on a fresh queue (same epoch). Caller holds `lock`.
    private func prepareBuiltinRebuildLocked() -> BuiltinReplacement {
        builtinRebuilt = true
        builtinUnreadable = false
        let old = (builtin, builtinQueue)
        retiredBuiltinQueues.append(builtinQueue)
        builtin = makeBuiltin()
        builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
        builtinWatch = CaptureExecutorWatch()
        feed.builtinRestarting()
        return (old.0, old.1, builtin, builtinQueue)
    }

    private func rebuildBuiltin(_ replace: BuiltinReplacement,
                                reason: CaptureHealth.Problem, epoch: CaptureEpoch) {
        AppController.note("builtin_rebuilt=1 reason=\(reason.rawValue)")
        if replace.old !== replace.new { stopBuiltinUnit(replace.old, queue: replace.oldQueue, epoch: epoch) }
        _ = startBuiltin(replace.new, epoch: epoch, queue: replace.queue)
    }

    /// v1.27 (B1): `CaptureHealth.failAfter` does not elapse while the headset's start/re-attach runs.
    /// 1.29.4 (H): the return time (health's host clock) bounds a non-Bluetooth capture's startup grace.
    private func headsetStartInFlight<T>(epoch: CaptureEpoch, _ body: () throws -> T) rethrows -> T {
        lock.withLock { if engineEpoch === epoch { feed.headsetStart(inFlight: true) } }
        defer {
            let returned = ProcessInfo.processInfo.systemUptime
            lock.withLock { if engineEpoch === epoch { feed.headsetStart(inFlight: false, at: returned) } }
        }
        return try body()
    }

    /// 1.29.4 (H): a non-Bluetooth input's own start gets the startup grace (dictation and conversation alike);
    /// Bluetooth keeps v1.27's rule, and a route apply/retry never gets a new one.
    static func startupPolicy(initialStart: Bool, bluetooth: Bool) -> CaptureHealth.StartupPolicy {
        initialStart && !bluetooth ? .nonBluetoothGrace : .standard
    }


    private func installConversationRouteWatch(epoch: CaptureEpoch) {
        let leaseToken = lock.withLock { lease?.token }
        let fingerprint = route.effectiveRoute()
        lock.withLock { if observedRoute == nil { observedRoute = fingerprint } }
        let token = route.watchConversationRoute { [weak self] in
            self?.onExecutor { [weak self] in
                guard let self else { return }
                let engineStopped = self.lock.withLock { self.engine }.map { engine in
                    !((try? captureObjC { engine.isRunning }) ?? false)
                } ?? false
                self.observeConversationRoute(leaseToken: leaseToken, invalidated: engineStopped)
            }
        }
        let old: AnyObject? = lock.withLock {
            guard engineEpoch === epoch, lease?.token === leaseToken else { return token }
            defer { conversationRouteWatch = token }
            return conversationRouteWatch
        }
        withExtendedLifetime(old) {}
    }

    /// One effective route generation coalesces default/device/format notification bursts.
    func observeConversationRoute(epoch: CaptureEpoch? = nil, leaseToken: CaptureEpoch? = nil, invalidated: Bool = false) {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            observeBuiltinConversationRoute(epoch: epoch, leaseToken: leaseToken)
            return
        }
        let fingerprint = route.effectiveRoute()
        let state: ConversationCaptureState? = lock.withLock {
            guard captureKind == .conversation, let lease, lease.isActive,
                  epoch == nil || engineEpoch === epoch,
                  leaseToken == nil || lease.token === leaseToken,
                  !routeApplying else { return nil }
            guard fingerprint != observedRoute || (invalidated && routeGeneration == appliedRouteGeneration) else { return nil }
            observedRoute = fingerprint
            // Coalesce multi-stage CoreAudio transition bursts into the one unapplied generation.
            guard routeGeneration == appliedRouteGeneration else { return nil }
            routeGeneration += 1
            tapEpoch = CaptureEpoch() // reject old-unit PCM as soon as the observation is admitted
            return .routeChangePending(generation: routeGeneration)
        }
        if let state { lock.withLock { conversationStateHandler }?(state) }
    }

    public func applyPendingConversationDeviceChange() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            onExecutor { [self] in
                do { continuation.resume(returning: try reconfigureConversationInput()) }
                catch { _ = stop(); continuation.resume(throwing: error) }
            }
        }
    }

    /// Runs on the input executor. No public start/stop and no broker reacquisition.
    /// The optional input factory is the same hardware-free boundary as offlineStartInput.
    func reconfigureConversationInput(at time: TimeInterval? = nil,
        make: ((CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit)? = nil) throws -> Bool {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            return try reconfigureBuiltinConversation(at: time)
        }
        let oldEpoch = lock.withLock { engineEpoch }
        let generation: UInt64? = try lock.withLock {
            guard captureKind == .conversation else { throw RecorderError.notConversation }
            guard lease?.isActive == true, routeGeneration != appliedRouteGeneration else { return nil }
            routeApplying = true
            return routeGeneration
        }
        guard let generation else { return false }
        defer { lock.withLock { routeApplying = false } }
        // Stop old built-in work on its own executor, and wait before replacing the feed/unit.
        let builtinStop: (BuiltinCapture, DispatchQueue)? = lock.withLock {
            guard builtinActive else { return nil }
            builtinActive = false
            return (builtin, builtinQueue)
        }
        if let (unit, queue) = builtinStop {
            let done = DispatchSemaphore(value: 0)
            queue.async { [weak self] in
                self?.lock.withLock { if self?.builtinQueue === queue { self?.builtinWatch.began(at: ProcessInfo.processInfo.systemUptime) } }
                unit.stop(epoch: oldEpoch)
                self?.lock.withLock { if self?.builtinQueue === queue { self?.builtinWatch.ended() } }
                done.signal()
            }
            guard done.wait(timeout: .now() + CaptureLeaseBroker.releaseWait) == .success else {
                throw RecorderError.routeTeardownPending
            }
        }
        // 1.29: the engine arm decides before any engine operation (one sample, on the executor, outside the lock).
        // A same-device Bluetooth apply keeps the engine and only removes its tap; anything else tears down as before.
        var plan: ConversationApplyPlan?
        if make == nil {
            let bluetooth = route.eligibility()?.0 == .bluetooth
            plan = headsetUnitArm(device: selectedDevice, bluetooth: bluetooth)
                ? ConversationApplyPlan(unitArm: true, bluetooth: bluetooth, generation: generation)
                : conversationApplyPlan(bluetooth: bluetooth, generation: generation)
        }
        if plan?.inPlace == true {
            do { try removeTapForInPlace() } catch {
                // Never retap a node whose tap removal failed: today's full rebuild, in this same apply.
                plan?.fallBack(reason: "remove_failed", error: error)
                teardownEngine()
            }
        } else {
            teardownEngine()
        }
        let keepsVoiceProcessing = plan?.inPlace == true
        let freshEpoch = CaptureEpoch()
        try lock.withLock {
            guard engineEpoch === oldEpoch, lease?.isActive == true else { throw CancellationError() }
            engineEpoch = freshEpoch
            leaseEpoch = freshEpoch // same physical broker token; only callback epoch changes
            bridgeConfigured = false
            // 1.29: an in-place restart keeps the engine, so its voice-processing verdict is still the truth.
            if !keepsVoiceProcessing { stats.voiceProcessing = "off" }
            stats.firstBufferMs = nil
            pendingPCM.removeAll(keepingCapacity: true)
            delivery.discardPending()
            // Keep the conversation boundary and frame counters; discard old resampler/feed tail.
        }
        let now = time ?? ProcessInfo.processInfo.systemUptime
        if let make {
            let input = route.eligibility()?.0 ?? .other
            lock.withLock {
                feed.start(defaultInput: input, hasBuiltin: true, epoch: freshEpoch)
                feed.sourceStarted(.headset, at: now)
                if let boundary = captureBoundary {
                    _ = feed.recordingStarted(at: boundary)
                    feed.restartInputHealth(at: now)
                } else {
                    _ = feed.recordingStarted(at: now)
                }
            }
            try startCaptureInput(now: { now }, make: make)
        } else if var applying = plan {
            let unitArm = applying.unitArm
            configureBridge(device: selectedDevice, epoch: freshEpoch)
            lock.withLock {
                if engineEpoch === freshEpoch {
                    feed.restartInputHealth(at: now)
                }
            }
            stats.device = selectedDevice == .builtIn ? "built-in" : unitArm ? (route.defaultInputName() ?? "unknown")
                : (engineNative.deviceName() ?? "unknown")
            guard lock.withLock({ lease?.started(.headset) == true && engineEpoch === freshEpoch }) else { throw CancellationError() }
            if unitArm {
                try startCaptureInput { _ in CaptureInputUnit(start: { try self.startHeadsetUnit(epoch: freshEpoch) }, dispose: {}) }
            } else if applying.inPlace {
                // 1.29: the same engine, its configuration observer kept; a throwing retap/start rebuilds as before.
                do {
                    try installConvertingTapAndStart(reconcilingStaleOutput: mayReconcileStaleOutput())
                    noteConversationApply(applying.note)
                } catch {
                    applying.fallBack(reason: "in_place_failed", error: error)
                    teardownEngine()                      // removes the partial tap and drops the engine
                    lock.withLock { if engineEpoch === freshEpoch { stats.voiceProcessing = "off" } }   // re-evaluated below
                    noteConversationApply(applying.note)
                    try rebuildEngineAndStart()
                }
            } else {
                noteConversationApply(applying.note)
                try rebuildEngineAndStart()
            }
            plan = applying
        }
        // 1.29: an eligible activation records the identity this engine may restart in place on (else nil).
        let binding = plan.flatMap { $0.unitArm ? nil : conversationActivationBinding(bluetooth: $0.bluetooth) }
        let settledRoute = route.effectiveRoute()
        let (handler, vp): (((ConversationCaptureState) -> Void)?, String) = try lock.withLock {
            guard engineEpoch === freshEpoch, lease?.isActive == true else { throw CancellationError() }
            captureRunning = true
            observedRoute = settledRoute
            appliedRouteGeneration = generation
            routeGeneration = generation
            if let plan {
                boundInput = binding
                inPlaceApplies = plan.inPlace ? inPlaceApplies + 1 : 0
            }
            return (conversationStateHandler, stats.voiceProcessing)
        }
        recording = true
        if make == nil, offlineConversationEngine == nil { startHealthClock(epoch: freshEpoch) }
        handler?(.routeSettled(generation: generation, voiceProcessing: vp))
        return true
    }

    /// 1.29: one engine-arm apply's decision and its inputs (for its one `conv_apply=` line).
    private struct ConversationApplyPlan {
        let unitArm: Bool
        let bluetooth: Bool
        let generation: UInt64
        var decision: ConversationRouteReplacement.Decision = .rebuild(reason: "unit_arm")
        var bound: ConversationRouteReplacement.Bound?
        var observed: ConversationRouteReplacement.Bound?
        var engineDevice: AudioDeviceID?
        var engineRunning: Bool?
        var consecutive = 0
        var error: String?

        init(unitArm: Bool, bluetooth: Bool, generation: UInt64) {
            self.unitArm = unitArm
            self.bluetooth = bluetooth
            self.generation = generation
        }

        var inPlace: Bool { decision == .inPlace }
        /// The in-place attempt failed: today's rebuild takes over in the same apply.
        mutating func fallBack(reason: String, error: Error) {
            let e = error as NSError
            decision = .rebuild(reason: reason)
            self.error = "\(e.domain):\(e.code)"
        }
        var note: String {
            let reason: String
            switch decision {
            case .inPlace: reason = "same_device"
            case .rebuild(let why): reason = why
            }
            return ConversationRouteReplacement.note(inPlace: inPlace, reason: reason, bound: bound, observed: observed,
                engineDevice: engineDevice, engineRunning: engineRunning, consecutive: inPlace ? consecutive + 1 : 0,
                generation: generation) + (error.map { " err=\($0)" } ?? "")
        }
    }

    /// 1.29: the engine arm's decision for this apply. Reads run outside the lock, in guard order, so a non-Bluetooth
    /// or explicit-device conversation adds no device or engine read to today's path.
    private func conversationApplyPlan(bluetooth: Bool, generation: UInt64) -> ConversationApplyPlan {
        var plan = ConversationApplyPlan(unitArm: false, bluetooth: bluetooth, generation: generation)
        let (bound, consecutive) = lock.withLock { (boundInput, inPlaceApplies) }
        plan.bound = bound
        plan.consecutive = consecutive
        guard selectedDevice == .default else { plan.decision = .rebuild(reason: "explicit_device"); return plan }
        guard bluetooth, bound != nil else {
            plan.decision = .rebuild(reason: bluetooth ? "no_bound" : "not_bluetooth")
            return plan
        }
        let native = engineNative
        plan.observed = sampledDefaultInput()
        plan.engineDevice = native.boundDevice().flatMap(route.captureDevice)
        plan.engineRunning = native.isRunning()
        plan.decision = ConversationRouteReplacement.decide(bluetooth: bluetooth, bound: bound, observed: plan.observed,
            engineDevice: plan.engineDevice, consecutive: consecutive)
        return plan
    }

    /// 1.29: the apply's one `conv_apply=` line (also kept as `conversationApplyNote` for diagnostics/tests).
    private func noteConversationApply(_ line: String) {
        lock.withLock { lastConversationApply = line }
        AppController.note(line)
    }

    /// 1.29: the default input and its full UID, read once (nil: either read failed).
    private func sampledDefaultInput() -> ConversationRouteReplacement.Bound? {
        guard let device = route.defaultInput(), let uid = route.uid(device) else { return nil }
        return ConversationRouteReplacement.Bound(device: device, uid: uid)
    }

    /// 1.29: after an engine-arm conversation activation (start, or an applied generation), outside the lock: the
    /// identity this engine may later restart in place on — recorded only when the engine's own read-back agrees with
    /// the sampled default. Nil for a non-eligible activation (not a conversation, AUHAL arm, explicit device, not
    /// Bluetooth) and for any unreadable or disagreeing read.
    private func conversationActivationBinding(bluetooth: Bool) -> ConversationRouteReplacement.Bound? {
        guard kind == .conversation, selectedDevice == .default, bluetooth,
              !headsetUnitArm(device: selectedDevice, bluetooth: bluetooth) else { return nil }
        return ConversationRouteReplacement.binding(observed: sampledDefaultInput(),
                                                    engineDevice: engineNative.boundDevice().flatMap(route.captureDevice))
    }

    /// 1.29: the in-place half of `teardownEngine()`: the same capture flags and converter reset, the tap removed (its
    /// token rotated), but no engine stop, reset or disposal — the headset's voice link stays up. Throws when the
    /// native removal failed (the caller rebuilds instead of retapping that node).
    private func removeTapForInPlace() throws {
        recording = false
        lock.withLock { captureRunning = false; converter = nil; tapEpoch = CaptureEpoch() }
        try removeTap()
    }

    /// Today's engine-arm replacement: a fresh engine, its observer, and the voice-processing policy's start.
    /// `beforeStart` (1.29.2 D1): runs between the rebuild and the tap/start; throwing skips the start.
    private func rebuildEngineAndStart(beforeStart: (() throws -> Void)? = nil) throws {
        if let offline = offlineConversationEngine {
            try offline.rebuild()
            try beforeStart?()
            try installTapAndStart(make: offline.make)
            return
        }
        try rebuild()
        if selectedDevice == .builtIn { try captureObjC { try AudioDevices.selectBuiltIn(on: requireEngine().inputNode) } }
        registerConfigurationObserver()
        try beforeStart?()
        try installTapAndStart()
        if selectedDevice == .builtIn { checkBuiltinPin() }
    }

    /// 1.29: the engine arm's native input node — the offline seam's fake, else this recorder's AVAudioEngine, with
    /// exactly the calls the recorder made before.
    private var engineNative: EngineInputNative {
        if let offline = offlineConversationEngine { return offline.native() }
        return EngineInputNative(
            formats: {
                let input = try self.requireEngine().inputNode
                return (input.inputFormat(forBus: 0), input.outputFormat(forBus: 0))
            },
            installTap: { format, block in
                try self.requireEngine().inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: block)
            },
            removeTap: { try self.requireEngine().inputNode.removeTap(onBus: 0) },
            prepare: { try self.requireEngine().prepare() },
            start: { try self.requireEngine().start() },
            boundDevice: {
                // The read `checkBuiltinPin` makes; a nil unit or a failed read is unknown, never a force-unwrap.
                guard let engine = self.engine else { return nil }
                return (try? captureObjC { () throws -> AudioDeviceID? in
                    guard let unit = engine.inputNode.audioUnit else { return nil }
                    return try AudioDevices.currentDevice(of: unit)
                }) ?? nil
            },
            isRunning: {
                guard let engine = self.engine else { return nil }
                return try? captureObjC { engine.isRunning }
            },
            deviceName: { AVCaptureDevice.default(for: .audio)?.localizedName })
    }

    /// BT1 (v1.19): watch the system default input while this Bluetooth dictation runs.
    private func watchDefaultInput(headset: AudioDeviceID, epoch: CaptureEpoch) {
        let watch = route.watchDefaultInput { [weak self] device in
            self?.onExecutor { [weak self] in self?.defaultInputChanged(from: headset, to: device, epoch: epoch) }
        }
        let released: AnyObject? = lock.withLock {
            guard engineEpoch === epoch else { return watch }          // stopped meanwhile
            defer { defaultInputWatch = watch }
            return defaultInputWatch
        }
        withExtendedLifetime(released) {}                              // a listener is removed outside the lock
    }

    /// BT1 (v1.19): the system default input changed mid-dictation. The AUHAL headset client is bound to
    /// the UID the dictation started on, so v1.18 ignored the change and the old device kept carrying.
    /// When the default leaves that device: a live, healthy built-in carries the rest — resumed from
    /// standby where the headset stopped, nothing lost or doubled — the client on the old device is
    /// stopped, and no recovery re-opens it this dictation. Without such a built-in the headset keeps
    /// carrying (named). The engine arm's AVAudioEngine meets the change through its own configuration
    /// notification (unchanged; noted). The next dictation binds to the new default. Runs on the executor.
    private func defaultInputChanged(from headset: AudioDeviceID, to device: AudioDeviceID?, epoch: CaptureEpoch) {
        guard let device, device != headset else { return }           // unreadable, or back on the headset
        enum Action { case builtinCarries(CaptureBridge.Event?), headsetContinues(String), engineArm }
        let now = ProcessInfo.processInfo.systemUptime
        var switchNotes: [String] = []
        let action: Action? = lock.withLock {
            guard engineEpoch === epoch, feed.bridge.state != .off, !inputMoved else { return nil }
            guard instrumentation.backend == .auhal else { return .engineArm }
            guard feed.bridge.builtinIsAlive else { return .headsetContinues(feed.bridge.skipReason ?? "builtin_dead") }
            guard feed.health.status(.builtin, at: now) == .healthy else { return .headsetContinues("builtin_not_healthy") }
            inputMoved = true
            verifying = nil
            if episode.isRunning { settledLocked(.skipped) }
            let out = feed.headsetFailed()                              // the built-in carries from the continuity point
            deliverLocked(out.frames)
            switchNotes = feed.takeSwitchNotes()
            return .builtinCarries(out.event)
        }
        let line = "default_input_changed from=\(headset) to=\(device)"
        switch action {
        case nil: return
        case .engineArm?: AppController.note("\(line) action=none arm=engine")
        case .headsetContinues(let reason)?: AppController.note("\(line) action=headset_continues reason=\(reason)")
        case .builtinCarries(let event)?:
            delivery.drain()
            teardownEngine()                                           // the client on the old device (this epoch's, on the executor)
            AppController.note("\(line) action=builtin_carries headset_stopped=1")
            switchNotes.forEach { AppController.note($0) }
            if let event { Self.noteCarried(event, reason: "default_input_changed") }
        }
    }

    /// The built-in unit could not start: the headset carries alone (today's behaviour).
    private func bridgeFailed(epoch: CaptureEpoch, error: Error) {
        let failed: Bool = lock.withLock {
            guard engineEpoch === epoch, feed.bridge.state != .off else { return false }
            builtinActive = false
            if feed.bridge.state == .builtinOnly { feed.builtinFailed() }
            else { feed.deviceProblem(.builtin, .lost) }
            return true
        }
        guard failed else { return }
        lock.withLock { feed.takeSwitchNotes() }.forEach { AppController.note($0) }
        lock.withLock { builtin }.stop(epoch: epoch)
        var line = "bridge_src=none reason=builtin_start_failed"
        if let error = error as? BuiltinCaptureUnit.StartError { line += " builtin_error=\(error.description)" }
        else if let error = error as NSError? { line += " builtin_error=\(error.domain):\(error.code)" }
        AppController.note(line)
    }

    /// Stops `unit` only if it is still running for `epoch` (a reused unit is never stopped by stale cleanup).
    private func stopBuiltinUnit(_ unit: BuiltinCapture, queue: DispatchQueue, epoch: CaptureEpoch) {
        // The watch belongs to the current queue: cleanup on an abandoned queue never touches it.
        queue.async { [weak self] in
            self?.lock.withLock { if self?.builtinQueue === queue { self?.builtinWatch.began(at: ProcessInfo.processInfo.systemUptime) } }
            unit.stop(epoch: epoch)
            self?.lock.withLock { if self?.builtinQueue === queue { self?.builtinWatch.ended() } }
        }
    }

    private func builtinWedgedMsLocked() -> Int? {
        let now = ProcessInfo.processInfo.systemUptime
        guard builtinWatch.isWedged(at: now), let since = builtinWatch.busySince else { return nil }
        return Int((now - since) * 1000)
    }

    /// Every executor operation is watched: one that never returns marks it wedged.
    private func onExecutor(_ work: @escaping () -> Void) {
        engineQueue.async { [self] in
            lock.withLock { watch.began(at: ProcessInfo.processInfo.systemUptime) }
            defer { lock.withLock { watch.ended() } }
            work()
        }
    }

    public static func requestMicrophoneAccess(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default: completion(false)
        }
    }

    /// Synchronous protocol entry point; controller uses startAsync on engineQueue.
    public func start(device: MicChoice = .default) throws {
        if isRunning, selectedDevice == device { return }
        let startEpoch = lock.withLock { engineEpoch }
        // v1.12 (L1): nothing starts without this session's lease.
        try holdLease(epoch: startEpoch, wait: Thread.isMainThread ? 0 : CaptureLeaseBroker.releaseWait)
        if lock.withLock({ captureKind == .conversation }) && device == .builtIn {
            try startBuiltinConversation(epoch: startEpoch)
            return
        }
        // v1.12 (L3): the AUHAL arm replaces the AVAudioEngine headset client — never both.
        let bluetooth = route.eligibility()?.0 == .bluetooth
        let unitArm = headsetUnitArm(device: device, bluetooth: bluetooth)
        if unitArm {
            if lock.withLock({ engine != nil }) { teardownEngine() }
        } else if lock.withLock({ engine == nil }) || selectedDevice != device || tapInstalled {
            // isAllocated includes the built-in unit for idle cleanup; this start needs
            // the headset's own engine, even when the built-in path is still live.
            try rebuild()
        }
        selectedDevice = device
        configureBridge(device: device, epoch: startEpoch, initialStart: true)
        let startedAt = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            stats = CaptureStats()
            retapNotes.removeAll(); retapErrors.removeAll()   // T5-i: diagnostics are per capture
            keptFrameCount = 0
            failureReported = false
            routeGeneration = 0
            appliedRouteGeneration = 0
            routeApplying = false
            meter.clearBatch()
            if engineEpoch === startEpoch { feed.sourceStarted(.headset, at: startedAt) }
        }
        self.startedAt = DispatchTime.now()
        stats.device = device == .builtIn ? "built-in" : unitArm ? (route.defaultInputName() ?? "unknown")
            : (AVCaptureDevice.default(for: .audio)?.localizedName ?? "unknown")
        if device == .builtIn { try captureObjC { try AudioDevices.selectBuiltIn(on: requireEngine().inputNode) } }
        // L3: a lifecycle retry the episode queued is begun here, when it actually runs, after
        // re-checking the stable format (a notification during the lifecycle's wait moves it).
        let lifecycleAttempt: Bool = lock.withLock {
            defer { lifecycleAttemptPending = false }
            return lifecycleAttemptPending && engineEpoch === startEpoch
        }
        if lifecycleAttempt {
            if case .wait(let more) = lock.withLock({ episode.beginIfStable(at: ProcessInfo.processInfo.systemUptime) }) {
                Thread.sleep(forTimeInterval: min(more, BluetoothRecoveryEpisode.window))
                if case .wait = lock.withLock({ episode.beginIfStable(at: ProcessInfo.processInfo.systemUptime) }) {
                    lock.withLock { _ = episode.begin(at: ProcessInfo.processInfo.systemUptime, force: true) }   // bounded by the window
                }
            }
        }
        // Verification is armed BEFORE the hardware start: a frame during startup counts, and a
        // start that never returns still settles the attempt at its absolute deadline.
        if lock.withLock({ episode.isRunning && engineEpoch === startEpoch }) {
            verifyFrames(epoch: startEpoch, since: ProcessInfo.processInfo.systemUptime, path: .startRetry)
        }
        // v1.12 (L1): the lease's release waits for the headset client's teardown from here on.
        guard lock.withLock({ lease?.started(.headset) == true && engineEpoch === startEpoch }) else { throw CancellationError() }
        try headsetStartInFlight(epoch: startEpoch) {
            if unitArm {
                try startCaptureInput { _ in
                    CaptureInputUnit(start: { try self.startHeadsetUnit(epoch: startEpoch) }, dispose: {})
                }
            } else {
                registerConfigurationObserver()
                try installTapAndStart()
            }
        }
        if bluetooth, !unitArm, device == .default { lock.withLock { headsetIOStartedAt = ProcessInfo.processInfo.systemUptime } }
        // The MicStartChain built-in path still uses AVAudioEngine: read its device back once.
        if device == .builtIn { checkBuiltinPin() }
        stats.engineStartMs = elapsedMs()
        let settledRoute = kind == .conversation ? route.effectiveRoute() : nil
        // 1.29: an eligible conversation activation records its engine's bound input; any other clears it.
        let binding = kind == .conversation ? conversationActivationBinding(bluetooth: bluetooth) : nil
        let activated = lock.withLock {
            guard engineEpoch === startEpoch else { return false }
            captureRunning = true
            if let settledRoute { observedRoute = settledRoute }
            boundInput = binding; inPlaceApplies = 0
            return true
        }
        guard activated else { throw CancellationError() }
        recording = true
    }

    /// Serial background execution keeps Bluetooth engine startup off the main thread.
    /// stop() replaces the epoch immediately; a late start is torn down before returning.
    public func startAsync(device: MicChoice) async throws {
        if lock.withLock({ captureKind == .conversation }) && device == .builtIn {
            // A pre-start reset may already have armed health. While waiting for a lease,
            // use the requested mode's inactive-lease guard rather than legacy input health.
            lock.withLock { if lease?.isActive != true { selectedDevice = .builtIn } }
        }
        let epoch = lock.withLock { engineEpoch }
        // v1.12 (L1): a previous session's hardware release is awaited here (bounded), never on
        // the executor; a live owner elsewhere in the process refuses this start.
        if !lock.withLock({ lease?.isActive == true && leaseEpoch === epoch }) {
            let kind: CaptureLeaseBroker.Kind = lock.withLock { captureKind == .conversation ? .conversation : .dictation }
            switch await broker.acquire(kind) {
            case .success(let granted): try adopt(granted, epoch: epoch)
            case .failure(let refusal):
                AppController.note(refusal.note)
                throw refusal
            }
        }
        try await startAsync(device: device, requiredEpoch: epoch)
    }

    /// v1.12 (L1): this session's lease, granted now (or after a bounded wait off the main thread).
    private func holdLease(epoch: CaptureEpoch, wait: TimeInterval) throws {
        if lock.withLock({ lease?.isActive == true && leaseEpoch === epoch }) { return }
        let kind: CaptureLeaseBroker.Kind = lock.withLock { captureKind == .conversation ? .conversation : .dictation }
        let result: Result<CaptureLease, CaptureLeaseBroker.Refusal>
        if wait > 0 {
            let box = LeaseBox()
            let done = DispatchSemaphore(value: 0)
            broker.request(kind, wait: wait) { box.result = $0; done.signal() }
            done.wait()
            result = box.result ?? .failure(.busy(holder: kind))
        } else {
            result = broker.tryAcquire(kind)
        }
        switch result {
        case .success(let granted): try adopt(granted, epoch: epoch)
        case .failure(let refusal):
            AppController.note(refusal.note)
            throw refusal
        }
    }
    private final class LeaseBox: @unchecked Sendable { var result: Result<CaptureLease, CaptureLeaseBroker.Refusal>? }

    /// Binds a granted lease to the session `epoch`; a stop() that ran meanwhile returns it at once.
    private func adopt(_ granted: CaptureLease, epoch: CaptureEpoch) throws {
        let kept: Bool = lock.withLock {
            guard engineEpoch === epoch, lease?.isActive != true else { return false }
            lease = granted
            leaseEpoch = epoch
            return true
        }
        guard kept else { granted.release(); throw CancellationError() }
        if granted.waitedMs > 0 || granted.afterQuarantine { AppController.note("lease_admitted=1 \(granted.grantNote)") }
    }

    /// v1.12 (L3): the AUHAL arm captures a Bluetooth default input; built-in/other inputs and an
    /// explicit device choice always use the engine.
    private func headsetUnitArm(device: MicChoice, bluetooth: Bool) -> Bool {
        headsetBackend == .auhal && device == .default && bluetooth
    }

    private func startAsync(device: MicChoice, requiredEpoch epoch: CaptureEpoch) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            enqueueStart(device: device, epoch: epoch) { continuation.resume(with: $0) }
        }
    }

    private func enqueueStart(device: MicChoice, epoch: CaptureEpoch,
                              completion: @escaping (Result<Void, Error>) -> Void) {
        onExecutor { [self] in
            do {
                guard lock.withLock({ engineEpoch === epoch }) else { throw CancellationError() }
                try start(device: device)
                guard lock.withLock({ engineEpoch === epoch }) else {
                    settleHeadsetIO()
                    teardownEngine()
                    throw CancellationError()
                }
                completion(.success(()))
            } catch {
                settleHeadsetIO()
                teardownEngine()
                lock.withLock { if engineEpoch === epoch, episode.isRunning { settledLocked(.failed) } }
                // v1.12 (L1): a start that failed for this session ends it — the built-in unit is
                // stopped and the lease released — so a host that does not call stop() after a
                // thrown startAsync cannot leave the microphone owned forever.
                // 1.29.8 (62.7.3 Fix 1): a dictation the host already opened (resetCapture set its boundary) belongs to
                // the host's start chain, which retries and ends it; ending it here dropped the boundary and the built-in
                // bridge already carrying his voice, so the retry captured into nothing (−10868 after a conversation).
                if lock.withLock({ engineEpoch === epoch && lease != nil
                    && (captureKind == .conversation || captureBoundary == nil) }) { _ = stop() }
                completion(.failure(error))
            }
        }
    }

    /// 62.7.7 Fix 1 (1.29.2 D1's rule for every stop, not only the restart's): Bluetooth headset IO is never stopped
    /// within `settleAfterStop` of its start — an Esc while warming, in the ⌥ pre-start or in 1.29.8's retry waits out
    /// the rest of the 0.3 s so the call link forms before it is released (11-06: a stop inside the link setup left the
    /// XM6 on HFP with A2DP gone). Runs on the executor before a teardown; the Mac mic never sets the stamp.
    private func settleHeadsetIO() {
        let left: TimeInterval? = lock.withLock {
            defer { headsetIOStartedAt = nil }
            return headsetIOStartedAt.map { $0 + BluetoothRecoveryEpisode.settleAfterStop - ProcessInfo.processInfo.systemUptime }
        }
        guard let left, left > 0 else { return }
        Thread.sleep(forTimeInterval: left)
        AppController.note("headset_io_settle=1 waited_ms=\(Int((left * 1000).rounded()))")
    }

    public func rebuildAsync() async throws {
        let epoch = lock.withLock { engineEpoch }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            onExecutor { [self] in
                do {
                    guard lock.withLock({ engineEpoch === epoch }) else { throw CancellationError() }
                    try rebuild()
                    guard lock.withLock({ engineEpoch === epoch }) else { throw CancellationError() }
                    continuation.resume()
                } catch { teardownEngine(); continuation.resume(throwing: error) }
            }
        }
    }

    public func rebuild() throws {
        // Creating the first engine is not a rebuild; replacing one is.
        let replacing = lock.withLock { engine != nil }
        if replacing { lock.withLock { ioGuard.record(.rebuild) } }
        teardownEngine()
        let fresh: AVAudioEngine
        do { fresh = try captureObjC { AVAudioEngine() } } catch {
            if replacing { lock.withLock { ioGuard.finished(.rebuild, ok: false) } }
            throw error
        }
        if replacing { lock.withLock { ioGuard.finished(.rebuild, ok: true) } }
        lock.withLock { engine = fresh; engineIdentity = CaptureEpoch() }
        registerConfigurationObserver() // always observes the replacement, never the old engine
    }

    /// v1.8 (L3): the lifecycle's start retry and first-buffer retry ask here first.
    public func recoveryAdmission(_ path: RecoveryPath) -> RecoveryAdmission {
        if kind == .conversation { return .skip } // health is terminal; only observed routes replace input
        let now = ProcessInfo.processInfo.systemUptime
        let (epoch, bluetooth, builtinCarries) = lock.withLock {
            (engineEpoch, bridgeConfigured && episode.bluetooth, feed.health.status(.builtin, at: now) == .healthy)
        }
        // H1: health owns the first-buffer deadline for VP and its plain fallback. The
        // lifecycle must not stop the session or acquire a new lease at its 3 s deadline.
        if path == .firstBuffer, lock.withLock({
            stats.voiceProcessing == "on" || stats.voiceProcessing == "fallback" || voiceProcessingFallbackPending
        }) { return .skip }
        guard bluetooth else { return .proceed(after: 0) }
        // BT1: the default input left the headset and the built-in carries: nothing re-opens the old device.
        if lock.withLock({ inputMoved }) { return .skip }
        if path == .firstBuffer, builtinCarries {
            // The built-in carries: only the headset engine is restarted, by the episode.
            requestHeadsetRestart(epoch: epoch, path: .firstBuffer)
            return .skip
        }
        let admission: BluetoothRecoveryEpisode.Admission = lock.withLock {
            guard engineEpoch === epoch else { return .exhausted }
            let admission = episode.request(path, at: now)
            switch admission {
            case .now: _ = episode.begin(at: now)
            case .after: lifecycleAttemptPending = true      // begun by start() when the lifecycle runs it
            case .coalesced, .exhausted: break
            }
            return admission
        }
        AppController.note("bt_recovery=requested path=\(path.rawValue) admission=\(Self.word(admission))")
        // v1.10 (L1): a lifecycle start never lands inside the hands-off window.
        let held: TimeInterval = lock.withLock {
            let wait = ioGuard.remaining(at: now)
            if wait > 0 { ioGuard.deferred() }
            return wait
        }
        switch admission {
        case .now: return .proceed(after: held)
        case .after(let wait): return .proceed(after: max(wait, held))
        case .coalesced, .exhausted:
            // Refused: the episode's own queued attempt (or none) is the policy; the health clock
            // ends the dictation if nothing useful arrives. No restart outside the episode.
            return .skip
        }
    }

    private static func word(_ admission: BluetoothRecoveryEpisode.Admission) -> String {
        switch admission {
        case .now: return "now"
        case .after(let wait): return "after_\(Int((wait * 1000).rounded()))ms"
        case .coalesced: return "coalesced"
        case .exhausted: return "exhausted"
        }
    }

    private func registerConfigurationObserver() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        guard let observedEngine = engine else { return }
        let identity = lock.withLock { engineIdentity }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: observedEngine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            // AVAudioEngine has already stopped itself; we only record and queue (L3).
            let now = ProcessInfo.processInfo.systemUptime
            let epoch: CaptureEpoch = self.lock.withLock {
                if self.engineIdentity === identity { self.episode.formatChanged(at: now) }
                return self.engineEpoch
            }
            self.onExecutor { [weak self] in
                self?.configurationChanged(identity: identity, epoch: epoch, queued: false, notifiedAt: now)
            }
        }
    }

    /// Runs on the executor. Bluetooth: admitted by the episode (one controlled recovery per
    /// window, after a stable format; a queued one is re-validated). Other inputs: at once.
    /// `admitted` (v1.12 L2): the guard's obligation re-attach, already admitted by the episode
    /// (the health clock observed a stopped engine): straight to the one retap.
    private func configurationChanged(identity: CaptureEpoch, epoch: CaptureEpoch, queued: Bool,
                                      notifiedAt: TimeInterval? = nil, admitted: Bool = false) {
        let current = { self.recording && self.lock.withLock {
            self.engineIdentity === identity &&
            self.captureRunning && self.engineEpoch === epoch
        } }
        let now = ProcessInfo.processInfo.systemUptime
        if kind == .conversation {
            guard lock.withLock({ engineIdentity === identity && engineEpoch === epoch && captureRunning }) else { return }
            observeConversationRoute(epoch: epoch, invalidated: !(engine?.isRunning ?? false))
            return
        }
        let bluetooth = lock.withLock { episode.bluetooth }
        if bluetooth, !admitted {
            if queued {
                // Re-validated when it runs: same engine, same dictation, still needed.
                guard lock.withLock({ engineEpoch === epoch }) else { return }   // stale: never touch a newer episode
                let healthy = lock.withLock { feed.health.isFresh(.headset, at: now) }
                guard current(), !healthy else {
                    lock.withLock { episode.skip() }
                    AppController.note("bt_recovery=skipped path=configuration reason=\(healthy ? "healthy" : "obsolete")")
                    return
                }
                // v1.10 (L1): never inside the hands-off window; it runs when the window closes.
                let held: TimeInterval = lock.withLock {
                    let wait = ioGuard.remaining(at: now)
                    if wait > 0 { ioGuard.deferred() }
                    return wait
                }
                if held > 0 {
                    engineQueue.asyncAfter(deadline: .now() + held) { [weak self] in
                        self?.onExecutor { [weak self] in
                            self?.configurationChanged(identity: identity, epoch: epoch, queued: true)
                        }
                    }
                    return
                }
                switch lock.withLock({ episode.beginIfStable(at: now) }) {
                case .begun: break
                case .notPending: return
                case .wait(let more):
                    engineQueue.asyncAfter(deadline: .now() + more) { [weak self] in
                        self?.onExecutor { [weak self] in
                            self?.configurationChanged(identity: identity, epoch: epoch, queued: true)
                        }
                    }
                    return
                }
            } else {
                guard current() else { return }
                // v1.13 (L2): on a warm route the notification is IO evidence: a carrying headset hands
                // back to the built-in (replayed from standby) until usable frames return.
                var evidenceNotes: [String] = []
                lock.withLock {
                    guard engineEpoch === epoch else { return }
                    let out = feed.headsetFormatChanged(at: now)
                    deliverLocked(out.frames)
                    evidenceNotes = out.notes
                }
                delivery.drain()
                evidenceNotes.forEach { AppController.note($0) }
                // v1.9 (L1): AVAudioEngine auto-stopped on the profile switch — re-attach IO now,
                // before coreaudiod tears the idle SCO route down (~250 ms after it connected).
                let running = engineNative.isRunning() ?? false
                // v1.12 (L2): a stopped engine opens an obligation that gets its re-attach as soon as
                // none is in flight — also a SECOND stopped notification (v1.10 swallowed it).
                switch lock.withLock({ ioGuard.configurationChanged(at: now, engineRunning: running) }) {
                case .leaveRunning:
                    AppController.note("bt_recovery=hands_off path=configuration engine_running=1")
                    return
                case .pending, .none:
                    // A re-attach is in flight: the obligation stays open; the health clock re-asks.
                    AppController.note("bt_recovery=obligation path=configuration engine_running=\(running ? 1 : 0) in_flight=1")
                    return
                case .escalate:
                    AppController.note("bt_recovery=escalate path=configuration")
                    requestHeadsetRestart(epoch: epoch, path: .configuration, escalation: true)
                    return
                case .exhausted:
                    AppController.note("bt_recovery=obligation_open path=configuration reason=reattach_budget")
                    return
                case .reattach:
                    guard lock.withLock({ episode.admitReattach(at: now) }) else {
                        lock.withLock { if episode.budgetSpent { ioGuard.reattachUnavailable() } else { ioGuard.reattachDeclined() } }
                        AppController.note("bt_recovery=obligation path=configuration engine_running=0 in_flight=1")
                        return
                    }
                    let afterMs = Int(((now - (notifiedAt ?? now)) * 1000).rounded())
                    let warm = lock.withLock { ioGuard.obligation?.reason == .formatChanged }
                    AppController.note("bt_recovery=immediate path=configuration engine_running=\(running ? 1 : 0) after_ms=\(afterMs)"
                                       + (warm ? " reason=warm_format_change" : ""))
                case .episode:
                    let admission: BluetoothRecoveryEpisode.Admission = lock.withLock {
                        episode.request(.configuration, at: now, engineStopped: !running)
                    }
                    switch admission {
                    case .now: lock.withLock { _ = episode.begin(at: now) }
                    case .after(let wait):
                        AppController.note("bt_recovery=queued path=configuration wait_ms=\(Int((wait * 1000).rounded()))")
                        engineQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                            self?.onExecutor { [weak self] in
                                self?.configurationChanged(identity: identity, epoch: epoch, queued: true)
                            }
                        }
                        return
                    case .coalesced: return
                    case .exhausted:
                        AppController.note("bt_recovery=exhausted path=configuration")
                        return
                    }
                }
            }
        }
        guard current() else {
            if bluetooth {
                lock.withLock {
                    if engineEpoch === epoch, episode.isRunning { settledLocked(.skipped) }
                    ioGuard.reattachFinished(started: false, at: now)
                }
            }
            return
        }
        stats.configChanges += 1
        var result: CaptureConfigurationRecovery.Result
        if bluetooth {
            // One admitted operation: a retap. No retap→rebuild escape inside the window; a failed
            // retap asks the episode for a full restart instead. Verification is armed first.
            verifyFrames(epoch: epoch, since: now, path: .configuration)
            lock.withLock { ioGuard.record(.retap) }
            do {
                try headsetStartInFlight(epoch: epoch) {
                    try captureObjC {
                        try self.removeTap()
                        try self.installTapAndStart()
                    }
                }
                lock.withLock { ioGuard.finished(.retap, ok: true) }
                result = lock.withLock { engineEpoch === epoch } ? .retapped : .stale
            } catch {
                lock.withLock { ioGuard.finished(.retap, ok: false) }
                noteRetapError(error)
                result = .failed
            }
            lock.withLock { ioGuard.reattachFinished(started: result == .retapped, at: now) }
        } else {
            // The observer identity was checked before entry. Our own rebuild
            // changes the engine/active flags, so only the epoch gates recovery.
            result = CaptureConfigurationRecovery.run(isCurrent: {
                self.lock.withLock { self.engineEpoch === epoch }
            }, retap: {
                try self.ioOp(.retap) {
                    try self.removeTap()
                    try self.installTapAndStart()
                }
            }, rebuildAndStart: {
                let device = self.selectedDevice
                try self.rebuild()
                if device == .builtIn {
                    try AudioDevices.selectBuiltIn(on: self.requireEngine().inputNode)
                }
                try self.installTapAndStart()
            }, teardown: { self.teardownEngine() }, note: {
                self.noteRetapError($0)
            })
        }
        if result == .retapped || result == .rebuilt {
            let activated = self.lock.withLock {
                CaptureConfigurationRecovery.activate(epoch: epoch, current: self.engineEpoch) {
                    self.captureRunning = true
                }
            }
            if activated { self.recording = true }
            else { self.teardownEngine() }
            return
        }
        if bluetooth {
            lock.withLock {
                verifying = nil
                if engineEpoch === epoch, episode.isRunning { settledLocked(.failed) }
            }
            if result == .failed {
                // The headset engine stays as it is (stopped by AVAudioEngine); the built-in, if
                // healthy, keeps carrying; the episode decides the next attempt.
                requestHeadsetRestart(epoch: epoch, path: .configuration)
                return
            }
        }
        if result == .failed {
            // v1.7: a headset that cannot recover is not a failed dictation while the built-in carries it.
            var switchNotes: [String] = []
            let carried: (CaptureBridge.Event?, Bool) = lock.withLock {
                guard engineEpoch === epoch else { return (nil, false) }
                let out = feed.headsetFailed(at: ProcessInfo.processInfo.systemUptime)
                deliverLocked(out.frames)
                switchNotes = feed.takeSwitchNotes()
                return (out.event, !out.deferred)
            }
            delivery.drain()
            switchNotes.forEach { AppController.note($0) }
            if carried.0 == nil, !carried.1, lock.withLock({ engineEpoch === epoch }) {
                AppController.note("headset_engine_failed=1 builtin_carries=pending_fresh")
                return
            }
            if let event = carried.0 {
                AppController.note("headset_engine_failed=1 builtin_carries=\(event == .switchback ? "switchback" : "fallback")")
                Self.noteCarried(event, reason: "headset_engine_failed")
                return
            }
            if carried.1 { reportEngineFailure(epoch: epoch) }
        }
    }

    /// The built-in carries the rest of the dictation after a headset failure (bt-proof.sh reads this).
    private static func noteCarried(_ event: CaptureBridge.Event, reason: String) {
        AppController.note(event == .switchback ? "bridge_switchback=1 reason=\(reason)"
                                                 : "bridge_src=builtin_fallback reason=\(reason)")
    }

    private func reportEngineFailure(epoch: CaptureEpoch) {
        let failure: CaptureFailure = lock.withLock {
            CaptureFailure(reason: .engine, durationSeconds: captureBoundary.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0,
                           bytes: 44 + keptFrameCount * 2, framesKept: keptFrameCount,
                           sources: feed.health.summary(at: ProcessInfo.processInfo.systemUptime))
        }
        reportFailureOnce(failure, epoch: epoch)
    }

    private func reportFailureOnce(_ failure: CaptureFailure, epoch: CaptureEpoch) {
        let callback: ((CaptureFailure) -> Void)? = lock.withLock {
            guard engineEpoch === epoch, !failureReported else { return nil }
            failureReported = true
            return onCaptureFailure
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.engineEpoch === epoch }) else { return }
            callback?(failure)
        }
    }

    /// The parent engine on the MicStartChain built-in path: read back its device once (H3 diagnostic).
    @discardableResult private func checkBuiltinPin() -> BuiltinPin.Check? {
        guard let unit = engine?.inputNode.audioUnit, let expected = try? AudioDevices.builtInInput() else { return nil }
        let check = BuiltinPin.enforce(expected: expected, read: {
            try AudioDevices.currentDevice(of: self.requireEngine().inputNode.audioUnit ?? unit)
        }, write: { _ in
            self.lock.withLock { self.ioGuard.record(.retap); self.ioGuard.record(.stop) }
            try self.removeTap()
            try captureObjC { self.engine?.stop() }
            try AudioDevices.selectBuiltIn(on: self.requireEngine().inputNode)
            try self.installTapAndStart()
        })
        AppController.note(check.note)
        return check
    }

    /// Caller holds `lock`. v1.28 FR1-A: every settled attempt lets an escalation that was folded into a
    /// re-attach's verification ask for its restart again (`HeadsetIOGuard.attemptSettled`).
    private func settledLocked(_ outcome: BluetoothRecoveryEpisode.Outcome) {
        episode.settled(outcome)
        ioGuard.attemptSettled()
    }

    /// L3: every headset restart request goes through the episode.
    /// `escalation` (v1.28 FR1-A): the guard's escalation — its answer is handed back to the guard, so a request
    /// folded into a running re-attach verification is retained and asked again, never dropped.
    private func requestHeadsetRestart(epoch: CaptureEpoch, path: RecoveryPath, escalation: Bool = false) {
        if kind == .conversation {
            onExecutor { [weak self] in self?.observeConversationRoute(epoch: epoch) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let admission: BluetoothRecoveryEpisode.Admission? = lock.withLock {
            headsetRestartCounts.requests += 1
            guard engineEpoch === epoch else { return .exhausted }
            guard !inputMoved else { return nil }                          // BT1: never the old device
            let admission = episode.request(path, at: now)
            if escalation {
                switch admission {
                case .now, .after: ioGuard.restartRequested(.queued)
                case .coalesced:
                    // Folded into a queued attempt or a running restart: that restart answers it. Folded into a
                    // re-attach's verification: nothing will restart — retained, asked again when it settles.
                    if episode.pendingDue != nil { ioGuard.restartRequested(.queued) }
                    else if restarting || verifying?.path == .restart { ioGuard.restartRequested(.started) }
                    else { ioGuard.restartRequested(.coalesced) }
                case .exhausted: ioGuard.restartRequested(.refused)
                }
            }
            return admission
        }
        guard let admission else {
            AppController.note("bt_recovery=skipped path=\(path.rawValue) reason=default_input_changed")
            return
        }
        switch admission {
        case .now: onExecutor { [weak self] in self?.restartHeadset(epoch: epoch, path: path, queued: false) }
        case .after(let wait):
            AppController.note("bt_recovery=queued path=\(path.rawValue) wait_ms=\(Int((wait * 1000).rounded()))")
            engineQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.onExecutor { [weak self] in self?.restartHeadset(epoch: epoch, path: path, queued: true) }
            }
        case .coalesced: break
        case .exhausted: AppController.note("bt_recovery=exhausted path=\(path.rawValue)")
        }
    }

    /// H2 (admitted by the episode): one clean restart so coreaudiod re-requests the dropped eSCO
    /// link. Our own units on the headset are confirmed stopped before the busy check (the
    /// built-in unit is on its own physical device and never holds the headset).
    private func restartHeadset(epoch: CaptureEpoch, path: RecoveryPath, queued: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        // Validity = this dictation is live (its epoch, its recording boundary), not whether the
        // headset engine happens to be running: a stopped headset is the reason to restart it.
        let (current, healthy, builtinCarries, device) = lock.withLock {
            (engineEpoch === epoch && feed.bridge.isRecording && feed.bridge.state != .off,
             feed.health.isFresh(.headset, at: now), feed.health.status(.builtin, at: now) == .healthy, headsetDevice)
        }
        guard lock.withLock({ engineEpoch === epoch }) else { return }      // stale: never touch a newer episode
        if lock.withLock({ inputMoved }) {                                  // BT1: admitted before the default moved
            lock.withLock { episode.skip() }
            AppController.note("bt_recovery=skipped path=\(path.rawValue) reason=default_input_changed")
            return
        }
        // restart_request_becomes_obsolete: re-validated when it runs, settled as skipped.
        guard current, !(queued && healthy) else {
            lock.withLock { episode.skip() }
            AppController.note("bt_recovery=skipped path=\(path.rawValue) reason=\(current ? "healthy" : "obsolete")")
            return
        }
        // v1.10 (L1): a restart (stop + rebuild + start) never runs inside the hands-off window.
        let held: TimeInterval = lock.withLock {
            let wait = ioGuard.remaining(at: now)
            if wait > 0 { ioGuard.deferred() }
            return wait
        }
        if held > 0 {
            engineQueue.asyncAfter(deadline: .now() + held) { [weak self] in
                self?.onExecutor { [weak self] in self?.restartHeadset(epoch: epoch, path: path, queued: true) }
            }
            return
        }
        switch lock.withLock({ episode.beginIfStable(at: now) }) {
        case .begun: break
        case .notPending: return
        case .wait(let more):
            engineQueue.asyncAfter(deadline: .now() + more) { [weak self] in
                self?.onExecutor { [weak self] in self?.restartHeadset(epoch: epoch, path: path, queued: true) }
            }
            return
        }
        lock.withLock { restarting = true; restartEpoch = epoch }
        defer { lock.withLock { restarting = false } }
        // 1.29.2 D1: a stop (cancel or finish) can land while this restart runs. Nothing starts IO for that dead
        // session; a start that already ran is stopped only after the voice link had time to form.
        var cancelled: String?                     // before_start | during_start | after_start
        var settleMs = 0
        var nativeError: String?                   // FR1-A: a native error a dead session's start threw
        let live = { self.lock.withLock { self.engineEpoch === epoch } }
        // Same shape as a cold start: a fresh engine, never the stopped one (its input
        // format reads 0 Hz while the headset is back on A2DP).
        let outcome = HeadsetRestart.perform(stop: {
            self.teardownEngine()
            return self.lock.withLock { self.engine == nil }
        }, isRunningSomewhere: {
            device.flatMap { self.route.isRunningSomewhere($0) }
        }, sleep: { Thread.sleep(forTimeInterval: $0) }, start: {
            guard live() else { cancelled = "before_start"; throw CancellationError() }
            self.verifyFrames(epoch: epoch, since: ProcessInfo.processInfo.systemUptime, path: path)    // armed before the start
            try self.headsetStartInFlight(epoch: epoch) {
                if self.lock.withLock({ self.instrumentation.backend == .auhal }) {
                    try self.startHeadsetUnit(epoch: epoch)            // v1.12 (L3): the AUHAL arm's restart
                } else {
                    // 1.29.2 D1: the same production calls, drivable beneath the seam; a candidate engine built for a
                    // session that ended meanwhile is torn down without being started.
                    try self.rebuildEngineAndStart(beforeStart: {
                        guard live() else { cancelled = "before_start"; self.teardownEngine(); throw CancellationError() }
                    })
                    self.lock.withLock { self.headsetIOStartedAt = ProcessInfo.processInfo.systemUptime }
                }
            }
            let activated = self.lock.withLock {
                CaptureConfigurationRecovery.activate(epoch: epoch, current: self.engineEpoch) {
                    self.captureRunning = true
                }
            }
            guard activated else {
                // 1.29.2 D1: started for a session that already ended: stop it once the link had time to form
                // (a normal finish never stops IO inside the eSCO setup), never milliseconds after the start.
                cancelled = "after_start"
                let settle = BluetoothRecoveryEpisode.settleAfterStop
                Thread.sleep(forTimeInterval: settle)
                settleMs = Int((settle * 1000).rounded())
                self.teardownEngine()
                throw CancellationError()
            }
            self.recording = true
        }, startWhenBusy: !builtinCarries, isCancelled: { !live() }, note: { error in
            self.teardownEngine()
            // 1.29.2 D1 / FR1-A: whatever was thrown, a restart whose session already ended is a cancellation — never
            // a restart error, never counted, never a busy retry. The session's validity decides, not the error type.
            if !live() {
                if error is CancellationError {
                    if cancelled == nil { cancelled = "after_start" }   // the AUHAL arm's own post-start stale stop
                } else {
                    let native = error as NSError
                    nativeError = "\(native.domain):\(native.code)"
                    if cancelled == nil { cancelled = "during_start" }  // the stop landed while the native start ran
                }
                return
            }
            self.lock.withLock { self.headsetRestartCounts.errors += 1 }
            AppController.note("headset_restart_error=\(error as NSError)")
        })
        if outcome.cancelled, cancelled == nil { cancelled = "before_start" }
        var switchNotes: [String] = []
        let carried: (nothing: Bool, event: CaptureBridge.Event?) = lock.withLock {
            guard engineEpoch === epoch else { return (false, nil) }
            defer { switchNotes = feed.takeSwitchNotes() }
            feed.headsetRestarted(started: outcome.started)
            // v1.28 (B1): a fresh engine runs: the escalated obligation it answered is closed, and a later stop of
            // this engine opens a new one with its own re-attach.
            if outcome.started { ioGuard.restarted(at: ProcessInfo.processInfo.systemUptime) }
            if !outcome.started { verifying = nil }
            if outcome.externalBusy { settledLocked(.externalBusy) }
            else if !outcome.started { settledLocked(.failed) }
            guard !outcome.started else { return (false, nil) }
            let out = feed.headsetFailed(at: ProcessInfo.processInfo.systemUptime)
            deliverLocked(out.frames)
            return (out.event == nil && !out.deferred, out.event)
        }
        delivery.drain()
        let restartLine = "headset_restart=1 path=\(path.rawValue) idle=\(outcome.deviceIdle ? 1 : 0) waited_ms=\(outcome.waitedMs) started=\(outcome.started ? 1 : 0)"
            + (cancelled.map { " cancelled=\($0) settle_ms=\(settleMs)" } ?? "")
            + (nativeError.map { " native_error=\($0)" } ?? "")
        lock.withLock { lastHeadsetRestart = restartLine; headsetRestartCounts.restarts += 1 }
        AppController.note(restartLine)
        if cancelled != nil { return }                 // the session ended: no busy retry, no failure report
        if outcome.externalBusy {
            AppController.note("bt_external_busy=1 device=\(device.map(String.init) ?? "?") builtin_carries=\(builtinCarries ? 1 : 0)")
            // At most one more attempt this dictation, admitted like any other (no spin).
            if !outcome.started { requestHeadsetRestart(epoch: epoch, path: .restart) }
        }
        // Notes reach the host's sink: never under `lock`.
        switchNotes.forEach { AppController.note($0) }
        if let event = carried.event { Self.noteCarried(event, reason: "headset_restart_failed") }
        if carried.nothing { reportEngineFailure(epoch: epoch) }
    }

    /// L3: a restart succeeded only if headset frames arrive within 1.0 s (not when start() returned).
    /// Judged on the health queue (never behind a busy executor): the first headset frame after
    /// `since` must arrive by `since + 1 s`; a later frame is not this attempt's success.
    private func verifyFrames(epoch: CaptureEpoch, since: TimeInterval, path: RecoveryPath) {
        let token = CaptureEpoch()
        lock.withLock { verifying = Verification(token: token, since: since, path: path) }
        healthQueue.asyncAfter(deadline: .now() + BluetoothRecoveryEpisode.successWithin) { [weak self] in
            guard let self else { return }
            let result: BluetoothRecoveryEpisode.Outcome? = self.lock.withLock {
                guard let check = self.verifying, check.token === token else { return nil }
                self.verifying = nil
                guard self.engineEpoch === epoch, self.episode.isRunning else { return nil }
                let outcome = BluetoothRecoveryEpisode.verdict(since: since, firstFrame: check.firstFrame,
                                                               firstSignal: check.firstSignal)
                self.settledLocked(outcome)
                return outcome
            }
            if let result { AppController.note("bt_recovery=settled path=\(path.rawValue) result=\(result.rawValue)") }
        }
    }

    /// 1.29.14 (Archie 62.8.5 speaker talk-over): the running conversation engine while its voice processing
    /// is ON, else nil. A host player attached to its main mixer renders through the SAME VPIO unit, so that
    /// sound is the echo reference VPIO cancels from this capture; another engine's output never is.
    public func voiceProcessedOutputEngine() -> AVAudioEngine? {
        lock.withLock { stats.voiceProcessing == "on" ? engine : nil }.flatMap { $0.isRunning ? $0 : nil }
    }

    private func requireEngine() throws -> AVAudioEngine {
        guard let engine else { throw RecorderError.noInput }
        return engine
    }

    /// Shared by the real start/recovery paths and the offline unit-factory
    /// fixture. CaptureKind is the existing public opt-in parameter Archie
    /// can pass while its dependency remains pinned to the previous revision.
    func startCaptureInput(now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                           note: (String) -> Void = { AppController.note($0) },
                           make: (CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit) throws {
        let epoch = lock.withLock { engineEpoch }
        let requested = kind == .conversation && conversationVoiceProcessingEnabled
        // Keep dictation and Bluetooth's existing device-query/IO sequence.
        let input = requested ? (selectedDevice == .builtIn ? .builtin : route.eligibility()?.0) : nil
        let bluetooth: Bool? = !requested ? false : input == .bluetooth ? true : route.outputIsBluetooth()
        // 1.29.21 (Item 1): the eligible attempt is bounded on the health clock and never retried once given up.
        let eligible = requested && input == .builtin && bluetooth == false
        if eligible, lock.withLock({ stats.voiceProcessingGivenUp }) {
            lock.withLock { stats.voiceProcessing = "unavailable" }
            return try make(.halout).start()
        }
        lock.withLock { voiceProcessingDeadline = eligible ? now() + CaptureVoiceProcessing.startBound : nil; voiceProcessingBufferDeadline = nil
            voiceProcessingStartInFlight = eligible; voiceProcessingStartDeadline = voiceProcessingDeadline; voiceProcessingStartEpoch = epoch }
        defer { lock.withLock { voiceProcessingStartInFlight = false } }
        let state = try CaptureVoiceProcessing.start(requested: requested, builtin: input == .builtin,
            bluetooth: bluetooth, make: { mode in
                var unit = try make(mode)
                if mode == .vpio {
                    let start = unit.start
                    unit.start = {
                        try self.lock.withLock {
                            guard self.engineEpoch === epoch else { throw CancellationError() }
                        }
                        try start()
                    }
                }
                return unit
            }, note: note, stateChanged: { state in
                self.lock.withLock {
                    guard self.engineEpoch === epoch else { return }
                    self.stats.voiceProcessing = state.rawValue
                    if state == .fallback { self.voiceProcessingFallbackPending = true }
                }
            }, settle: { adopted in try self.lock.withLock {
                guard self.engineEpoch === epoch else { throw CancellationError() }
                defer { self.voiceProcessingDeadline = nil }
                if adopted {
                    self.stats.voiceProcessing = "on"; self.stats.voiceProcessingGivenUp = false
                    self.voiceProcessingBufferDeadline = now() + CaptureVoiceProcessing.startBound; self.feed.restartInputHealth(at: now())
                }
                return self.voiceProcessingDeadline != nil
            } })
        lock.withLock {
            if engineEpoch === epoch {
                if stats.voiceProcessing == "fallback" { feed.restartInputHealth(at: now()) }
                if eligible, state == .unavailable { stats.voiceProcessingGivenUp = true }
                voiceProcessingFallbackPending = false
            }
        }
    }

    private var voiceProcessingEngine = false
    var fallbackBuiltInSelector = CaptureBuiltInSelector()

    private func builtInHardwareFormatValid() throws -> Bool {
        try captureObjC {
            let hardware = try requireEngine().inputNode.inputFormat(forBus: 0)
            return hardware.sampleRate > 0 && hardware.channelCount > 0
        }
    }

    private func explicitlySelectBuiltIn() throws {
        try captureObjC { try AudioDevices.selectBuiltIn(on: requireEngine().inputNode) }
    }

    private func selectPlainBuiltIn(budget: CaptureBuiltInSelector.Budget?) throws {
        if let budget {
            try fallbackBuiltInSelector.run(budget: budget, hardwareFormatValid: builtInHardwareFormatValid,
                select: explicitlySelectBuiltIn, note: { AppController.note($0) })
        } else {
            try AudioDevices.selectBuiltIn(on: requireEngine().inputNode)
        }
    }

    /// `make`: the start-unit factory (nil = `makeCaptureInputUnit`; the 1.29 offline seam supplies its fake engine's).
    private func installTapAndStart(make: ((CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit)? = nil) throws {
        let make = make ?? offlineConversationEngine?.make ?? makeCaptureInputUnit
        // A configuration notification must not re-enable the graph this capture rejected.
        if lock.withLock({ stats.voiceProcessing == "fallback" }) {
            try make(.halout).start()
        } else {
            try startCaptureInput(make: make)
        }
    }

    private func makeCaptureInputUnit(_ mode: CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit {
        if mode == .vpio {
            var vpFormat: AVAudioFormat?
            return CaptureInputUnit(start: {
                do { try self.installConvertingTapAndStart(reconcilingStaleOutput: false, vpFormat: vpFormat) }
                catch { throw CaptureVoiceProcessing.Refusal(reason: "start_refused", code: (error as NSError).code) }
            }, dispose: {
                self.teardownEngine()
            }, configure: { ducking in
                do {
                    try captureObjC {
                        let input = try self.requireEngine().inputNode
                        // A throwing enable can leave the graph partially changed too.
                        self.voiceProcessingEngine = true
                        if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
                        guard input.isVoiceProcessingEnabled else {
                            throw CaptureVoiceProcessing.Refusal(reason: "enable_refused")
                        }
                        // 1.29.14: wire VPIO's output (mixer → output) before start, so a host speech player
                        // joins this unit's echo reference without re-wiring a running graph.
                        let engine = try self.requireEngine(), rate = [input.outputFormat(forBus: 0).sampleRate, engine.outputNode.outputFormat(forBus: 0).sampleRate].first { $0 > 0 } ?? 48_000
                        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { throw CaptureVoiceProcessing.Refusal(reason: "enable_refused") }
                        vpFormat = format; engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
                    }
                } catch {
                    throw CaptureVoiceProcessing.Refusal(reason: "enable_refused")
                }
                do {
                    try captureObjC {
                        let input = try self.requireEngine().inputNode
                        input.voiceProcessingOtherAudioDuckingConfiguration = ducking
                        let actual = input.voiceProcessingOtherAudioDuckingConfiguration
                        guard !actual.enableAdvancedDucking.boolValue, actual.duckingLevel == .min else {
                            throw CaptureVoiceProcessing.Refusal(reason: "ducking_refused")
                        }
                    }
                } catch {
                    throw CaptureVoiceProcessing.Refusal(reason: "ducking_refused")
                }
            }, hardwareChannels: {
                try captureObjC { try self.requireEngine().inputNode.inputFormat(forBus: 0).channelCount }
            })
        }
        return CaptureInputUnit(start: {
            let fallback = self.lock.withLock { self.stats.voiceProcessing == "fallback" }
            let budget = fallback ? CaptureBuiltInSelector.Budget() : nil
            if self.voiceProcessingEngine { self.teardownEngine() }
            if self.lock.withLock({ self.engine == nil }) {
                try self.rebuild()
                if !fallback, self.selectedDevice == .builtIn {
                    try self.selectPlainBuiltIn(budget: budget)
                }
            }
            if let budget {
                return try self.fallbackBuiltInSelector.startFallback(budget: budget,
                    hardwareFormatValid: self.builtInHardwareFormatValid,
                    select: self.explicitlySelectBuiltIn, rebuild: self.rebuild,
                    start: { try self.installLegacyTapAndStart(fallbackBudget: budget) },
                    note: { AppController.note($0) })
            }
            try self.installLegacyTapAndStart(fallbackBudget: budget)
        }, dispose: {})
    }

    private func installLegacyTapAndStart(fallbackBudget: CaptureBuiltInSelector.Budget? = nil) throws {
        // v1.10 (L1): on Bluetooth after the first configuration notification, no rebuild and no
        // client-format alignment: the tap takes the node's own format and `consume` converts it.
        if lock.withLock({ ioGuard.convertsInTap }) { return try installConvertingTapAndStart() }
        try captureObjC {
            let plan = try TapFormatPlan.run(device: selectedDevice, formats: {
                let input = try requireEngine().inputNode
                let hardware = input.inputFormat(forBus: 0), output = input.outputFormat(forBus: 0)
                let hw = TapFormatPlan.Format(sampleRate: hardware.sampleRate, channels: hardware.channelCount)
                let out = TapFormatPlan.Format(sampleRate: output.sampleRate, channels: output.channelCount)
                // The fallback owns the wait/rebuild/select budget. Do not let the
                // ordinary format plan rebuild immediately into another unbound node.
                if fallbackBudget != nil, !hw.isValid { throw TapFormatPlan.Mismatch(hardware: hw, output: out) }
                return (hw, out)
            }, align: {
                try ioOp(.align) { try AudioDevices.alignClientFormat(on: requireEngine().inputNode) }
            }, rebuild: {
                try rebuild()
                if fallbackBudget != nil || selectedDevice == .builtIn { try selectPlainBuiltIn(budget: fallbackBudget) }
            })
            let input = try requireEngine().inputNode
            let hardware = input.inputFormat(forBus: 0)
            if case .ready(aligned: true, _) = plan {
                AppController.note("builtin_format_aligned=1 fmt=\(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch")
            }
            if stats.startFormat.isEmpty {
                stats.startFormat = "\(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch"
            }
            let prepared: AVAudioConverter?
            do { prepared = try makeHeadsetConverter(from: hardware) } catch {
                headsetNativeFailed(error)
                prepared = nil                     // `consume` builds one from the first buffer's format
            }
            lock.withLock { converter = prepared }
            let token = CaptureEpoch()
            lock.withLock { tapEpoch = token }
            tapInstalled = true // remove even if installTap partially changes state then raises
            input.installTap(onBus: 0, bufferSize: 1024, format: hardware) { [weak self] buffer, time in
                self?.consume(buffer, time: time, epoch: token)
            }
            try requireEngine().prepare()
            try ioOp(.start) { try requireEngine().start() }
        }
    }

    /// 1.29.2: why a conversation's in-place apply did not start natively (its caller falls back to the rebuild).
    /// Rendered on the `conv_apply=` line as `err=dictate.in_place_format:<1 invalid hardware | 2 output not reconciled>`.
    struct InPlaceFormatError: CustomNSError, CustomStringConvertible {
        static let errorDomain = "dictate.in_place_format"
        let errorCode: Int
        let reason: String
        var description: String { "in_place_format:\(reason)" }
    }

    /// 1.29.3: every plain stopped graph may re-pin a stale output bus (the HFP bring-up stopped it).
    /// Running graphs and VPIO graphs retain native format ownership and the nil-format tap.
    private func mayReconcileStaleOutput() -> Bool {
        // VPIO owns its format; stats.voiceProcessing is still "off" during its initial start.
        guard !voiceProcessingEngine else { return false }
        // FR1-B: "fallback" is the same plain `.halout` engine after VPIO was refused.
        let plain = lock.withLock { ["off", "unavailable", "fallback"].contains(stats.voiceProcessing) }
        return plain && engineNative.isRunning() == false
    }

    /// The hands-off re-attach: tap in the input node's current output format (`nil`: the bus is left as it is),
    /// converted to 24 kHz per buffer in `consume`. A nil tap never fixes a stale output bus: when the hardware rate
    /// or channel count differs from the node's output format, `AVAudioEngine.start()` throws
    /// `com.apple.coreaudio.avfaudio -10868` (the 11-06 gen-1 failure: hw 16 kHz, out 44.1 kHz).
    ///
    /// 1.29.3: decide the rule here for every plain stopped graph. On a mismatch, install the freshly read hardware
    /// format and verify the node's output before prepare/start. Equal formats keep `nil`.
    /// Invalid hardware (0 Hz / 0 channels) throws dictate.in_place_format code 1 before native start; on a dictation
    /// retap this becomes config_retap_error → .failed → the same restart request previously made for -10868.
    private func installConvertingTapAndStart(reconcilingStaleOutput: Bool? = nil, vpFormat: AVAudioFormat? = nil) throws {
        let reconciling = reconcilingStaleOutput ?? mayReconcileStaleOutput()
        let native = engineNative                  // 1.29: this recorder's AVAudioEngine (or the offline seam's fake)
        try captureObjC {
            let (hardware, output) = try native.formats()
            let mismatch = hardware.sampleRate != output.sampleRate || hardware.channelCount != output.channelCount
            if mismatch {
                AppController.note("bt_reattach_converted=1 hw=\(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch out=\(Int(output.sampleRate))Hz/\(output.channelCount)ch")
            }
            var requested: AVAudioFormat? = vpFormat
            // T5-h: on every eligible plain stopped graph the hardware is validated BEFORE tap/prepare/start, independently
            // of equality (an equal 0 Hz / 0 ch pair is as unusable as a mismatched one). VALID equal formats keep the nil tap.
            if reconciling {
                guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
                    AppController.note("bt_reattach_format_refused=1 reason=invalid_hardware hw=\(Int(hardware.sampleRate))Hz/\(hardware.channelCount)ch")
                    throw InPlaceFormatError(errorCode: 1, reason: "invalid_hardware")
                }
                if mismatch { requested = hardware }
            }
            lock.withLock { converter = nil }      // built from the first buffer's own format
            let token = CaptureEpoch()
            lock.withLock { tapEpoch = token }
            tapInstalled = true
            try native.installTap(requested) { [weak self] buffer, time in
                self?.consume(buffer, time: time, epoch: token)
            }
            if let requested, reconciling {
                let after = try native.formats().output
                noteRetap("bt_reattach_reformatted=1 hw=\(Int(requested.sampleRate))Hz/\(requested.channelCount)ch out_before=\(Int(output.sampleRate))Hz/\(output.channelCount)ch out_after=\(Int(after.sampleRate))Hz/\(after.channelCount)ch")
                guard after.sampleRate == requested.sampleRate, after.channelCount == requested.channelCount else {
                    throw InPlaceFormatError(errorCode: 2, reason: "output_not_reconciled")
                }
            }
            try native.prepare()
            try ioOp(.start) { try native.start() }
        }
    }

    private func removeTap() throws {
        guard tapInstalled else { return }
        defer { tapInstalled = false; lock.withLock { tapEpoch = CaptureEpoch() } }
        let native = engineNative
        try captureObjC { try native.removeTap() }
    }

    /// Continue cleanup after any individual exception, including a partial tap install.
    /// `counted`: the caller already recorded this stop (`stop()` counts its own teardown).
    private func teardownEngine(counted: Bool = false) {
        recording = false
        let unit: HeadsetCapture? = lock.withLock {
            if engine != nil || headsetUnitActive, !counted { ioGuard.record(.stop) }
            captureRunning = false; converter = nil; tapEpoch = CaptureEpoch()
            boundInput = nil; inPlaceApplies = 0     // 1.29: a disposed engine is bound to nothing
            headsetIOStartedAt = nil
            defer { headsetUnitActive = false }
            return headsetUnitActive ? headsetUnit : nil
        }
        // v1.12 (L3): the AUHAL arm's client; stop() returns once its hardware is released.
        if let unit {
            unit.stop()
            lock.withLock { ioGuard.finished(.stop, ok: true) }
            return
        }
        let hadEngine = lock.withLock { engine != nil }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        // Drop even a poisoned engine; replacing it here would allocate while idle.
        defer { voiceProcessingEngine = false; lock.withLock { engine = nil; engineIdentity = CaptureEpoch() } }
        let calls: [() throws -> Void] = [
            { try self.removeTap() },
            { try captureObjC { self.engine?.stop() } },
            {
                if self.voiceProcessingEngine {
                    CaptureVoiceProcessing.disableBeforeTeardown({
                        try self.requireEngine().inputNode.setVoiceProcessingEnabled(false)
                    }, note: { AppController.note($0) })
                }
            },
            { try captureObjC { self.engine?.reset() } }
        ]
        let clean = CaptureConfigurationRecovery.teardown(calls) {
            AppController.note("mic_teardown_error=\($0 as NSError)")
        }
        if hadEngine {
            lock.withLock { ioGuard.finished(.stop, ok: clean) }
            // 1.29.2 D1 (diagnostics only): whether every native teardown call succeeded; nil engine is not proof.
            AppController.note("headset_teardown_complete ok=\(clean ? 1 : 0)")
        }
    }

    /// v1.12 (L3): start the explicit-device AUHAL headset client on the headset's UID. Its frames
    /// enter through the same arbitration as the engine's tap (`acceptConverted`, tap token).
    private func startHeadsetUnit(epoch: CaptureEpoch) throws {
        guard let device = lock.withLock({ headsetDevice }), let uid = route.uid(device) else {
            throw RecorderError.noInput
        }
        let token = CaptureEpoch()
        let unit: HeadsetCapture = lock.withLock {
            if headsetUnit == nil { headsetUnit = makeHeadset() }
            tapEpoch = token
            return headsetUnit!
        }
        unit.onFrames = { [weak self] chunk, time, stamped in
            guard stamped === epoch, let self else { return }
            self.headsetUnitFirstBuffer(epoch: epoch, token: token)
            self.acceptConverted(chunk, at: time, source: .headset, epoch: epoch, tap: token)
        }
        unit.onEvent = { [weak self] event, stamped in
            guard stamped === epoch else { return }
            self?.headsetUnitEvent(event, epoch: epoch, token: token)
        }
        do {
            try ioOp(.start) { try unit.start(deviceUID: uid, epoch: epoch) }
        } catch {
            AppController.note("headset_backend=auhal start_error=\(error)")
            throw error
        }
        let live = lock.withLock { () -> Bool in
            guard engineEpoch === epoch, tapEpoch === token else { return false }
            headsetUnitActive = true
            return true
        }
        if !live { unit.stop(epoch: epoch); throw CancellationError() }
        tapInstalled = false
        if stats.startFormat.isEmpty, let format = lock.withLock({ instrumentation.formatEpochs.last }) {
            stats.startFormat = "\(Int(format.sampleRate))Hz/\(format.channels)ch"
        }
    }

    /// The AUHAL arm's first buffer: the same `first_buffer_ms` / `onFirstBuffer` the engine tap
    /// gives (the lifecycle's first-buffer watchdog listens for it).
    private func headsetUnitFirstBuffer(epoch: CaptureEpoch, token: CaptureEpoch) {
        let first: Bool = lock.withLock {
            guard captureRunning, tapEpoch === token, stats.firstBufferMs == nil else { return false }
            stats.firstBufferMs = elapsedMs()
            return true
        }
        guard first else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.engineEpoch === epoch && self.captureRunning && self.tapEpoch === token }) else { return }
            self.onFirstBuffer?()
        }
    }

    /// v1.12 (L3): the AUHAL client's state transitions — counted and noted; recovery stays with
    /// the guard's observation (a stopped or silent client opens an obligation on the health clock).
    private func headsetUnitEvent(_ event: HeadsetCaptureEvent, epoch: CaptureEpoch, token: CaptureEpoch) {
        let now = ProcessInfo.processInfo.systemUptime
        let current = lock.withLock { () -> Bool in
            guard engineEpoch === epoch, tapEpoch === token else { return false }
            switch event {
            case .started(_, let rate, let channels):
                instrumentation.format(sampleRate: rate, channels: channels, at: now)
            case .formatChanged(_, let rate, let channels):
                instrumentation.format(sampleRate: rate, channels: channels, at: now)
                stats.formatChanges += 1
                _ = ioGuard.configurationChanged(at: now, engineRunning: true)    // a format generation, no auto-stop
            default: break
            }
            return true
        }
        guard current else { return }
        switch event {
        case .started(let uid, let rate, let channels):
            AppController.note("headset_backend=auhal started=1 uid=\(uid) fmt=\(Int(rate))Hz/\(channels)ch")
        case .formatChanged(let generation, let rate, let channels):
            AppController.note("headset_format_changed=\(generation) fmt=\(Int(rate))Hz/\(channels)ch")
        case .formatInvalid(let generation): AppController.note("headset_format_invalid=\(generation)")
        case .deviceLost: AppController.note("headset_device_lost=1")
        case .callbacksStopped: AppController.note("headset_callbacks_stopped=1")
        case .converterFailed: AppController.note("headset_convert_error=auhal")
        case .stopped: break
        }
    }

    /// An engine operation, counted as attempted and then completed or failed (v1.12 L2).
    private func ioOp<T>(_ op: HeadsetIOGuard.Op, _ body: () throws -> T) rethrows -> T {
        lock.withLock { ioGuard.record(op) }
        do {
            let value = try body()
            lock.withLock { ioGuard.finished(op, ok: true) }
            return value
        } catch {
            lock.withLock { ioGuard.finished(op, ok: false) }
            throw error
        }
    }

    /// Uses the same serial teardown as stop; also invalidates in-flight starts.
    public func release() { _ = stop() }

    private func elapsedMs() -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000)
    }

    /// Reset the shared 24 kHz pipeline at the recording boundary (second tap).
    /// The engines may already be running (started on the first ⌥ tap): keep the
    /// ring's audio from boundary − 150 ms; earlier pre-roll is discarded.
    /// v1.8: the health clock starts here.
    public func resetCapture() {
        let (kept, epoch): (Int, CaptureEpoch) = lock.withLock {
            let boundary: TimeInterval
            if captureKind == .conversation && selectedDevice == .builtIn {
                boundary = builtinConversationClock()
            } else {
                boundary = ProcessInfo.processInfo.systemUptime
            }
            captureBoundary = boundary
            let preRoll = feed.recordingStarted(at: boundary)
            samples.removeAll(keepingCapacity: true)
            if retainsCapturedSamples { samples.append(contentsOf: preRoll) }
            keptFrameCount = preRoll.count
            failureReported = false
            stats.builtinFramesAfterFallback = stats.voiceProcessing == "fallback" ? preRoll.count : 0
            pendingPCM = WAVEncoder.pcm16(from: preRoll)
            levelTimer?.cancel()
            levelTimer = nil
            meter.clearBatch()
            return (preRoll.count, engineEpoch)
        }
        if kept > 0 { AppController.note("tap2_to_first_kept_buffer_ms=0 kept_src=ring preroll_frames=\(kept)") }
        startHealthClock(epoch: epoch)
    }

    /// v1.12 (L2): the health clock observed the headset client stopped (or its IO ceased) with an
    /// open obligation: one admitted re-attach — a retap on the engine arm, a unit restart on AUHAL.
    private func obligationReattach(epoch: CaptureEpoch) {
        if kind == .conversation { observeConversationRoute(epoch: epoch); return }
        let now = ProcessInfo.processInfo.systemUptime
        let (identity, unitArm, reason, live): (CaptureEpoch, Bool, String, Bool) = lock.withLock {
            (engineIdentity, instrumentation.backend == .auhal, ioGuard.obligation?.reason.rawValue ?? "none",
             engineEpoch === epoch && captureRunning && !restarting && (engine != nil || offlineConversationEngine != nil || headsetUnitActive))
        }
        guard live, recording, lock.withLock({ episode.admitReattach(at: now) }) else {
            lock.withLock { if episode.budgetSpent { ioGuard.reattachUnavailable() } else { ioGuard.reattachDeclined() } }
            return
        }
        AppController.note("bt_recovery=reattach path=obligation reason=\(reason)")
        guard unitArm else {
            configurationChanged(identity: identity, epoch: epoch, queued: false, notifiedAt: now, admitted: true)
            return
        }
        verifyFrames(epoch: epoch, since: now, path: .configuration)
        teardownEngine()
        var started = false
        do {
            try headsetStartInFlight(epoch: epoch) { try startHeadsetUnit(epoch: epoch) }
            started = lock.withLock {
                CaptureConfigurationRecovery.activate(epoch: epoch, current: engineEpoch) { captureRunning = true }
            }
            if started { recording = true }
        } catch {
            AppController.note("headset_reattach_error=\(error)")
        }
        lock.withLock {
            ioGuard.reattachFinished(started: started, at: now)
            if !started, engineEpoch === epoch, episode.isRunning { verifying = nil; settledLocked(.failed) }
        }
    }

    private func startHealthClock(epoch: CaptureEpoch) {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            if !builtinConversationAutomaticTimers { return }
        }
        let timer = DispatchSource.makeTimerSource(queue: healthQueue)
        timer.schedule(deadline: .now() + CaptureHealth.tickInterval, repeating: CaptureHealth.tickInterval)
        timer.setEventHandler { [weak self] in self?.healthTick(epoch: epoch) }
        lock.withLock {
            healthTimer?.cancel()
            healthTimer = timer
        }
        timer.resume()
    }

    /// L2: one 100 ms evaluation, independent of any tap callback.
    private func healthTick(epoch: CaptureEpoch) {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            builtinConversationHealthTick(epoch: epoch)
            return
        }
        // Do not probe a graph while its fallback device is still settling.
        if lock.withLock({ engineEpoch !== epoch || voiceProcessingFallbackPending || routeApplying || routeGeneration != appliedRouteGeneration }) { return }
        let inFlight: (Bool, String?) = lock.withLock {
            guard engineEpoch === epoch, voiceProcessingStartInFlight else { return (false, nil) }
            return (true, voiceProcessingStartTimeoutLocked(at: ProcessInfo.processInfo.systemUptime))
        }
        if let note = inFlight.1 { AppController.note(note) }
        let unit: BuiltinCapture? = lock.withLock { builtinActive && engineEpoch === epoch ? builtin : nil }
        // Device read-back every tick (L1): a mismatch marks the built-in dead, never ignored.
        let check = unit?.deviceCheck()
        // v1.12 (L2): the headset client's observed IO state (engine or AUHAL unit).
        let probe: (AVAudioEngine?, HeadsetCapture?) = lock.withLock { (engine, headsetUnitActive ? headsetUnit : nil) }
        let headsetRunning: Bool?
        if inFlight.0 { headsetRunning = nil }
        else if offlineConversationEngine != nil, probe.1 == nil {
            headsetRunning = engineNative.isRunning() ?? false
        } else {
            headsetRunning = probe.1.map { $0.isRunning } ?? probe.0.map { engine in
                (try? captureObjC { engine.isRunning }) ?? false
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard engineEpoch === epoch, feed.bridge.isRecording else { lock.unlock(); return }
        var obligationDue = false, escalate = false
        if episode.bluetooth, captureRunning, !restarting, let headsetRunning {
            switch ioGuard.observe(at: now, engineRunning: headsetRunning) {
            case .reattach: obligationDue = true
            case .escalate: escalate = true
            default: break
            }
        }
        var driftNote: String?
        var rebuild: BuiltinReplacement?
        // v1.27 (B1): only the current, started unit's read-back counts; unreadable is read again next tick,
        // and a genuine drift while the headset is still starting replaces the unit once.
        if builtinActive, let unit, unit === builtin, let check, !builtinDriftNoted {
            switch BuiltinWatch.judge(check, headsetStarting: feed.health.headsetStarting(at: now), rebuilt: builtinRebuilt) {
            case .none: builtinUnreadable = false
            case .recheck:
                if !builtinUnreadable { driftNote = check.note }
                builtinUnreadable = true
            case .rebuild:
                driftNote = check.note
                rebuild = prepareBuiltinRebuildLocked()
            case .dead(let problem):
                builtinDriftNoted = true
                feed.deviceProblem(.builtin, problem)
                driftNote = check.note
            }
        }
        let (out, fallback) = inputHealthTickLocked(at: now)
        for note in out.notes {
            if note.hasPrefix("bridge_switch=headset") { instrumentation.takeover(at: now) }
            if note.hasPrefix("bridge_switchback=") { instrumentation.fallback(at: now) }
        }
        deliverLocked(out.frames)
        var deadUnit: (BuiltinCapture, DispatchQueue)?
        if out.stopBuiltin, builtinActive { builtinActive = false; deadUnit = (builtin, builtinQueue) }
        if out.failure != nil { healthTimer?.cancel(); healthTimer = nil }
        lock.unlock()
        delivery.drain()
        if let driftNote { AppController.note(driftNote) }
        if let rebuild { rebuildBuiltin(rebuild, reason: .drift, epoch: epoch) }
        out.notes.forEach { AppController.note($0) }
        if let (unit, queue) = deadUnit { stopBuiltinUnit(unit, queue: queue, epoch: epoch) }
        if fallback {
            onExecutor { [weak self] in
                guard let self else { return }
                do {
                    try self.recoverVoiceProcessingInput(epoch: epoch,
                        now: { ProcessInfo.processInfo.systemUptime }, make: self.makeCaptureInputUnit)
                } catch {
                    self.teardownEngine()
                    self.lock.withLock {
                        if self.engineEpoch === epoch { self.voiceProcessingFallbackPending = false }
                    }
                    self.reportEngineFailure(epoch: epoch)
                }
            }
        }
        if obligationDue { onExecutor { [weak self] in self?.obligationReattach(epoch: epoch) } }
        if escalate {
            // v1.12 (L2): the obligation's re-attach brought no IO — one restart through the episode.
            AppController.note("bt_recovery=escalate path=obligation")
            requestHeadsetRestart(epoch: epoch, path: .restart, escalation: true)
        }
        if let failure = out.failure { reportFailureOnce(failure, epoch: epoch) }
    }

    /// Called under the recorder lock by both the independent health clock and offline fixtures.
    private func inputHealthTickLocked(at now: TimeInterval) -> (CaptureFeed.TickOutput, Bool) {
        if voiceProcessingFallbackPending { return (CaptureFeed.TickOutput(), false) }
        if stats.voiceProcessing == "on", let deadline = voiceProcessingBufferDeadline, stats.firstBufferMs == nil, now >= deadline {
            voiceProcessingBufferDeadline = nil
            voiceProcessingFallbackPending = true
            // Reject late callbacks from the graph we just decided to discard.
            tapEpoch = CaptureEpoch()
            return (CaptureFeed.TickOutput(), true)
        }
        var out = feed.tick(at: now)
        if let note = voiceProcessingStartTimeoutLocked(at: now) { out.notes.append(note) }
        return (out, false)
    }

    private func voiceProcessingStartTimeoutLocked(at now: TimeInterval) -> String? {
        guard let deadline = voiceProcessingDeadline, now >= deadline else { return nil }
        voiceProcessingDeadline = nil
        stats.voiceProcessing = "unavailable"
        stats.voiceProcessingGivenUp = true
        return "voice_processing=unavailable reason=start_timeout"
    }

    /// Runs on the engine executor, with the same epoch, lease and accumulated PCM.
    private func recoverVoiceProcessingInput(epoch: CaptureEpoch, now: () -> TimeInterval,
        make: (CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit) throws {
        guard lock.withLock({ engineEpoch === epoch && voiceProcessingFallbackPending }) else { return }
        _ = try CaptureVoiceProcessing.startFallback(reason: "no_input", make: make,
            note: { AppController.note($0) }, stateChanged: { state in
                self.lock.withLock { if self.engineEpoch === epoch { self.stats.voiceProcessing = state.rawValue } }
            })
        let resumed = lock.withLock {
            guard engineEpoch === epoch else { return false }
            feed.restartInputHealth(at: now())
            voiceProcessingFallbackPending = false
            captureRunning = true
            return true
        }
        if resumed { recording = true }
        else { teardownEngine() }
    }

    /// Hardware-free fixture boundary: the real input policy, lease, feed and health path.
    /// No timer or AVAudioEngine is allocated; the test drives ticks and supplies units.
    func offlineStartInput(at time: TimeInterval,
        now: (() -> TimeInterval)? = nil,
        note: (String) -> Void = { AppController.note($0) },
        bridge: Bool = false,
        make: (CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit) throws {
        let epoch = lock.withLock { engineEpoch }
        try holdLease(epoch: epoch, wait: 0)
        lock.withLock {
            stats = CaptureStats()
            retapNotes.removeAll(); retapErrors.removeAll()   // T5-i: diagnostics are per capture
            keptFrameCount = 0
            failureReported = false
            routeGeneration = 0
            appliedRouteGeneration = 0
            routeApplying = false
            observedRoute = nil
            boundInput = nil; inPlaceApplies = 0
            feed.start(defaultInput: .builtin, hasBuiltin: true, epoch: epoch)
            feed.sourceStarted(.headset, at: time)
            captureBoundary = time
            _ = feed.recordingStarted(at: time)
        }
        // 1.29.2 D1 fixture: production's start-time bridge/episode/guard configuration and the lease's headset part
        // (`start` runs both before the input starts), so a dictation fixture's headset recovery runs the real episode
        // and its release waits for the headset teardown. Default: unchanged.
        if bridge {
            configureBridge(device: selectedDevice, epoch: epoch)
            _ = lock.withLock { lease?.started(.headset) }
        }
        try startCaptureInput(now: now ?? { time }, note: note, make: make)
        let settledRoute = route.effectiveRoute()
        // 1.29: the offline engine seam's activation runs production's binding bookkeeping (no seam: unchanged).
        let binding = offlineConversationEngine == nil ? nil
            : conversationActivationBinding(bluetooth: route.eligibility()?.0 == .bluetooth)
        lock.withLock { captureRunning = true; observedRoute = settledRoute; boundInput = binding }
        // Match live start's recording liveness for hardware-free configuration notifications.
        if offlineConversationEngine != nil { recording = true }
        if kind == .conversation { installConversationRouteWatch(epoch: epoch) }
    }

    /// 1.29 offline seam: the production converting tap + start on the seam's fake engine (a test's start unit calls this).
    func offlineInstallConvertingTapAndStart() throws { try installConvertingTapAndStart() }

    /// Hardware-free configuration observer/obligation boundary. Uses the production watched executor.
    /// Returns only after completion, or false after a bounded 5 s wait. Call outside the executor.
    /// `completion` snapshots the retap before queued restart work can run.
    /// `admitted: false` also lets fixtures drive the real notification's format-generation/admission policy.
    @discardableResult
    func offlineConfigurationReattach(at now: TimeInterval, admitted: Bool = true, completion: (() -> Void)? = nil) -> Bool {
        let done = DispatchSemaphore(value: 0)
        onExecutor { [self] in
            let (identity, epoch) = lock.withLock { (engineIdentity, engineEpoch) }
            configurationChanged(identity: identity, epoch: epoch, queued: false, notifiedAt: now, admitted: admitted)
            completion?()
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success
    }

    /// The same graph marker assigned by the real VPIO configure, before its start/state callback.
    func offlineVoiceProcessingConfigure() { voiceProcessingEngine = true }

    /// Count the injected native start through the same operation guard as the live engine.
    func offlineInputStarted(_ start: () throws -> Void) rethrows { try ioOp(.start, start) }

    func offlineHealthTick() { healthTick(epoch: lock.withLock { engineEpoch }) }

    func offlineInputHealthTick(at time: TimeInterval,
        now: (() -> TimeInterval)? = nil,
        make: (CaptureVoiceProcessing.Unit) throws -> CaptureInputUnit) throws -> CaptureFeed.TickOutput {
        let (epoch, evaluation) = lock.withLock { (engineEpoch, inputHealthTickLocked(at: time)) }
        if evaluation.1 { try recoverVoiceProcessingInput(epoch: epoch, now: now ?? { time }, make: make) }
        return evaluation.0
    }

    func offlineInputFrames(_ frames: [Float], at time: TimeInterval, source: CaptureBridge.Source = .headset) -> [Float] {
        lock.withLock {
            guard captureKind != .conversation || (!routeApplying && routeGeneration == appliedRouteGeneration) else { return [] }
            if !frames.isEmpty, source == .headset, stats.firstBufferMs == nil { stats.firstBufferMs = 0 }
            let out = feed.accept(frames, source: source, at: time, arrivedAt: time, epoch: engineEpoch)
            deliverLocked(out.frames)
            return out.frames
        }
    }

    /// Manual delivery boundary for deterministic fixtures; live callbacks drain after unlocking.
    func offlineDrainPCM() { delivery.drain() }

    @discardableResult public func stop() -> [Float] {
        // Invalidates a queued/in-flight start without waiting for AVAudioEngine.
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        let stoppedEpoch = engineEpoch
        let vpStartDeadline = voiceProcessingStartInFlight ? voiceProcessingStartDeadline : nil
        flushEpoch = stoppedEpoch
        flushBuiltinTap = builtinBindVerified && !failureReported ? tapEpoch : nil
        engineEpoch = CaptureEpoch()
        voiceProcessingFallbackPending = false
        voiceProcessingDeadline = nil
        voiceProcessingBufferDeadline = nil
        verifying = nil
        lifecycleAttemptPending = false
        tapEpoch = CaptureEpoch()
        stats.bridgeMs = feed.bridge.bridgeMs
        stats.bridgeSource = feed.bridge.bridgeSource
        stats.bridgeReason = feed.bridge.reason
        stats.tap2ToFirstKeptMs = feed.bridge.firstKeptMs
        // A second stop (idle-guard release) must not erase the first one's results.
        let live = feed.bridge.state != .off
        if live {
            stats.bridgeSwitchback = feed.bridge.switchbacks
            stats.headsetRestart = feed.bridge.restart?.result
            stats.captureIntervals = feed.evidence.intervalsNote
            stats.speechSections = feed.evidence.finalSpeechSections
            stats.recordingMs = captureBoundary.map { max(0, Int(((now - $0) * 1000).rounded())) } ?? 0
            if stats.voiceProcessing != "fallback" {
                stats.builtinFramesAfterFallback = feed.bridge.builtinFramesAfterFallback
            }
            stats.builtinBackend = feed.bridge.bridgeSource == "none" ? nil : builtin.backend
            // v1.10 (L1): the teardown queued below is this dictation's last stop.
            if engine != nil || headsetUnitActive { ioGuard.record(.stop) }
            stats.ioOps = ioGuard.note
            stats.ioHeld = ioGuard.heldNote
            // v1.12 (L1): v1.11's carrier fields, now read from the per-frame source timeline.
            stats.carrier = feed.timeline.carrierIntervals(endMs: stats.recordingMs)
            stats.headsetCarriedMs = feed.timeline.headsetIntervalMs(endMs: stats.recordingMs)
            stats.captureIntervalsTruncated = feed.evidence.truncated
            stats.kind = captureKind
            stats.carrierFrames = feed.timeline.framesNote
            stats.instrumentation = instrumentation.note(boundary: captureBoundary)
            stats.transientHFP = ioGuard.transientRoute
            stats.btRoute = startRouteNote
        }
        stats.lease = lease?.grantNote ?? stats.lease
        // v1.12 (L1): the lease is released below; it completes when every part acknowledged.
        let releasing = lease
        lease = nil
        leaseEpoch = nil
        if let releasing { lastReleased = releasing }
        // v1.28 FR1-B: only a live Bluetooth session of this lease stamps the release (when its teardown completes).
        let stampsBluetoothRelease = live && episode.bluetooth
        let restartResult = live ? feed.bridge.restart?.result : nil
        let watch = defaultInputWatch                 // removed outside the lock
        let conversationWatch = conversationRouteWatch
        conversationRouteWatch = nil
        observedRoute = nil
        routeGeneration = 0; appliedRouteGeneration = 0; routeApplying = false
        boundInput = nil; inPlaceApplies = 0
        failureReported = false; overrunDropped = 0; keptFrameCount = 0
        defaultInputWatch = nil
        inputMoved = false
        feed.cancel() // a lone tap's ring is discarded here
        bridgeConfigured = false
        captureBoundary = nil
        captureRunning = false
        converter = nil
        let captured = samples
        let remainder = pendingPCM
        let callback = pcmCallback
        samples.removeAll()
        pendingPCM.removeAll()
        displayPending.removeAll()
        levelTimer?.cancel()
        levelTimer = nil
        healthTimer?.cancel()
        healthTimer = nil
        if captureKind == .conversation && selectedDevice == .builtIn {
            stopBuiltinConversationTimersLocked()
            // FR1 V-F16: the sole-branch guards key on selectedDevice; a reused recorder's next
            // `.default` start must not inherit them. Only this mode resets it (dictation unchanged).
            selectedDevice = .default
        }
        heldBindFailure = nil
        meter.clearBatch()
        let stopUnit: (BuiltinCapture, DispatchQueue)? = builtinActive ? (builtin, builtinQueue) : nil
        // Any earlier stop of the unit (health clock, failed start) is queued here too: the
        // acknowledgement runs after it on the same serial queue.
        let builtinAckQueue = builtinQueue
        let retiredQueues = retiredBuiltinQueues
        retiredBuiltinQueues = []
        builtinActive = false
        var abandonedMs: Int?
        // Its queued teardown would wait forever behind a wedged call (D-b).
        if let busy = builtinWedgedMsLocked() {
            abandonedMs = busy
            builtin = makeBuiltin()
            builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
            builtinWatch = CaptureExecutorWatch()
        }
        lock.unlock()
        withExtendedLifetime((watch, conversationWatch)) {}
        if let abandonedMs { AppController.note("bridge_abandoned=1 busy_ms=\(abandonedMs)") }
        if let restartResult { AppController.note("headset_restart=1 result=\(restartResult)") }
        if !remainder.isEmpty, let callback { delivery.enqueue(remainder, to: callback) }
        delivery.drain()
        lock.withLock { if flushEpoch === stoppedEpoch { flushEpoch = nil; flushBuiltinTap = nil } }
        if let (unit, queue) = stopUnit, abandonedMs == nil { stopBuiltinUnit(unit, queue: queue, epoch: stoppedEpoch) }
        if let releasing {
            releasing.whenSettled { state in
                AppController.note("lease_released=\(releasing.serial) state=\(state == .released ? "released" : "quarantined") \(releasing.note)")
            }
            releasing.release()
            if let deadline = vpStartDeadline {
                let abandon = { [self] in
                    let abandoned = lock.withLock { () -> Bool in
                        guard voiceProcessingStartInFlight, voiceProcessingStartEpoch === stoppedEpoch else { return false }
                        abandonedVoiceProcessingStartValue = true; return true
                    }
                    if abandoned { AppController.note("vp_start_abandoned=1"); releasing.partReleased(.headset) }
                }
                if now >= deadline { abandon() }
                else { healthQueue.asyncAfter(deadline: .now() + (deadline - now) + 0.05, execute: abandon) }
            }
            // A wedged built-in queue never acknowledges: the lease is quarantined, never reused.
            // v1.27 FR1-C: nor does a replaced unit's teardown that never completes — the built-in part is
            // acknowledged only after the current AND every retired queue ran what was queued on it.
            if abandonedMs == nil {
                let teardowns = DispatchGroup()
                for queue in [builtinAckQueue] + retiredQueues {
                    teardowns.enter()
                    queue.async { teardowns.leave() }
                }
                teardowns.notify(queue: .global(qos: .utility)) { releasing.partReleased(.builtin) }
            }
        }
        onExecutor { [self] in
            settleHeadsetIO()
            teardownEngine(counted: live)
            // v1.28 FR1-B: the HFP link starts collapsing now; visible before a waiting start resumes.
            if stampsBluetoothRelease, let serial = releasing?.serial {
                lock.withLock {
                    if serial >= lastBluetoothReleaseSerial {
                        lastBluetoothReleaseSerial = serial
                        lastBluetoothReleaseAt = ProcessInfo.processInfo.systemUptime
                    }
                }
            }
            releasing?.partReleased(.headset)
        }
        return captured
    }

    private func consume(_ buffer: AVAudioPCMBuffer, time: AVAudioTime, epoch token: CaptureEpoch) {
        // The converter must match the buffers actually arriving: a format
        // change under a live tap otherwise yields garbled (resampled-wrong) audio.
        // v1.17 (R4): every native call below runs inside the boundary's Objective-C catching frame —
        // the converter build inside this lock's closure — so an exception drops this buffer with one
        // stage note and leaves no converter behind; the next buffer rebuilds it (same recorder).
        let epoch = lock.withLock { engineEpoch }
        var buildFailure: Error?
        let converter: AVAudioConverter? = lock.withLock {
            guard captureRunning, tapEpoch === token else { return nil }
            if stats.firstBufferMs == nil {
                stats.firstBufferMs = elapsedMs()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lock.withLock({ self.engineEpoch === epoch && self.captureRunning && self.tapEpoch === token }) else { return }
                    // A valid prewarm buffer can be delivered after the second tap.
                    self.onFirstBuffer?()
                }
            }
            instrumentation.format(sampleRate: buffer.format.sampleRate, channels: Int(buffer.format.channelCount),
                                   at: ProcessInfo.processInfo.systemUptime)
            if let current = self.converter, current.inputFormat == buffer.format { return current }
            if self.converter != nil { stats.formatChanges += 1 }
            do { self.converter = try makeHeadsetConverter(from: buffer.format) } catch {
                self.converter = nil               // never keep converting with the old format's converter
                buildFailure = error
            }
            return self.converter
        }
        if let buildFailure { headsetNativeFailed(buildFailure) }
        guard let converter else { return }
        var fed = false
        var error: NSError?
        do {
            let out = try headsetNative.call("output_buffer") { () throws -> AVAudioPCMBuffer in
                let target = converter.outputFormat
                let capacity = Int(Double(buffer.frameLength) * (target.sampleRate / buffer.format.sampleRate)) + 32
                return try NativePCM.buffer(target, capacity: capacity)
            }
            try headsetNative.call("convert") {
                _ = converter.convert(to: out, error: &error) { _, status in
                    if fed {
                        status.pointee = .noDataNow
                        return nil
                    }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
            }
            return finishConsume(out, error: error, time: time, epoch: epoch, token: token)
        } catch {
            // A converter that raised mid-conversion is not reused: the next buffer builds a fresh one.
            if HeadsetNativeFailure.wrap(error).stage == "convert" {
                lock.withLock { if self.converter === converter { self.converter = nil } }
            }
            headsetNativeFailed(error)
        }
    }

    /// The engine arm's converter to 24 kHz mono Float. The target format goes through NativePCM; the
    /// converter is the v1.16 constructor (it accepts every hardware format v1.16 did), and both run
    /// inside the boundary's Objective-C catching frame. Nil when the constructor declines (v1.16).
    private func makeHeadsetConverter(from input: AVAudioFormat) throws -> AVAudioConverter? {
        let target = try headsetNative.call("target_format") {
            try NativePCM.format(.pcmFormatFloat32, rate: Self.sampleRate, channels: 1, interleaved: false)
        }
        return try headsetNative.call("converter") { AVAudioConverter(from: input, to: target) }
    }

    /// One note per failing stage until a buffer converts again: the stage name and the exception
    /// name or error code only — never audio.
    private func headsetNativeFailed(_ error: Error) {
        let failure = HeadsetNativeFailure.wrap(error)
        guard headsetNative.failed(failure) else { return }
        AppController.note("headset_native_error backend=engine stage=\(failure.stage) \(failure.field)")
    }

    private func finishConsume(_ out: AVAudioPCMBuffer, error: NSError?, time: AVAudioTime,
                               epoch: CaptureEpoch, token: CaptureEpoch) {
        if let error { AppController.note("headset_convert_error=\(error.domain):\(error.code)") }
        guard error == nil, let channel = out.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        // AVAudioTime and the AUHAL timestamps share the host-clock domain.
        let hostStart = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) :
            ProcessInfo.processInfo.systemUptime - Double(chunk.count) / Self.sampleRate
        if headsetNative.recovered() { AppController.note("headset_native_recovered=1 backend=engine") }
        headsetNative.converted?(chunk)
        acceptConverted(chunk, at: hostStart, source: .headset, epoch: epoch, tap: token)
    }

    /// Offline harness (tests only): one buffer through the engine arm's own `consume` — this
    /// recorder's lock, converter and native boundary — with a pretend-live tap. No engine, device or audio.
    func offlineHeadsetBuffer(_ buffer: AVAudioPCMBuffer) {
        let token: CaptureEpoch = lock.withLock { captureRunning = true; return tapEpoch }
        consume(buffer, time: AVAudioTime(sampleTime: 0, atRate: buffer.format.sampleRate), epoch: token)
    }

    /// Offline harness (tests only): drain the engine arm's live converter with end-of-stream, so a
    /// test can tell frames the resampler still holds (its trailing look-ahead) from frames lost.
    /// Returns the tail; nothing reaches arbitration. No engine, device or audio.
    func offlineFlushConverter() throws -> [Float] {
        guard let converter = lock.withLock({ self.converter }) else { return [] }
        var tail: [Float] = []
        while true {
            let out = try NativePCM.buffer(converter.outputFormat, capacity: 4_096)
            let status = try NativePCM.convert(converter, to: out) { _, status in
                status.pointee = .endOfStream
                return nil
            }
            tail += Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
            if status == .endOfStream || out.frameLength == 0 { return tail }
        }
    }

    /// Arbitration, accumulation and meter updates share this lock; PCM is enqueued in order
    /// under it and delivered after it (a switch cannot overtake a buffer's delivery).
    private func acceptConverted(_ converted: [Float], at time: TimeInterval,
                                 source: CaptureBridge.Source, epoch: CaptureEpoch,
                                 tap: CaptureEpoch? = nil, builtinUnit: BuiltinCapture? = nil) {
        if lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn }) {
            acceptBuiltinConversationConverted(converted, at: time, epoch: epoch, builtinUnit: builtinUnit)
            return
        }
        lock.lock()
        guard engineEpoch === epoch, tap == nil || (tapEpoch === tap && captureRunning),
              builtinUnit.map({ $0 === builtin }) ?? true,
              captureKind != .conversation || (!routeApplying && routeGeneration == appliedRouteGeneration)
        else { lock.unlock(); return }
        let arrival = ProcessInfo.processInfo.systemUptime
        let peak = converted.reduce(Float(0)) { max($0, abs($1)) }
        // v1.12 (L3): one delivery = one IO callback (tap block, or one AUHAL slot) — both arms alike.
        instrumentation.callback(source)
        instrumentation.frames(source, converted)
        if source == .headset { ioGuard.headsetFrames(converted.count, peak: peak, at: arrival) }
        if source == .headset, var check = verifying, arrival > check.since {
            if check.firstFrame == nil { check.firstFrame = arrival }
            // v1.9: digital zeros are not a recovered headset; v1.12 (L2): nor is one nonzero
            // buffer — the attempt needs the bridge's sustained takeover signal.
            if check.firstSignal == nil, let reached = check.signal.add(frames: converted.count, peak: peak, at: arrival) {
                check.firstSignal = reached
            }
            verifying = check
        }
        let decision = feed.accept(converted, source: source, at: time, arrivedAt: arrival, epoch: epoch)
        if decision.releaseBuiltin || decision.event == .recovered { instrumentation.takeover(at: arrival) }
        if decision.event == .fallback || decision.event == .switchback { instrumentation.fallback(at: arrival) }
        deliverLocked(decision.frames)
        let bridgeMs = feed.bridge.bridgeMs, builtinFrames = feed.bridge.builtinFrames
        let firstKeptMs = decision.firstKept ? feed.bridge.firstKeptMs : nil
        // v1.7: the built-in keeps running after the headset takes over (it is the
        // switchback source) and is released when the dictation stops.
        lock.unlock()
        delivery.drain()
        if decision.restartHeadset { requestHeadsetRestart(epoch: epoch, path: .restart) }
        switch decision.event {
        case .fallback?: AppController.note("bridge_src=builtin_fallback reason=headset_digital_silence")
        case .switchback?: AppController.note("bridge_switchback=1")
        case .recovered?, nil: break
        }
        // v1.13 (L1): every carrier change with both peaks (`bridge_switch=headset reason=recovered …`).
        decision.notes.forEach { AppController.note($0) }
        if let fresh = decision.fallbackFresh {
            AppController.note("fallback_check builtin_fresh_at_fallback=\(fresh ? 1 : 0) builtin_age_ms=\(decision.builtinAgeMs.map(String.init) ?? "none")\(decision.fallbackRefused ? " refused=1" : "")")
        }
        if decision.headsetSignalStart { AppController.note("headset_signal_start=1") }
        if let firstKeptMs {
            AppController.note("tap2_to_first_kept_buffer_ms=\(firstKeptMs) kept_src=\(source == .builtin ? "builtin" : "headset")")
        }
        if decision.releaseBuiltin {
            if let bridgeMs { AppController.note("bridge_ms=\(bridgeMs) bridge_src=builtin builtin_frames=\(builtinFrames)") }
        }
    }

    /// Accumulation, ordered PCM enqueue and meter updates for frames the feed kept. Caller holds `lock`.
    private func deliverLocked(_ chunk: [Float]) {
        var chunk = chunk
        let excess = pendingPCM.count + delivery.pendingCount * Self.chunkSamples + chunk.count - Self.maximumPendingFrames
        if !retainsCapturedSamples, excess > 0 {
            // A slow consumer or a bridge replay (11-17 05:1x: `bridge_replay_truncated_ms=537` → `capture_overrun`
            // → `mic_dead` teardown): drop the oldest undelivered chunks, then the oldest unbatched PCM, then this one's head.
            var dropped = delivery.dropOldest(upTo: (excess + Self.chunkSamples - 1) / Self.chunkSamples) * Self.chunkSamples
            let fromPending = min(max(0, excess - dropped), pendingPCM.count)
            pendingPCM.removeFirst(fromPending); dropped += fromPending
            let fromChunk = min(max(0, excess - dropped), chunk.count)
            chunk.removeFirst(fromChunk); dropped += fromChunk
            overrunDropped += dropped
            let ms = Int(Double(dropped) * 1000 / Self.sampleRate)
            healthQueue.async { AppController.note("capture_overrun_dropped_ms=\(ms)") }   // never from real-time IO
        }
        keptFrameCount += chunk.count
        if retainsCapturedSamples { samples.append(contentsOf: chunk) }
        if stats.voiceProcessing == "fallback" { stats.builtinFramesAfterFallback += chunk.count }
        // Accumulate even before the transcriber attaches; nothing after the
        // recording boundary is discarded during asynchronous hardware startup.
        let pcm16 = WAVEncoder.pcm16(from: chunk)
        pendingPCM.append(contentsOf: pcm16)
        if displayCallback != nil, !pcm16.isEmpty {
            let epoch = engineEpoch, token = tapEpoch   // fix pass (Fable m3): the chunks' own fences, not just the epoch
            if displayPendingFence.map({ $0.0 !== epoch || $0.1 !== token }) ?? true { displayPending.removeAll() }
            displayPendingFence = (epoch, token)
            displayPending += pcm16
        }
        if let display = displayCallback, displayPending.count >= Self.displayMinimumFrames {
            let pcm16 = displayPending, epoch = engineEpoch, token = tapEpoch
            displayPending.removeAll(keepingCapacity: true)
            displayQueue.async { [weak self] in
                guard let self, self.lock.withLock({ self.engineEpoch === epoch && self.tapEpoch === token && !self.failureReported })
                else { return }
                display(pcm16)
            }
        }
        if let callback = pcmCallback {
            while pendingPCM.count >= Self.chunkSamples {
                let pcm = Array(pendingPCM.prefix(Self.chunkSamples))
                pendingPCM.removeFirst(Self.chunkSamples)
                if captureKind == .conversation && selectedDevice == .builtIn {
                    enqueueBuiltinConversationPCM(pcm, callback: callback)
                    continue
                }
                let epoch = engineEpoch
                delivery.enqueue(pcm) { [weak self] frames in
                    guard let self, self.lock.withLock({ self.engineEpoch === epoch || self.flushEpoch === epoch }) else { return }
                    callback(frames)
                }
            }
        }
        if !chunk.isEmpty {
            meter.append(db: WisprLevel.db(samples: chunk), at: ProcessInfo.processInfo.systemUptime)
            if levelTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: .main)
                timer.schedule(deadline: .now() + WisprLevel.batchSeconds, repeating: WisprLevel.batchSeconds)
                timer.setEventHandler { [weak self] in self?.postLevelBatch() }
                levelTimer = timer
                timer.resume()
            }
        }
    }

    private func postLevelBatch() {
        let mean = lock.withLock { meter.batch(at: ProcessInfo.processInfo.systemUptime) }
        if let mean { onLevel?(mean) }
    }

    // MARK: - Built-in conversation only (D1–D6)

    public static let builtinBindFailureLimit: TimeInterval = 0.3
    public static let builtinFirstAudioLimit = SoleBuiltinFirstAudio.limit
    /// Once per built-in conversation attempt, on the recorder's health queue. A route apply or
    /// resetCapture does not renew the deadline. The verdict observes Float samples before PCM encoding.
    public var onBuiltinFirstAudio: ((BuiltinFirstAudioVerdict) -> Void)? {
        get { lock.withLock { builtinFirstAudioHandler } }
        set { lock.withLock { builtinFirstAudioHandler = newValue } }
    }
    private var builtinFirstAudioHandler: ((BuiltinFirstAudioVerdict) -> Void)?
    private var soleBuiltinRestarts = SoleBuiltinRestartPolicy()
    private var soleBuiltinFirstAudio = SoleBuiltinFirstAudio()
    private var builtinFirstAudioTimer: DispatchSourceTimer?
    private var builtinBindTimer: DispatchSourceTimer?
    private var builtinBindVerified = false
    private var builtinBindReattempted = false
    private var builtinFormatPending = false
    private var builtinRestartInFlight = false
    private var builtinBindDetectedAt: TimeInterval?
    private var builtinBindDetectedFrom: UInt32?
    private var builtinBindDetectedExpected: UInt32?
    private var appliedRouteFingerprint: String?
    private var builtinConversationNotes: [String] = []
    /// FR1 U2: the sole built-in bind failure not yet handed to the host. Exactly one of the async
    /// `onCaptureFailure` delivery or a throwing route apply takes it (raised during an apply: only the apply).
    private var heldBindFailure: CaptureFailure?
    /// FR1 U8 (V-F10): the conversation's first native start has been requested and has not returned yet.
    private var builtinFirstStartPending = false
    private let builtinFailureQueue = DispatchQueue(label: "dictate.builtin.failure", qos: .userInitiated)
    var builtinConversationDiagnostics: [String] { lock.withLock { builtinConversationNotes } }
    var builtinConversationAutomaticTimers = true
    var builtinConversationClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var hasAllocatedEngine: Bool { lock.withLock { engine != nil } }
    var hasConfigurationObserver: Bool { lock.withLock { configObserver != nil } }
    var activeRouteGeneration: UInt64 { lock.withLock { routeGeneration } }
    var activeAppliedRouteGeneration: UInt64 { lock.withLock { appliedRouteGeneration } }
    var activeInputChoice: MicChoice { lock.withLock { selectedDevice } }

    private var isBuiltinConversationRunning: Bool {
        let state = lock.withLock { (captureRunning && builtinActive && !failureReported, builtin) }
        return state.0 && state.1.started
    }

    private func noteBuiltinConversation(_ line: String) {
        lock.withLock { builtinConversationNotes.append(line) }
        AppController.note(line)
    }

    private func stopBuiltinConversationTimersLocked() {
        // The recorder can next be used for dictation. Do not carry this mode's optional
        // format listener into the shared BuiltinCaptureUnit's next legacy start.
        (builtin as? BuiltinFormatChangeReporting)?.onFormatChange = nil
        builtinFirstAudioTimer?.cancel(); builtinFirstAudioTimer = nil
        builtinBindTimer?.cancel(); builtinBindTimer = nil
        builtinBindVerified = false
        builtinRestartInFlight = false
        builtinBindDetectedAt = nil
        builtinBindDetectedFrom = nil; builtinBindDetectedExpected = nil
        appliedRouteFingerprint = nil
        builtinFirstStartPending = false
    }

    private func startBuiltinConversation(epoch: CaptureEpoch) throws {
        if lock.withLock({ engine != nil || headsetUnitActive }) { teardownEngine() }
        let now = builtinConversationClock()
        try lock.withLock {
            guard engineEpoch === epoch, let lease, lease.isActive, lease.started(.builtin) else {
                throw CancellationError()
            }
            selectedDevice = .builtIn
            stats = CaptureStats()
            stats.device = "built-in"
            stats.kind = .conversation
            stats.builtinBackend = builtin.backend
            stats.voiceProcessing = "off"
            keptFrameCount = 0
            failureReported = false
            routeGeneration = 0; appliedRouteGeneration = 0
            routeApplying = false
            boundInput = nil; inPlaceApplies = 0
            builtinConversationNotes.removeAll()
            bridgeConfigured = true
            builtinActive = true
            builtinBindVerified = false
            builtinBindReattempted = false
            builtinFormatPending = false
            builtinRestartInFlight = false
            builtinBindDetectedAt = nil
            builtinBindDetectedFrom = nil; builtinBindDetectedExpected = nil
            soleBuiltinRestarts = SoleBuiltinRestartPolicy()
            soleBuiltinFirstAudio = SoleBuiltinFirstAudio()
            soleBuiltinFirstAudio.startRequested(at: now)
            builtinFirstStartPending = true
            feed.start(defaultInput: .builtin, hasBuiltin: true, epoch: epoch, sole: .builtin)
            if captureBoundary != nil {
                // Hosts reset before starting. No unit frames exist before this request;
                // preserve recording intent and exclude prior lease wait from its clock.
                captureBoundary = now
                _ = feed.recordingStarted(at: now)
            }
            if !builtinConversationAutomaticTimers { healthTimer?.cancel(); healthTimer = nil }
            episode = BluetoothRecoveryEpisode(bluetooth: false)
            ioGuard = HeadsetIOGuard(bluetooth: false)
            instrumentation = CaptureInstrumentation(backend: .auhal)
            captureRunning = true
        }
        startedAt = .now()
        installBuiltinConversationRouteWatch(epoch: epoch)
        armBuiltinFirstAudioTimer()
        let ready = startBuiltinForConversation(builtin, epoch: epoch, queue: builtinQueue, initial: true)
        _ = ready.wait(timeout: .now() + Self.builtinSetupWait)
        recording = true
    }

    private func armBuiltinFirstAudioTimer() {
        guard builtinConversationAutomaticTimers else { return }
        // FR1 U7 (V-F8): armed only for a live lease, before a verdict and before a reported failure. A handler
        // that lost its lease (stop() between its check and its evaluation) therefore never re-arms itself.
        let state = lock.withLock { () -> (TimeInterval, CaptureEpoch)? in
            guard let deadline = soleBuiltinFirstAudio.deadline, soleBuiltinFirstAudio.verdict == nil,
                  !failureReported, let lease, lease.isActive else { return nil }
            return (deadline, lease.token)
        }
        guard let (deadline, token) = state else { return }
        let timer = DispatchSource.makeTimerSource(queue: healthQueue)
        timer.schedule(deadline: .now() + max(0, deadline - builtinConversationClock()))
        timer.setEventHandler { [weak self] in
            guard let self, self.lock.withLock({ self.lease?.isActive == true && self.lease?.token === token }) else { return }
            self.evaluateBuiltinFirstAudio(at: self.builtinConversationClock())
            // start may have returned since this timer was armed; use its actual t0 deadline.
            self.armBuiltinFirstAudioTimer()
        }
        lock.withLock { builtinFirstAudioTimer?.cancel(); builtinFirstAudioTimer = timer }
        timer.resume()
    }

    private func evaluateBuiltinFirstAudio(at now: TimeInterval) {
        let result = lock.withLock { () -> (BuiltinFirstAudioVerdict, ((BuiltinFirstAudioVerdict) -> Void)?)? in
            guard !failureReported, lease?.isActive == true,
                  let verdict = soleBuiltinFirstAudio.evaluate(at: now) else { return nil }
            builtinFirstAudioTimer?.cancel(); builtinFirstAudioTimer = nil
            return (verdict, builtinFirstAudioHandler)
        }
        if let (verdict, callback) = result {
            noteBuiltinConversation(verdict.note)
            callback?(verdict)
        }
    }

    private func installBuiltinConversationRouteWatch(epoch: CaptureEpoch) {
        let token = lock.withLock { lease?.token }
        let fp = route.currentBuiltinConversationRoute()
        lock.withLock { observedRoute = fp; appliedRouteFingerprint = fp }
        noteBuiltinConversation(RouteFingerprint.routeFpNote(generation: 0, before: nil, after: fp))
        let watch = (route.watchBuiltinConversationRoute ?? route.watchConversationRoute) { [weak self] in
            self?.onExecutor { [weak self] in self?.observeBuiltinConversationRoute(leaseToken: token) }
        }
        lock.withLock { if engineEpoch === epoch { conversationRouteWatch = watch } }
    }

    private func observeBuiltinConversationRoute(epoch: CaptureEpoch? = nil, leaseToken: CaptureEpoch? = nil) {
        let fingerprint = route.currentBuiltinConversationRoute()
        let state = lock.withLock { () -> ConversationCaptureState? in
            guard captureKind == .conversation, selectedDevice == .builtIn, !failureReported,
                  let lease, lease.isActive, epoch == nil || engineEpoch === epoch,
                  leaseToken == nil || lease.token === leaseToken, !routeApplying else { return nil }
            guard fingerprint != observedRoute else { return nil }
            observedRoute = fingerprint
            guard routeGeneration == appliedRouteGeneration else { return nil }
            routeGeneration += 1
            tapEpoch = CaptureEpoch()
            builtinBindVerified = false
            return .routeChangePending(generation: routeGeneration)
        }
        if let state { lock.withLock { conversationStateHandler }?(state) }
    }

    private func startBuiltinForConversation(_ unit: BuiltinCapture, epoch: CaptureEpoch,
                                             queue: DispatchQueue, initial: Bool = false,
                                             after: DispatchSemaphore? = nil) -> DispatchSemaphore {
        unit.onFrames = { [weak self, weak unit] frames, time, stamped in
            guard let unit, stamped === epoch else { return }
            self?.acceptConverted(frames, at: time, source: .builtin, epoch: epoch, builtinUnit: unit)
        }
        unit.onDeviceLost = { [weak self, weak unit] stamped in
            guard let unit, stamped === epoch else { return }
            self?.healthQueue.async { [weak self] in self?.builtinConversationProblem(unit, reason: .lost, epoch: epoch) }
        }
        if let reporting = unit as? BuiltinFormatChangeReporting {
            reporting.onFormatChange = { [weak self, weak unit] stamped in
                guard let unit, stamped === epoch else { return }
                self?.healthQueue.async { [weak self] in self?.builtinConversationProblem(unit, reason: .format, epoch: epoch) }
            }
        }
        let ready = DispatchSemaphore(value: 0)
        queue.async { [weak self] in
            defer { ready.signal() }
            defer {
                if initial, let self { self.lock.withLock { if self.engineEpoch === epoch { self.builtinFirstStartPending = false } } }
            }
            after?.wait() // Never open a second unit while the old native unit is still stopping.
            guard let self, self.lock.withLock({ self.engineEpoch === epoch && !self.failureReported && self.builtin === unit }) else { return }
            // FR1 U4: only this sole built-in conversation start may read the D5 seam (dictation never marks it).
            (unit as? BuiltinConversationSeamGated)?.allowConversationSeamForNextStart()
            do {
                try unit.start(epoch: epoch)
                let now = self.builtinConversationClock()
                let expected = unit.expectedDeviceID
                let current = unit.currentDeviceID
                let verified = expected != nil && expected == current
                let fmt = (unit as? BuiltinFormatChangeReporting)?.hardwareFormatSummary
                let clockNote = self.lock.withLock { () -> String? in
                    guard self.engineEpoch === epoch, !self.failureReported, self.builtin === unit else { return nil }
                    self.builtinBindVerified = verified
                    self.builtinRestartInFlight = false
                    if verified {
                        self.builtinBindDetectedAt = nil
                        self.builtinBindDetectedFrom = nil; self.builtinBindDetectedExpected = nil
                        self.builtinBindTimer?.cancel()
                    }
                    self.feed.sourceStarted(.builtin, at: now)
                    self.stats.startFormat = "\(Int(fmt?.sampleRate ?? Self.sampleRate))Hz/\(fmt?.channels ?? 1)ch"
                    return initial ? self.soleBuiltinFirstAudio.startReturned(at: now) : nil
                }
                guard self.lock.withLock({ self.engineEpoch === epoch && !self.failureReported && self.builtin === unit }) else {
                    unit.stop(epoch: epoch); return
                }
                if initial {
                    self.noteBuiltinConversation(clockNote ?? "builtin_first_audio_clock start=\(Int((now * 1000).rounded()))")
                    self.armBuiltinFirstAudioTimer()
                }
                self.noteBuiltinConversation(BuiltinConversationDiagnostics.convCaptureNote(
                    device: expected, sampleRate: fmt?.sampleRate ?? 0, channels: fmt?.channels ?? 0))
                if verified {
                    self.noteBuiltinConversation(BuiltinConversationDiagnostics.builtinBindNote(
                        result: self.lock.withLock { self.builtinBindReattempted } ? "rebound" : "ok",
                        from: current, to: expected))
                } else {
                    // FR1 U8 (V-F9): the drift handler logs it (`drift` on first detection, `failed` if the re-bind fails).
                    self.healthQueue.async { [weak self] in self?.builtinConversationProblem(unit, reason: .drift, epoch: epoch,
                        bindReadback: (current, expected)) }
                }
            } catch {
                self.failBuiltinConversationBind(epoch: epoch, from: nil, expected: unit.expectedDeviceID)
            }
        }
        return ready
    }

    private func failBuiltinConversationBind(epoch: CaptureEpoch, from: UInt32?, expected: UInt32?) {
        let held = lock.withLock { () -> (failure: CaptureFailure, applying: Bool)? in
            guard engineEpoch === epoch, !failureReported, lease?.isActive == true else { return nil }
            failureReported = true
            captureRunning = false
            builtinBindVerified = false
            tapEpoch = CaptureEpoch()
            pendingPCM.removeAll(); delivery.discardPending()
            healthTimer?.cancel(); healthTimer = nil
            builtinFirstAudioTimer?.cancel(); builtinFirstAudioTimer = nil
            builtinBindTimer?.cancel(); builtinBindTimer = nil
            let now = builtinConversationClock()
            let failure = CaptureFailure(reason: .builtinBindFailed,
                                  durationSeconds: captureBoundary.map { max(0, now - $0) } ?? 0,
                                  bytes: 44 + keptFrameCount * 2, framesKept: keptFrameCount,
                                  sources: feed.health.summary(at: now), bindFrom: from, bindExpected: expected)
            heldBindFailure = failure
            return (failure, routeApplying)
        }
        guard let (failure, applying) = held else { return }
        if !applying {
            // Failure delivery never waits for the unit's serial executor or native teardown.
            // An apply that starts before this runs takes the failure instead (never both).
            builtinFailureQueue.async { [weak self] in
                guard let self else { return }
                let deliver = self.lock.withLock { () -> Bool in
                    guard self.engineEpoch === epoch, self.heldBindFailure != nil else { return false }
                    self.heldBindFailure = nil
                    return true
                }
                if deliver { self.onCaptureFailure?(failure) }
            }
        }
        noteBuiltinConversation(BuiltinConversationDiagnostics.builtinBindNote(result: "failed", from: from, to: expected))
        noteBuiltinConversation(failure.note)
        let stop = lock.withLock { () -> (BuiltinCapture, DispatchQueue)? in
            guard builtinActive else { return nil }
            builtinActive = false
            return (builtin, builtinQueue)
        }
        if let (unit, queue) = stop { stopBuiltinUnit(unit, queue: queue, epoch: epoch) }
    }

    /// FR1 U2: a bind failure raised while the apply runs (second format restart inside 5 s, old unit stop
    /// unacknowledged for 2 s, replacement start failed) or raised before it and not yet delivered is THROWN as
    /// `RecorderError.builtinBindFailed` and never also delivered to `onCaptureFailure`: the host sees it before
    /// `applyPendingConversationDeviceChange`'s generic stop can drop an asynchronous callback.
    private func reconfigureBuiltinConversation(at time: TimeInterval?) throws -> Bool {
        let result: Result<Bool, Error>
        do { result = .success(try applySoleBuiltinRoute(at: time)) } catch { result = .failure(error) }
        let (appliedEpoch, failure) = lock.withLock { () -> (CaptureEpoch, CaptureFailure?) in
            routeApplying = false
            defer { heldBindFailure = nil }
            return (engineEpoch, heldBindFailure)
        }
        // A failed start read-back can arrive on the health queue during apply.
        // Recheck after leaving that guard even when the periodic timer is disabled.
        healthQueue.async { [weak self] in self?.builtinConversationTick(epoch: appliedEpoch) }
        if let failure { throw RecorderError.builtinBindFailed(failure) }
        let applied = try result.get()
        // FR1 U8 (V-F11): observations during the apply were dropped and `fp` was read before the new unit
        // started; a change that landed meanwhile raises the next generation now.
        if applied { observeBuiltinConversationRoute() }
        return applied
    }

    private func applySoleBuiltinRoute(at time: TimeInterval?) throws -> Bool {
        let oldEpoch = lock.withLock { engineEpoch }
        let generation = try lock.withLock { () throws -> UInt64? in
            guard lease?.isActive == true, !failureReported else { throw CancellationError() }
            guard routeGeneration != appliedRouteGeneration else { return nil }
            routeApplying = true
            builtinBindVerified = false
            pendingPCM.removeAll(); delivery.discardPending()
            return routeGeneration
        }
        guard let generation else { return false }
        let formatRoute = route.currentBuiltinConversationRoute()
        let needsFormat = lock.withLock {
            builtinFormatPending || RouteFingerprint.builtinFormatChanged(from: appliedRouteFingerprint, to: formatRoute)
        }
        if needsFormat {
            let decision = lock.withLock { soleBuiltinRestarts.judge(reason: .format, at: time ?? builtinConversationClock()) }
            if decision == .fail {
                failBuiltinConversationBind(epoch: oldEpoch, from: nil, expected: lock.withLock { builtin.expectedDeviceID })
                throw CancellationError() // rethrown as the held builtinBindFailed
            }
            noteBuiltinConversation(SoleBuiltinRestartPolicy.note(reason: .format))
        }
        let old = lock.withLock { (builtin, builtinQueue) }
        let stopped = DispatchSemaphore(value: 0)
        old.1.async { old.0.stop(epoch: oldEpoch); stopped.signal() }
        guard stopped.wait(timeout: .now() + CaptureLeaseBroker.releaseWait) == .success else {
            failBuiltinConversationBind(epoch: oldEpoch, from: nil, expected: old.0.expectedDeviceID)
            throw RecorderError.routeTeardownPending // rethrown as the held builtinBindFailed
        }
        let epoch = CaptureEpoch()
        let now = time ?? builtinConversationClock()
        let fp = route.currentBuiltinConversationRoute()
        let before = lock.withLock { appliedRouteFingerprint }
        let new = try lock.withLock { () throws -> (BuiltinCapture, DispatchQueue) in
            guard engineEpoch === oldEpoch, let lease, lease.isActive, !failureReported else { throw CancellationError() }
            retiredBuiltinQueues.append(builtinQueue)
            builtin = makeBuiltin()
            builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
            engineEpoch = epoch; leaseEpoch = epoch
            builtinActive = true
            builtinRestartInFlight = false
            feed.start(defaultInput: .builtin, hasBuiltin: true, epoch: epoch, sole: .builtin)
            _ = feed.recordingStarted(at: now)
            return (builtin, builtinQueue)
        }
        let line = BuiltinConversationDiagnostics.convApplyNote(generation: generation)
        noteConversationApply(line)
        lock.withLock { builtinConversationNotes.append(line) }
        noteBuiltinConversation(RouteFingerprint.routeFpNote(generation: generation, before: before, after: fp))
        let ready = startBuiltinForConversation(new.0, epoch: epoch, queue: new.1)
        _ = ready.wait(timeout: .now() + Self.builtinSetupWait)
        try lock.withLock {
            guard engineEpoch === epoch, lease?.isActive == true, !failureReported else { throw CancellationError() }
            appliedRouteFingerprint = fp
            observedRoute = fp
            builtinFormatPending = false
            appliedRouteGeneration = generation
        }
        startHealthClock(epoch: epoch)
        lock.withLock { conversationStateHandler }?(.routeSettled(generation: generation, voiceProcessing: "off"))
        return true
    }

    private func builtinConversationProblem(_ unit: BuiltinCapture, reason: SoleBuiltinRestartPolicy.Reason,
                                            epoch: CaptureEpoch,
                                            bindReadback: (UInt32?, UInt32?)? = nil) {
        if reason == .format {
            let state = lock.withLock { () -> ConversationCaptureState? in
                guard engineEpoch === epoch, builtin === unit, builtinActive, !failureReported, !routeApplying else { return nil }
                builtinFormatPending = true
                guard routeGeneration == appliedRouteGeneration else { return nil }
                routeGeneration += 1
                tapEpoch = CaptureEpoch()
                builtinBindVerified = false
                return .routeChangePending(generation: routeGeneration)
            }
            if let state { lock.withLock { conversationStateHandler }?(state) }
            return
        }
        // FR1 U8 (V-F9): the re-bind owns the full limit, measured from this detection.
        let detectedDeadline = DispatchTime.now() + Self.builtinBindFailureLimit
        let now = builtinConversationClock()
        var firstDetection = false
        let action = lock.withLock { () -> SoleBuiltinRestartPolicy.Verdict? in
            guard engineEpoch === epoch, builtin === unit, builtinActive, !failureReported, !routeApplying else { return nil }
            if builtinRestartInFlight { return nil }
            builtinBindVerified = false
            tapEpoch = CaptureEpoch()
            pendingPCM.removeAll(); delivery.discardPending()
            if reason == .drift {
                if builtinBindReattempted { return .fail }
                builtinBindReattempted = true
                firstDetection = true
                builtinBindDetectedAt = now
            }
            return soleBuiltinRestarts.judge(reason: reason, at: now)
        }
        guard let action else { return }
        // Keep the actual read that detected drift; a second native read can differ or block.
        let evidence = bindReadback ?? (unit.currentDeviceID, unit.expectedDeviceID)
        let (from, expected) = evidence
        if firstDetection {
            noteBuiltinConversation(BuiltinConversationDiagnostics.builtinBindNote(result: "drift", from: from, to: expected))
        }
        if action == .fail {
            failBuiltinConversationBind(epoch: epoch, from: from, expected: expected)
            return
        }
        lock.withLock {
            builtinBindDetectedFrom = from; builtinBindDetectedExpected = expected
        }
        let replacement = lock.withLock { () -> (BuiltinCapture, DispatchQueue, BuiltinCapture, DispatchQueue)? in
            guard engineEpoch === epoch, !failureReported else { return nil }
            builtinRestartInFlight = true
            let old = (builtin, builtinQueue)
            retiredBuiltinQueues.append(builtinQueue)
            builtin = makeBuiltin()
            builtinQueue = DispatchQueue(label: "dictate.capture.builtin")
            feed.builtinRestarting()
            return (old.0, old.1, builtin, builtinQueue)
        }
        guard let (old, oldQueue, new, newQueue) = replacement else { return }
        if reason == .drift {
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            timer.schedule(deadline: detectedDeadline)
            timer.setEventHandler { [weak self] in
                guard let self, self.lock.withLock({ self.engineEpoch === epoch && !self.builtinBindVerified }) else { return }
                self.failBuiltinConversationBind(epoch: epoch, from: from, expected: expected)
            }
            lock.withLock { builtinBindTimer?.cancel(); builtinBindTimer = timer }
            timer.resume()
        }
        noteBuiltinConversation(SoleBuiltinRestartPolicy.note(reason: reason))
        let stopped = DispatchSemaphore(value: 0)
        oldQueue.async { old.stop(epoch: epoch); stopped.signal() }
        _ = startBuiltinForConversation(new, epoch: epoch, queue: newQueue, after: stopped)
    }

    private func builtinConversationHealthTick(epoch: CaptureEpoch) {
        builtinConversationTick(at: builtinConversationClock(), epoch: epoch)
    }

    /// Same production tick, with a monotonic clock supplied for offline tests.
    func builtinConversationTick(at time: TimeInterval? = nil, epoch: CaptureEpoch? = nil) {
        let now = time ?? builtinConversationClock()
        let active = epoch ?? lock.withLock { engineEpoch }
        guard lock.withLock({ captureKind == .conversation && selectedDevice == .builtIn &&
            engineEpoch === active && captureRunning && !failureReported && lease?.isActive == true }) else { return }
        evaluateBuiltinFirstAudio(at: now)
        let state = lock.withLock { (builtin, builtinRestartInFlight, builtinBindDetectedAt,
                                     builtinBindDetectedFrom, builtinBindDetectedExpected) }
        if let detected = state.2, now - detected >= Self.builtinBindFailureLimit {
            failBuiltinConversationBind(epoch: active, from: state.3, expected: state.4)
            return
        }
        let canReadBack = !state.1 && state.0.started
        if canReadBack {
            // Read-back belongs to the recorder; nil after start is unverified and fences PCM.
            let current = state.0.currentDeviceID
            let expected = state.0.expectedDeviceID
            if expected == nil || current != expected {
                builtinConversationProblem(state.0, reason: .drift, epoch: active, bindReadback: (current, expected))
                return
            }
        }
        guard lock.withLock({ !routeApplying && routeGeneration == appliedRouteGeneration }) else { return }
        // Native start/restart may still be blocked. Its absence of frames must not pause
        // the non-Bluetooth health deadline; only native read-back/stale restart waits for return.
        if canReadBack, lock.withLock({ feed.health.status(.builtin, at: now) == .dead(.stale) }) {
            builtinConversationProblem(state.0, reason: .stale, epoch: active)
            return
        }
        let (out, firstStartPending) = lock.withLock { () -> (CaptureFeed.TickOutput, Bool) in
            let out = feed.tick(at: now)
            deliverLocked(out.frames)
            return (out, builtinFirstStartPending)
        }
        delivery.drain()
        // FR1 U8 (V-F10): the unit has not started yet, so "no input" is not news; the deadline still runs.
        out.notes.filter { !(firstStartPending && $0 == "health=warn reason=no_input") }.forEach { noteBuiltinConversation($0) }
        if let failure = out.failure {
            if state.1 {
                // The attempted recovery itself never produced input. This is the sole
                // source's second failure, so expose the typed host fallback trigger.
                failBuiltinConversationBind(epoch: active, from: state.3, expected: state.4)
            } else {
                reportFailureOnce(failure, epoch: active)
            }
        }
    }

    /// Called under the state lock. Every queued chunk carries the source attempt's fence.
    private func enqueueBuiltinConversationPCM(_ pcm: [Int16], callback: @escaping ([Int16]) -> Void) {
        let epoch = engineEpoch, token = tapEpoch
        delivery.enqueue(pcm) { [weak self] frames in
            guard let self, self.lock.withLock({ (self.engineEpoch === epoch && self.tapEpoch === token &&
                self.builtinBindVerified && !self.failureReported) || (self.flushEpoch === epoch && self.flushBuiltinTap === token) })
            else { return }
            callback(frames)
        }
    }

    private func acceptBuiltinConversationConverted(_ frames: [Float], at time: TimeInterval,
                                                    epoch: CaptureEpoch, builtinUnit: BuiltinCapture?) {
        guard let unit = builtinUnit else { return }
        // Native read-back runs after start and on the independent health queue. Never call it
        // from the unit worker: native stop holds its unit lock while draining that worker.
        lock.lock()
        guard engineEpoch === epoch, builtin === unit, captureRunning, builtinActive, !failureReported,
              !routeApplying, routeGeneration == appliedRouteGeneration else { lock.unlock(); return }
        guard builtinBindVerified else {
            builtinBindVerified = false
            lock.unlock()
            return
        }
        let now = builtinConversationClock()
        soleBuiltinFirstAudio.observe(frames: frames, at: now)
        let first = !frames.isEmpty && stats.firstBufferMs == nil
        if first { stats.firstBufferMs = elapsedMs() }
        instrumentation.callback(.builtin)
        instrumentation.frames(.builtin, frames)
        let decision = feed.accept(frames, source: .builtin, at: time, arrivedAt: now, epoch: epoch)
        deliverLocked(decision.frames)
        lock.unlock()
        delivery.drain()
        if first {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lock.withLock({ self.engineEpoch === epoch && !self.failureReported }) else { return }
                self.onFirstBuffer?()
            }
        }
        decision.notes.forEach { noteBuiltinConversation($0) }
    }

    public enum RecorderError: Error, Equatable {
        case noInput, builtinDrift, notConversation, routeTeardownPending
        /// FR1 U2: a sole built-in conversation's bind failure raised during a route apply (see
        /// `applyPendingConversationDeviceChange`). The recorder has stopped; `onCaptureFailure` is not called for it.
        case builtinBindFailed(CaptureFailure)
    }
}
