import AppKit
import DictateCore

/// Wires the hotkey, recorder, pill, transcription and paste together around
/// the pure DictationStateMachine.
public final class AppController {
    private var machine = DictationStateMachine()
    private let hotkeys = HotkeyMonitor()
    private let recorder: EngineRecorder
    private let dependencies: EngineDependencies?
    let pill: EnginePanel
    private var statusItem: StatusItemController?
    private let inserter: TextInserter
    /// v1.19 (ST2): the delayed, read-only personal-dictionary observation after a confirmed insertion.
    let editLearner: EditLearner
    private let keyStore: KeyStore
    private let paths: AppPaths
    /// v1.19 (ST1): the host's provider selection (explicit, else `DictationSTT.default`).
    let dictationSTT: DictationSTT
    private let keytermsURL: URL
    private let wsTransport: any WebSocketTransport
    private let streamingClock: any DictateClock
    private let onStreamingSegment: (@Sendable (Int, String) -> Void)?
    private var streaming: EngineStreamingSession?
    /// The provider the latest recording actually ran (selection, minus a missing Deepgram key).
    private(set) var effectiveSTT: DictationSTT?
    /// ST1 RED MUTATION — tests only, never set in production. When true, `attachTranscribers` ignores
    /// the Deepgram selection and builds the pre-ST1 Groq factory: the unchanged host behaviour the
    /// ST1 RED receipt runs against.
    var st1REDMutationForcePreST1Factory = false
    var engineOnState: ((DictateAppKit.DictationState) -> Void)?
    var engineOnTranscript: ((String, DictationTimeline) -> Void)?
    let quotaStore: GroqQuotaStore
    private let rateLimitRelay: EngineRateLimitRelay
    /// One STT session for the app's life: every recording's chunks and the keep-warm ping share its connection.
    private let sttTransport: HTTPTransport
    private var keepWarm: GroqKeepWarm?
    var keepWarmScheduled: Bool { keepWarm != nil }
    var keepWarmPings: Int { keepWarm?.pings ?? 0 }
    /// v1.12.1 (L7): the host's read-only PCM tap (`DictationEngine.onPCMTap`).
    let pcmTap = PCMTapRelay()
    var engineOnGroqRateLimit: ((GroqRateLimit) -> Void)? {
        get { MainActor.assumeIsolated { rateLimitRelay.callback } }
        set { MainActor.assumeIsolated { rateLimitRelay.callback = newValue } }
    }
    var engineMode: DictationEngine.Mode
    var forceFallback: FallbackOverride?
    var engineSurface: Surface {
        get { pill.surface }
        set { pill.surface = newValue }
    }
    private var sessionPolicy = EnginePolicy()
    private var engineConfigured = false
    private lazy var facade = MainActor.assumeIsolated { DictationEngine(controller: self) }
    private var prompt: String { Vocabulary.buildPrompt(fileURL: paths.vocabularyURL) }
    /// Local cleanup is the fallback when Groq fails.
    private var localCleaner: TranscriptCleaner
    /// Cleanup default (G7 round 2): Groq qwen3.8-27b, 10/10 quality, p50 367 ms.
    private var groqCleaner: TranscriptCleaner
    /// Batch Groq STT is used only for explicitly enabled shadow QA.
    private let groqSTT: TranscriptionClient
    private var apple: EngineAppleSession?
    public static let defaultSTTEngine = "groq-chunked"
    private let sttEngine = ProcessInfo.processInfo.environment["DICTATE_STT"] == "apple"
        ? "apple" : AppController.defaultSTTEngine
    private var chunkedEnabled: Bool { (sttEngine == "groq-chunked" || sessionPolicy.mode == .captureOnly) && sessionPolicy.usesGroqSTT }
    private var chunked: EngineChunkSession?
    private var incrementalCleaner: IncrementalCleaner?
    /// v1.27 (B3): this session's opt-in local transcript trace (nil — the default — writes and formats nothing).
    private var transcriptTrace: TranscriptTrace?
    /// v1.27 (B3): a host's pass-through of the `DictateTranscriptTrace` preference (nil: the Dictate domain).
    var transcriptTraceDefaults: UserDefaults?
    /// 1.29.15: the host's on-device engine, asked at each dictation start (nil or no provider = cloud only).
    var localSTTProvider: (@Sendable () -> (any LocalChunkSTT)?)?
    var localSTTShadowProvider: (@Sendable () -> LocalSTTShadow?)?
    var speechMsProvider: (@Sendable () -> (@Sendable (Int, [Int16]) -> Int)?)?
    /// v1.27 FR1-F: every open trace by session id; closed when that session's end line is written.
    private var transcriptTraces: [String: TranscriptTrace] = [:]
    /// Tests: traces still open (0 once every session has ended).
    var openTranscriptTraces: Int { transcriptTraces.count }
    /// Bluetooth warm-up: engine pre-started on the first ⌥ tap, WARMING pill
    /// until the first buffer (G8).
    private lazy var capture = CaptureLifecycle(engine: recorder, scheduler: captureScheduler)
    /// Media keeps playing, muted while recording. Pausing is the fallback
    /// for devices without a settable output mute flag.
    let muter: OutputMuter
    private let media = MediaPauser(control: SystemMedia())
    private var muteWatchdog: DispatchWorkItem?
    private var signalSource: DispatchSourceSignal?
    private var mediaLog: [String] = []
    /// L4 lever: bypasses the network with a fixed transcript.
    private let fakeTranscript = ProcessInfo.processInfo.environment["DICTATE_FAKE_TRANSCRIPT"]
    /// Opt-in QA comparison; the detached Groq request never delays paste.
    private let shadowEnabled = ProcessInfo.processInfo.environment["DICTATE_SHADOW"] == "1"
    /// QA lever: notes pill show/hide with the frontmost app (G4) to stderr.
    private let trace = ProcessInfo.processInfo.environment["DICTATE_TRACE"] == "1"

    private var recordingStarted: Date?
    private var btStart = "none"
    private var btEndNotePending = false
    private var foreignHFP = ForeignHFPLatch()
    private var foreignHFPPoll: Timer?
    nonisolated(unsafe) static var f10LegacyForTesting = false
    /// RED seam (F10 fix round): true = hold at once when the stop-time destination read is still pending.
    nonisolated(unsafe) static var f10PendingWaitLegacyForTesting = false
    private var destinationReadID = 0
    private var recordingTarget: InsertionTarget?
    /// 1.29.17 M1: the focused window/document when this recording started (read off the main thread).
    private var recordingDestination: FocusDestination?
    /// Fix pass (Codex M1): the start read has not landed yet (an unresolved start holds; a resolved nil never does).
    private var recordingDestinationPending = false
    private var lastDictation: String?
    private var lastDictationTimer: Timer?
    private var generation = CaptureEpoch()
    /// 1.29.17 M6: cancels the last finished-tap dictation's transcription (task + sessions); Esc runs it.
    private var finishingWork: (() -> Void)?
    private let captureScheduler = CaptureDispatchScheduler()
    private var micStarting = false
    private var micAvailable = false
    private var pillOutcome: PillOutcome?
    private var outcomeText: String?
    private var outcomeTimer: Timer?
    private var recoveryTap: DispatchWorkItem?
    /// v1.8: the recorder's reason for ending capture on its own (consumed by `capture.onFailure`).
    private var captureFailure: CaptureFailure?
    /// v1.8 (L4): `session=<id>` correlates this dictation's notes with its outcome in bt-proof.
    private var openSession: (id: String, stats: AudioRecorder.CaptureStats?)?
    /// The session a log line closes: taken from `openSession` exactly once (review #10).
    struct SessionEnd { let id: String; let stats: AudioRecorder.CaptureStats? }
    private func takeOpenSession(stats: AudioRecorder.CaptureStats? = nil) -> SessionEnd? {
        defer { openSession = nil }
        return openSession.map { SessionEnd(id: $0.id, stats: stats ?? $0.stats) }
    }
    /// Sessions whose recording ended and whose outcome is still pending (transcription,
    /// insertion), keyed by their generation: consumed exactly once by completion or cancel.
    private var finishing: [ObjectIdentifier: SessionEnd] = [:]
    private func consumeFinishing(_ generation: CaptureEpoch) -> SessionEnd? {
        finishing.removeValue(forKey: ObjectIdentifier(generation))
    }
    /// The session an outcome logged now closes: the open recording, else the finishing one.
    private func takeSessionForOutcome() -> SessionEnd? {
        takeOpenSession() ?? consumeFinishing(generation)
    }
    /// v1.14: the unattended rig's trigger watcher and paste sink. nil (off) unless a host enabled it
    /// with a launch environment carrying DICTATE_RIG=1 (`engineEnableRig`).
    private(set) var rig: RigWatcher?
    /// Tests: this controller's session/failure notes (the process-wide note sink is shared).
    var onSessionNote: ((String) -> Void)?
    /// v1.28 FR2 (diagnostics/tests): the last dictation's timeline line, as written to stderr.
    private(set) var lastTimelineLine: String?
    private func sessionNote(_ line: String) {
        Self.note(line)
        onSessionNote?(line)
    }

    public convenience init() {
        self.init(keyStore: KeyStore(), paths: AppPaths(), surface: .pill, mode: .dictate,
                  stt: DictationSTT.explicit(UserDefaults.standard.string(forKey: DictationSTT.preferenceKey)))
    }

    init(keyStore: KeyStore, paths: AppPaths, surface: Surface, mode: DictationEngine.Mode,
         dependencies: EngineDependencies? = nil, quotaFileURL: URL? = nil, injectedAudioURL: URL? = nil,
         stt: DictationSTT? = nil, defaultSTT: DictationSTT = .default, keytermsURL: URL? = nil,
         outputMuter: OutputMuter? = nil) {
        self.dependencies = dependencies
        dictationSTT = stt ?? defaultSTT
        self.keytermsURL = keytermsURL ?? paths.keytermsURL
        wsTransport = dependencies?.wsTransport ?? URLSessionWebSocketTransport()
        streamingClock = dependencies?.streamingClock ?? SystemClock()
        onStreamingSegment = dependencies?.onStreamingSegment
        // The default location shares GroqQuota.current; a host's relocated file gets its own store.
        let quotaFile = quotaFileURL ?? GroqQuotaStore.defaultFileURL(for: paths)
        quotaStore = quotaFile == GroqQuotaStore.defaultFileURL() ? .shared : GroqQuotaStore(fileURL: quotaFile)
        rateLimitRelay = EngineRateLimitRelay(store: quotaStore)
        let injectURL = Self.injectedAudioURL(injectedAudioURL, environment: ProcessInfo.processInfo.environment)
        if let injectURL { AppController.note("inject_wav=\(injectURL.lastPathComponent)") }
        recorder = dependencies?.recorder ?? injectURL.map { WAVInjectedRecorder(url: $0, scenario: WAVInjectedRecorder.scenario(environment: ProcessInfo.processInfo.environment)) } ?? AudioRecorder()
        let inserter = dependencies?.inserter ?? TextInserter()
        // Injected (test) wiring never reaches live AX: without an injected reader the learner sees no focus.
        let learner = EditLearner(store: KeytermsStore(url: keytermsURL ?? paths.keytermsURL),
            focused: dependencies.map { $0.focusSnapshot ?? { nil } } ?? AXFocus.snapshot,
            schedule: dependencies?.learnerSchedule ?? { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            },
            log: { AppController.note($0) })
        inserter.onConfirmedReadBack = { learner.insertionConfirmed($0) }
        self.inserter = inserter
        editLearner = learner
        self.keyStore = keyStore
        self.paths = paths
        pill = EnginePanel(surface: surface, factory: dependencies?.panelFactory ?? { PillPanel() })
        engineMode = mode
        // 1.29.13: a host that mutes the same output for its own captures passes ITS muter, so one owner holds
        // the flag: two owners' 5 s settle checks each undid the other's fresh mute (Archie 62.8.3, 11-20 22:48:16).
        // An injected muter keeps the host's own event/note logging.
        let muter = outputMuter ?? OutputMuter(device: SystemOutputMute(), stateFile: paths.mutedStateURL)
        // Standalone and hosted alike (v1.9): settle events and re-mute notes reach the log.
        // Verified settle events can occur after the dictation timeline is emitted.
        if outputMuter == nil {
            muter.onEvent = { event in AppController.note(event.rawValue) }
            muter.onNote = { AppController.note($0) }
        }
        self.muter = muter
        let prompt = Vocabulary.buildPrompt(fileURL: paths.vocabularyURL)
        let keys = keyStore
        let groqKey: @Sendable () throws -> String = {
            guard let key = keys.key(for: "groq-api") else { throw TranscriptionError.missingKey }
            return key
        }
        var local = TranscriptCleaner(transport: dependencies?.localCleanupTransport ?? URLSessionTransport(timeout: 2), endpoint: TranscriptCleaner.ollamaEndpoint,
                                         model: TranscriptCleaner.localModel, vocabulary: prompt, apiKey: { "ollama" })
        local.reloadVocabularyFromHints = true
        localCleaner = local
        var groq = TranscriptCleaner(transport: dependencies?.groqCleanupTransport ?? URLSessionTransport(timeout: 1.5), endpoint: TranscriptCleaner.groqEndpoint,
                                     model: TranscriptCleaner.defaultModel, vocabulary: prompt, apiKey: groqKey)
        groq.reasoningEffort = "none"
        groq.reloadVocabularyFromHints = true
        groqCleaner = groq
        sttTransport = dependencies?.sttTransport ?? URLSessionTransport(timeout: 30)
        let shadowTransport = EngineGroqTransport(transport: sttTransport,
            observer: { [rateLimitRelay] in rateLimitRelay.observe($0) })
        var whisper = TranscriptionClient(transport: shadowTransport, apiKey: groqKey)
        whisper.endpointURL = TranscriptionClient.groqEndpoint
        whisper.modelName = "whisper-large-v3-turbo"
        groqSTT = whisper
        groqCleaner.onGroqRateLimit = { [rateLimitRelay] in rateLimitRelay.observe($0) }
        // Default paths keep today's reload behavior; hosts can isolate vocabulary.
        if paths.vocabularyURL != AppPaths().vocabularyURL {
            localCleaner.reloadVocabularyFromHints = false
            groqCleaner.reloadVocabularyFromHints = false
            let hints = VocabHints.promptSentence(VocabHints.load(fileURL: paths.vocabularyURL))
            localCleaner.hintsSentence = hints
            groqCleaner.hintsSentence = hints
        }
        // Real network pings only in production wiring: injected fakes and fake transcripts never schedule any.
        if dependencies == nil, fakeTranscript == nil, GroqKeepWarm.isEnabled() {
            keepWarm = GroqKeepWarm(ping: { [weak self] in await self?.keepWarmPing() })
        }
    }

    public func start() {
        _ = facade // Standalone uses the same public controls as an embedding host.
        statusItem = StatusItemController()
        configureEngine()
        do {
            let copied = try AppPaths.migrate()
            AppController.note("migrated=\(copied.isEmpty ? "none" : copied.joined(separator: ","))")
        } catch {
            AppController.note("migration_error=\(error.localizedDescription)")
        }
        keyStore.prefetch(services: ["groq-api", "elevenlabs-api"])
        prefetchStreamingKey()
        // Logged once the background read has had time to resolve (at request time it is always pending).
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.logKeyStates() }
        hotkeys.onSignal = { [weak self] signal in MainActor.assumeIsolated { self?.facade.handle(signal) } }
        hotkeys.onEscape = { [weak self] in MainActor.assumeIsolated { self?.facade.escape() } }
        statusItem?.onToggle = { [weak self] in MainActor.assumeIsolated { self?.facade.handle(.doubleTap) } }
        statusItem?.onPasteLastDictation = { [weak self] in
            guard let self, let text = self.lastDictation else { return }
            self.inserter.insert(text)
        }

        let trusted = Self.isAppRuntime() ? AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) : false
        let tapOK = hotkeys.start()
        AppController.note("started pid=\(getpid()) accessibility=\(trusted) eventTap=\(tapOK) promptChars=\(prompt.count) fake=\(fakeTranscript != nil) bt_profile=\(BluetoothProfile.sample())")
        // Property reads only; never opens a device.
        foreignHFPPoll = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForeignHFP(BluetoothProfile.sample()) }
        }
        if !tapOK {
            // Without the grant there is no tap; retry quietly until the user approves.
            retryTapUntilGranted()
        }
        if !trusted { watchAccessibilityGrant() }
        // v1.14: the rig's chord takes the hotkey's own path (inert without DICTATE_RIG=1 at launch).
        _ = engineEnableRig(launchEnvironment: ProcessInfo.processInfo.environment) { [weak self] gesture in
            MainActor.assumeIsolated { self?.facade.handle(gesture == .tap ? .tap : .doubleTap) }
        }
        AppController.note(keepWarm == nil ? "keepwarm=off" : "keepwarm=on interval_s=\(Int(GroqKeepWarm.interval)) idle_cap_s=\(Int(GroqKeepWarm.idleCap))")
        if fakeTranscript == nil {
            warmLocalModel()
            Task { await AppleTranscriber.ensureAssets() }
        }
        // A run that crashed while muted is undone at launch.
        if let event = muter.recoverIfNeeded() { AppController.note("media=\(event.rawValue) (at launch)") }
        installTerminationRestore()
        AudioRecorder.requestMicrophoneAccess { [weak self] granted in
            self?.micAvailable = granted
            AppController.note("microphone=\(granted)")
        }
    }

    func configureEngine() {
        guard !engineConfigured else { return }
        engineConfigured = true
        prefetchStreamingKey()
        configureCapture()
        pill.onCancel = { [weak self] in self?.cancel() }
        pill.onFinish = { [weak self] in self?.finishButton() }
        keepWarm?.activity()   // idle from launch: ping every 4 min for the first 2 h
        pill.onMode = { [weak self] mode in
            self?.keepWarmMode(mode)
            switch mode {
            case .warming: self?.engineOnState?(.warming)
            case .recording: self?.engineOnState?(.recording(level: 0))
            case .transcribing: self?.engineOnState?(.transcribing)
            case .hidden: self?.engineOnState?(.idle)
            case .error: break // Outcome supplies the exact PillOutcome word/preview.
            }
        }
        recorder.onLevel = { [weak self] level in
            guard let self else { return }
            self.pill.push(level: level)
            if self.machine.state == .recording { self.engineOnState?(.recording(level: max(0, min(1, level)))) }
        }
        recorder.onDisplayPCM = { [pcmTap] pcm in pcmTap.sendDisplay(pcm) }
    }

    func engineStart() {
        configureEngine()
        guard machine.state == .idle else { return }
        if forceFallback != .quota { keyStore.prefetch(services: ["groq-api", "elevenlabs-api"]) }
        prefetchStreamingKey()
        let requestAccess = dependencies?.requestMicrophoneAccess ?? AudioRecorder.requestMicrophoneAccess
        requestAccess { [weak self] in self?.micAvailable = $0 }
        doubleTap()
    }
    func engineFinish() { finishButton() }
    /// v1.19: the Deepgram key is read (once, cached) only when the host selected Deepgram; Groq's quota
    /// override never gates it.
    private func prefetchStreamingKey() {
        if dictationSTT == .deepgramStreaming { keyStore.prefetch(services: [DictationSTT.deepgramKeyService]) }
    }
    /// v1.14: turns the rig on only when `launchEnvironment` enables it (RigConfig); otherwise nothing
    /// is created, watched or redirected and this returns false.
    func engineEnableRig(launchEnvironment: [String: String], gesture: @escaping (RigGesture) -> Void) -> Bool {
        guard rig == nil else { return true }
        guard let config = RigConfig.fromLaunchEnvironment(launchEnvironment) else { return false }
        let watcher = RigWatcher(config: config, note: { AppController.note($0) }, gesture: gesture)
        rig = watcher
        watcher.start()
        AppController.note("rig=on")
        return true
    }
    /// Tests: a finish before the mic start completes is discarded by design (BT3); wait this out.
    var micStartPending: Bool { micStarting }
    /// Production permission prompting/AX reads may happen only when Bundle.main.bundleURL
    /// is an .app and executableURL is within Contents/MacOS of that same bundle.
    /// Pure, so it can be tested directly and fails closed outside an app bundle.
    static func isAppRuntime(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL
    ) -> Bool {
        TextInserter.isAppRuntime(bundleURL: bundleURL, executableURL: executableURL)
    }

    /// The explicit URL wins; else a non-empty `DICTATE_INJECT_WAV` path.
    static func injectedAudioURL(_ explicit: URL?, environment: [String: String]) -> URL? {
        if let explicit { return explicit }
        guard let path = environment["DICTATE_INJECT_WAV"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// A host's single ⌥ tap, exactly as the standalone hotkey: pre-starts capture while idle
    /// (the double-tap window then hides the engine start), finishes a recording, recovers held text.
    func engineTap() {
        configureEngine()
        hotkey(.tap)
    }
    func engineRecoverStaleMute() -> String? {
        guard let event = muter.recoverIfNeeded() else { return nil }
        AppController.note("media=\(event.rawValue) (host launch)")
        return event.rawValue
    }
    func engineCancel() { cancel() }
    func engineEscape() { escape() }
    func engineHotkey(_ signal: TapSignal) { hotkey(signal) }
    func enginePasteHeld() { outcomeEvent(.recoverTap) }
    func engineCopyHeld() {
        guard let text = outcomeText, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// ⌘V is only delivered once Accessibility is granted; note the moment it is.
    private func watchAccessibilityGrant() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            if AXIsProcessTrusted() {
                AppController.note("accessibility=true after grant")
            } else {
                self?.watchAccessibilityGrant()
            }
        }
    }

    private func retryTapUntilGranted() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            if self.hotkeys.start() {
                AppController.note("eventTap=true after grant")
            } else {
                self.retryTapUntilGranted()
            }
        }
    }

    // MARK: - Inputs

    private func doubleTap() {
        clearOutcome()
        perform(machine.doubleTap())
    }

    /// ⌥⌥ starts, one clean ⌥ tap finishes (A2). A clean tap while idle may be
    /// the first half of a double-tap: prewarm capture and cleanup.
    private func hotkey(_ signal: TapSignal) {
        if pillOutcome?.isRecoverable == true, machine.state == .idle {
            switch signal {
            case .tap:
                // The tap may be the first of a new ⌥⌥: pre-start capture so that dictation is not cold.
                // A lone recovery tap simply lets the pre-start lapse (lone-tap release).
                prewarmEngine()
                recoveryTap?.cancel()
                let work = DispatchWorkItem { [weak self] in self?.outcomeEvent(.singleOptionTap) }
                recoveryTap = work
                // A second press can start at the edge of the window and last maxHold.
                DispatchQueue.main.asyncAfter(deadline: .now() + DoubleTapDetector.defaultWindow + DoubleTapDetector.defaultMaxHold,
                                              execute: work)
            case .doubleTap: doubleTap()
            case .none: break
            }
            return
        }
        if signal == .doubleTap { clearOutcome() }
        if signal == .tap, machine.state == .idle {
            clearOutcome()
            if fakeTranscript == nil, engineMode == .dictate {
                if forceFallback == nil { Task { [groqCleaner] in await groqCleaner.warmUp() } }
                warmLocalModel()
                keepWarmTap()
            }
            prewarmEngine()
        }
        perform(machine.handle(signal))
    }

    /// Activity restarts the idle clock; a dictation in flight is never pinged (its own requests warm the connection).
    private func keepWarmMode(_ mode: PillPanel.Mode) {
        guard let keepWarm else { return }
        keepWarm.setBusy(mode == .warming || mode == .recording || mode == .transcribing)
        keepWarm.activity()
    }

    /// First tap: also warm the STT session (the cleanup session is warmed above); the first chunk is the latency that matters.
    private func keepWarmTap() {
        guard let keepWarm, forceFallback != .quota else { return }
        keepWarm.activity()
        Task { await warmSTTSession() }
    }

    private func warmSTTSession() async {
        guard let key = keyStore.key(for: "groq-api"), !key.isEmpty else { return }
        if let (_, response) = try? await sttTransport.send(TranscriptCleaner.makeGroqWarmRequest(key: key)) {
            rateLimitRelay.observe(GroqRateLimit(response: response, endpoint: .stt))
        }
    }

    /// One keep-warm tick: GET /models on both Groq sessions (STT, and cleanup in dictate mode).
    private func keepWarmPing() async {
        let plan = await MainActor.run { (forceFallback != .quota, engineMode == .dictate) }
        guard plan.0 else { return }
        await warmSTTSession()
        if plan.1 { await groqCleaner.warmUp() }
    }

    private func warmLocalModel() {
        Task { [localCleaner] in await localCleaner.warmUp() }
    }

    private func logKeyStates() {
        let state = keyStore.missing(for: "groq-api")?.rawValue ?? "ok"
        Self.note("keys=groq:\(state) reader=\(keyStore.readerName)" + (keyStore.failureReason(for: "groq-api").map { " key_unavailable=\($0)" } ?? ""))
    }

    func showOutcome(_ kind: PillOutcome.Kind, text: String? = nil) {
        clearOutcome()
        outcomeText = text
        pillOutcome = PillOutcome(kind, hasText: text?.isEmpty == false)
        renderOutcome()
        engineOnState?(.outcome(kind, text: text))
        guard pillOutcome?.isVisible == true else { return }
        let start = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.outcomeEvent(.tick(elapsed: ProcessInfo.processInfo.systemUptime - start))
        }
        outcomeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func outcomeEvent(_ event: PillOutcome.Event) {
        guard var outcome = pillOutcome else { return }
        let output = outcome.handle(event)
        pillOutcome = outcome
        let text = outcomeText
        if output.label == nil { clearOutcome() }
        else { renderOutcome() }
        if output.pasteHeldText, let text {
            pill.show(.transcribing, status: "pasting")
            engineOnState?(.transcribing)
            let myGeneration = generation
            inserter.insert(text, onResult: { [weak self] result in
                guard let self, myGeneration === self.generation else { return }
                switch result {
                case .confirmed:
                    self.showOutcome(.ok)
                case .timedOut, .held:
                    let reason = result == .timedOut ? "paste_timeout" : "focus_changed"
                    let recovery = self.inserter.heldText ?? text
                    self.rememberHeldDictation(recovery)
                    self.showOutcome(.held(reason), text: recovery)
                }
            })
        }
    }

    private func renderOutcome() {
        guard let outcome = pillOutcome, let label = outcome.label else { pill.hide(); return }
        pill.show(.error, held: outcome.showsPasteAffordance, status: label)
    }

    private func clearOutcome() {
        recoveryTap?.cancel()
        recoveryTap = nil
        outcomeTimer?.invalidate()
        outcomeTimer = nil
        pillOutcome = nil
        outcomeText = nil
        pill.hide()
    }

    /// First ⌥ tap: start the engine now so a Bluetooth headset's profile
    /// switch overlaps the second tap. Stopped silently if no ⌥⌥ follows.
    private func prewarmEngine() {
        let token = generation
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.capture.firstTapAsync(start: { try await self.recorder.startAsync(device: $0) },
                isCancelled: { self.generation !== token || self.machine.state != .idle })
        }
    }

    private func checkForeignHFP(_ profile: String) {
        if foreignHFP.observe(profile: profile, engineAllocated: recorder.isAllocated, idle: machine.state == .idle) {
            Self.note("bt_hfp_foreign=1 bt_profile=\(profile) engine_allocated=false")
        }
    }

    private func configureCapture() {
        capture.note = { AppController.note($0) }
        capture.dropHooks = { [weak self] in
            guard let self else { return }
            self.recorder.onPCMChunk = nil
            guard self.btEndNotePending else { return }
            self.btEndNotePending = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                let profile = BluetoothProfile.sample()
                Self.note("bt_after3s=\(profile) bt_profile=\(profile) engine_allocated=\(self.recorder.isAllocated)")
                self.checkForeignHFP(profile)
            }
        }
        capture.onEpochChanged = { [weak self] token in
            self?.recorder.onFirstBuffer = { [weak self] in
                self?.capture.bufferArrived(at: ProcessInfo.processInfo.systemUptime, epoch: token)
            }
            self?.recorder.onCaptureFailure = { [weak self] failure in
                guard let self else { return }
                self.captureFailure = failure
                self.capture.engineFailed(epoch: token)
            }
        }
        // Also bind the initial prewarm epoch before any recording has begun.
        capture.onEpochChanged?(capture.epoch)
        capture.onFailure = { [weak self] in
            guard let self else { return }
            let failure = self.captureFailure
            self.captureFailure = nil
            // v1.8 (L2): the health clock heard nothing: `error:mic_dead` with what was really kept.
            if let failure, failure.reason == .micDead {
                self.sessionNote(failure.note)
                self.fail(reason: CaptureFailure.Reason.micDead.rawValue, duration: failure.durationSeconds,
                          bytes: failure.bytes, latencyMs: 0)
                return
            }
            guard self.fakeTranscript == nil else { return }
            if let failure { Self.note(failure.note) }
            self.fail(reason: "mic_\(self.micAvailable ? "start" : "denied")", duration: failure?.durationSeconds ?? 0,
                      bytes: failure?.bytes ?? 0, latencyMs: 0)
        }
        capture.onMaxDuration = { [weak self] in
            guard let self else { return }
            self.perform(self.machine.maxDurationReached())
        }
        capture.onEffect = { [weak self] effect in
            guard let self else { return }
            switch effect {
            case .showWarming: self.pill.show(.warming)
            case .showLive:
                if self.machine.state == .recording {
                    self.pill.show(.recording)
                    self.pauseMedia()
                }
            default: break
            }
        }
    }

    /// Recording is live: mute the output (media keeps playing). Only a device
    /// with no mute flag falls back to pausing media.
    private func pauseMedia() {
        guard fakeTranscript == nil, dependencies?.manageMedia != false else { return }
        if let event = muter.recoverIfNeeded() { mediaLog.append(event.rawValue) }
        let event = muter.mute()
        switch event {
        case .muted:
            mediaLog.append("muted")
            let watchdog = DispatchWorkItem { [weak self] in
                guard let self, let restored = self.muter.restore() else { return }
                AppController.note("mute watchdog fired: \(restored.rawValue)")
            }
            muteWatchdog?.cancel()
            muteWatchdog = watchdog
            DispatchQueue.main.asyncAfter(deadline: .now() + 330, execute: watchdog)   // 5.5 min
        case .unsupported:
            let paused = media.pauseIfPlaying()
            mediaLog.append(paused == .paused ? "paused:no_mute" : paused.rawValue)
            if paused == .paused {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, let event = self.media.verifyAfterPause() else { return }
                    self.mediaLog.append(event.rawValue)
                }
            }
        default:
            mediaLog.append(event.rawValue)
        }
    }

    /// Every end path (paste, cancel, error, silence, cap) restores the mute
    /// flag on the device we muted, and resumes anything the fallback paused.
    private func resumeMedia() -> String {
        guard dependencies?.manageMedia != false else { return "none" }
        muteWatchdog?.cancel()
        if let event = muter.restore() { mediaLog.append(event.rawValue) }
        if let event = media.resumeIfWePaused() { mediaLog.append(event.rawValue) }
        defer { mediaLog = [] }
        guard !mediaLog.isEmpty else { return "none" }
        // v1.9 (L2): how often the flag was muted again while this dictation held it.
        let reapplied = mediaLog.contains("muted") ? " mute_reapplied=\(muter.reapplied)" : ""
        return mediaLog.joined(separator: ">") + reapplied
    }

    /// Quit (menu) and SIGTERM (launchctl kickstart/bootout) both restore the
    /// mute flag before the process goes away.
    private func installTerminationRestore() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.muter.restore()
        }
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            self?.muter.restore()
            exit(0)
        }
        source.resume()
        signalSource = source
    }

    /// v1.18: what leaves the pipeline. A paste-mode dictation that ends with the spoken stop phrase
    /// (`TrailingStopPhrase`) is delivered without it; a capture-only host (Archie's conversation) always
    /// gets the full transcript, because it routes the phrase itself. Counts only are logged.
    static func deliveredText(_ text: String, usesPaste: Bool) -> String {
        guard usesPaste else { return text }
        let stripped = TrailingStopPhrase.strip(text)
        guard stripped.matched else { return text }
        note("voice_stop=1 stage=final removed_chars=\(text.count - stripped.text.count)")
        return stripped.text
    }

    private func finishButton() {
        if pillOutcome?.isRecoverable == true { outcomeEvent(.recoverTap) }
        else { perform(machine.finishButton()) }
    }
    private func cancel() {
        inserter.cancelTyping()
        if pillOutcome != nil { outcomeEvent(.dismissTap) }
        else {
            if machine.state == .idle { capture.end(.cancel) }
            perform(machine.cancel())
        }
    }
    private func escape() {
        inserter.cancelTyping()
        if pillOutcome != nil { outcomeEvent(.escape) }
        else {
            if machine.state == .idle { capture.end(.cancel) }
            perform(machine.cancel())
        }
    }

    private func perform(_ action: DictationAction) {
        switch action {
        case .none: break
        case .startRecording: beginRecording()
        case .finishRecording: endRecording()
        case .cancelRecording: cancelAll()
        }
    }

    // MARK: - Flow

    private func beginRecording() {
        // ST2: a new dictation cancels the previous insertion's pending 20-s observation.
        editLearner.cancelPending()
        clearOutcome()
        logKeyStates()
        sessionPolicy = EnginePolicy(mode: engineMode, fallback: forceFallback, quota: quotaStore.current, now: Date())
        sessionPolicy.keyUnavailable = fakeTranscript == nil && keyStore.missing(for: "groq-api") == .denied
        if let dependencies { recordingTarget = dependencies.frontmostTarget() }
        else { recordingTarget = Self.frontmostTarget() }
        generation = CaptureEpoch()
        let token = generation
        destinationReadID += 1
        let readID = destinationReadID
        recordingDestination = nil
        recordingDestinationPending = dependencies == nil || dependencies?.focusDestination != nil
        if recordingDestinationPending {
            let readDestination = focusDestinationReader
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let destination = readDestination()
                DispatchQueue.main.async {
                    guard let self, self.generation === token, self.destinationReadID == readID else { return }
                    self.recordingDestination = destination
                    self.recordingDestinationPending = false
                }
            }
        }
        captureFailure = nil
        if let stale = openSession { noteSessionEnd(id: stale.id, stats: stale.stats ?? recorder.stats, outcome: "abandoned", entry: nil) }
        let session = String(UUID().uuidString.prefix(8)).lowercased()
        openSession = (session, nil)
        sessionNote("session=\(session) event=start")
        // v1.27 (B3): read at session start; off by default (then no trace object exists at all).
        transcriptTrace = TranscriptTrace.enabled(transcriptTraceDefaults)
            ? TranscriptTrace(directory: TranscriptTrace.directory(logURL: paths.logURL), sessionID: session) : nil
        if let transcriptTrace { transcriptTraces[session] = transcriptTrace }
        if transcriptTrace != nil { sessionNote("transcript_trace=on") }
        btStart = BluetoothProfile.sample()
        btEndNotePending = true
        recordingStarted = Date()
        micStarting = true
        pill.show(.warming)
        statusItem?.setRecording(true)
        // BT3: establish the recording boundary before either asynchronous start
        // completes, so built-in bridge audio feeds the existing transcribers.
        recorder.resetCapture()
        attachTranscribers()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cancelled = { self.generation !== token || self.machine.state != .recording }
            let ready = await self.capture.beginRecordingAsync(at: ProcessInfo.processInfo.systemUptime,
                start: { try await self.recorder.startAsync(device: $0) },
                rebuild: { try await self.recorder.rebuildAsync() },
                wait: { seconds in await self.captureScheduler.wait(seconds) },
                isCancelled: cancelled)
            guard !cancelled() else { return }
            self.micStarting = false
            if !ready, self.fakeTranscript == nil {
                Self.note("warm_phase=\(self.capture.warmup.phase) engine_running=\(self.recorder.isRunning)")
                self.fail(reason: "mic_\(self.micAvailable ? "start" : "denied")", duration: 0, bytes: 0, latencyMs: 0)
                return
            }
            self.traceFocus("pill shown")
        }
    }

    private func attachTranscribers() {
        if fakeTranscript == nil {
            let engine = dependencies?.makeApple() ?? AppleTranscriber()
            apple = engine
            let selectedStreaming = dictationSTT == .deepgramStreaming && !st1REDMutationForcePreST1Factory
            let streamingKeyDenied = selectedStreaming && keyStore.missing(for: DictationSTT.deepgramKeyService) == .denied
            if selectedStreaming {
                // Counts/reasons only. A denied key keeps this recording on the Groq path.
                Self.note("stt_selected=deepgram stt_effective=\(streamingKeyDenied ? "groq" : "deepgram")")
                if streamingKeyDenied { Self.note("stt_fallback=groq reason=missing_key") }
            }
            sessionPolicy.sttProvider = selectedStreaming && !streamingKeyDenied ? .deepgramStreaming : .groqChunked
            effectiveSTT = sessionPolicy.sttProvider
            if sessionPolicy.usesStreamingSTT {
                let token = generation
                let voiceStopEnabled = sessionPolicy.usesPaste
                let keys = keyStore
                let qStore = quotaStore
                let incremental = sessionPolicy.usesCleanup && sessionPolicy.usesGroqCleanup ? IncrementalCleaner(cleaner: groqCleaner, quotaProvider: { qStore.current }) : nil
                if let trace = transcriptTrace { incremental?.onCleaned = { trace.cleaned($0) }; incremental?.onCleanerInput = { trace.cleanerIn($0) } }
                incrementalCleaner = incremental
                let stopPhrase = StreamingStopPhrase()
                let observer = onStreamingSegment
                let session = DeepgramStreamingTranscriber(transport: wsTransport, apiKey: {
                    guard let key = keys.key(for: DictationSTT.deepgramKeyService) else { throw TranscriptionError.missingKey }
                    return key
                }, keytermsURL: keytermsURL, clock: streamingClock,
                   onFinalSegment: { [weak self] index, text in
                       observer?(index, text)
                       incremental?.append(index: index, text: text)
                       // The retained suffix catches a stop phrase split across final segments.
                       if voiceStopEnabled, stopPhrase.append(text) { self?.voiceStopHeard(token: token) }
                   },
                   onFailure: { _ in incremental?.cancel() })
                streaming = session
                recorder.onPCMChunk = { [pcmTap] pcm in
                    engine.append(pcm)
                    session.append(pcm)
                    pcmTap.send(pcm)
                }
            } else if chunkedEnabled {
                let token = generation
                let voiceStopEnabled = sessionPolicy.usesPaste
                let keys = keyStore
                let qStore = quotaStore
                let incremental = sessionPolicy.usesCleanup && sessionPolicy.usesGroqCleanup ? IncrementalCleaner(cleaner: groqCleaner, quotaProvider: { qStore.current }) : nil
                let trace = transcriptTrace
                let shadow = localSTTShadowProvider?()
                shadow?.trace = trace.map { trace in { trace.shadow(index: $0, cloud: $1, local: $2) } }
                if let trace { incremental?.onCleaned = { trace.cleaned($0) }; incremental?.onCleanerInput = { trace.cleanerIn($0) } }
                incrementalCleaner = incremental
                let streaming = GroqChunkedTranscriber(transport: sttTransport, apiKey: {
                    guard let key = keys.key(for: "groq-api") else { throw TranscriptionError.missingKey }
                    return key
                }, scribeAPIKey: {
                    guard let key = keys.key(for: "elevenlabs-api") else { throw TranscriptionError.missingKey }
                    return key
                }, prompt: prompt, hedgeAfterMs: GroqChunkedTranscriber.dictationHedgeAfterMs,
                   rejoinGuard: GroqChunkedTranscriber.rejoinGuardEnabled(environment: ProcessInfo.processInfo.environment),
                   lowSpeechGuard: GroqChunkedTranscriber.lowSpeechGuardEnabled(environment: ProcessInfo.processInfo.environment),
                   edgeGuard: GroqChunkedTranscriber.edgeGuardEnabled(environment: ProcessInfo.processInfo.environment),
                   onChunkText: { [weak self] index, text in
                       incremental?.append(index: index, text: text)
                       if voiceStopEnabled, TrailingStopPhrase.endsDictation(text) { self?.voiceStopHeard(token: token) }
                   },
                   onChunkTrace: trace.map { trace in { index, final, prompt, raw in
                       trace.chunk(index: index, final: final, prompt: prompt, raw: raw)
                   } },
                   onChunkSegments: trace.map { trace in { index, description in trace.segments(index: index, description) } },
                   onGroqRateLimit: { [rateLimitRelay] in rateLimitRelay.observe($0) }, local: localSTTProvider?(), shadow: shadow,
                   speechMs: speechMsProvider?())
                chunked = streaming
                recorder.onPCMChunk = { [pcmTap] pcm in
                    engine.append(pcm)
                    streaming.append(pcm)
                    pcmTap.send(pcm)
                }
            } else {
                recorder.onPCMChunk = { [pcmTap] pcm in
                    engine.append(pcm)
                    pcmTap.send(pcm)
                }
            }
            Task { try? await engine.start() }
            if sessionPolicy.usesCleanup, sessionPolicy.usesGroqCleanup {
                Task { [groqCleaner] in await groqCleaner.warmUp() }
            }
        } else {
            recorder.onPCMChunk = { [pcmTap] pcm in pcmTap.send(pcm) }
        }
    }

    /// v1.18: a chunk of the live recording ended with the standalone stop phrase -- finish like the
    /// second Option tap would. Only the recording that heard it, and only while it is still recording;
    /// the final transcript is stripped by the same rule, so a phrase that was NOT last stays dictated.
    private func voiceStopHeard(token: CaptureEpoch) {
        Task { @MainActor [weak self] in
            guard let self, self.generation === token, self.machine.state == .recording else { return }
            Self.note("voice_stop=1 stage=live")
            self.perform(self.machine.finishButton())
        }
    }

    private func dropTranscriber() {
        incrementalCleaner?.cancel()
        incrementalCleaner = nil
        recorder.onPCMChunk = nil
        chunked?.cancel()
        chunked = nil
        streaming?.cancel()
        streaming = nil
    }

    private func endRecording() {
        if !Self.f10LegacyForTesting {
            if let dependencies { recordingTarget = dependencies.frontmostTarget() }
            else { recordingTarget = Self.frontmostTarget() }
            let targetNote = "paste_target=stop_focus app=\(recordingTarget?.bundleID.isEmpty == false ? recordingTarget!.bundleID : "-")"
            Self.note(targetNote)
            dependencies?.f10Note?(targetNote)
            destinationReadID += 1
            let readID = destinationReadID
            let token = generation
            recordingDestination = nil
            recordingDestinationPending = dependencies == nil || dependencies?.focusDestination != nil
            if recordingDestinationPending {
                let readDestination = focusDestinationReader
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let destination = readDestination()
                    DispatchQueue.main.async {
                        guard let self, self.generation === token, self.destinationReadID == readID else { return }
                        self.recordingDestination = destination
                        self.recordingDestinationPending = false
                    }
                }
            }
        }
        if micStarting && !recorder.bridgeHasAudio {
            machine = DictationStateMachine()
            cancelAll()
            return
        }
        micStarting = false
        statusItem?.setRecording(false)
        let finishedAt = Date()
        let finishClock = DispatchTime.now()
        let warmMs = capture.warmup.warmMs
        let samples = capture.end(.finished(.ok)) // flush final audio before detaching sessions
        // This outcome owns its session from here on: a new dictation cannot repurpose it.
        if let session = takeOpenSession(stats: recorder.stats) { finishing[ObjectIdentifier(generation)] = session }
        recorder.onPCMChunk = nil
        let mediaEvents = resumeMedia()
        let duration = finishedAt.timeIntervalSince(recordingStarted ?? finishedAt)
        let bytes = 44 + samples.count * 2
        let appleSession = apple
        apple = nil
        let chunkedSession = chunked
        chunked = nil
        let streamingSession = streaming
        streaming = nil
        let incrementalSession = incrementalCleaner
        incrementalSession?.seal()   // the last chunk's text lands after this tap
        let myGeneration = generation
        pill.show(.transcribing)

        if fakeTranscript == nil, AudioLevel.isSilent(samples) {
            appleSession?.cancel()
            chunkedSession?.cancel()
            streamingSession?.cancel()
            machine.transcriptionFinished()
            fail(reason: "silence", duration: duration, bytes: bytes, latencyMs: 0)
            return
        }

        let fake = fakeTranscript
        let localCleaner = self.localCleaner
        let groqCleaner = self.groqCleaner
        let groqSTT = self.groqSTT
        let policy = sessionPolicy
        let shadowEnabled = self.shadowEnabled && policy.usesGroqSTT
        let vocabularyPrompt = self.prompt
        let trace = transcriptTrace
        var timeline = Timeline(media: mediaEvents, warmMs: warmMs, capture: recorder.stats, micFallback: capture.usedBuiltIn, btStart: btStart,
                                capturedSeconds: Double(samples.count) / AudioRecorder.sampleRate,
                                peakDBFS: AudioLevel.peakDBFS(samples))
        timeline.keepWarmPings = keepWarmPings
        let work = Task {
            var pipeline = PipelineReport()
            var shadow: Task<(appleNames: Int, groqNames: Int, milliseconds: Int)?, Never>?
            var result: Result<String, Error>
            if let fake {
                result = .success(fake)
            } else {
                let sttStart = Date()
                let stt: EnginePolicy.STTResult
                if let streamingSession {
                    // v1.19: the recording's full capture, encoded only if the stream turns out incomplete.
                    stt = await policy.transcribe(apple: appleSession, streaming: streamingSession, at: finishClock,
                        wholeWAV: {
                            let wav = WAVEncoder.encode(samples: WAVEncoder.pcm16(from: samples), sampleRate: 24_000)
                            return try await groqSTT.transcribe(wav: wav, prompt: vocabularyPrompt)
                        },
                        onIncomplete: { _ in incrementalSession?.cancel() })
                } else {
                    stt = await policy.transcribe(apple: appleSession, chunked: chunkedSession, at: finishClock)
                }
                result = stt.result
                // M2: no path pastes or cleans a Whisper repetition loop (chunks were guarded already).
                if case .success(let raw) = result {
                    let guarded = RepetitionGuard.collapseRuns(raw)
                    if guarded.loops > 0 { result = .success(guarded.text); timeline.rawLoopCollapses = guarded.loops }
                }
                pipeline.path = stt.path
                let incrementalSTT = EnginePolicy.isIncrementalPath(pipeline.path)
                if let streamed = stt.streamed {
                    timeline.streaming = streamed
                    if pipeline.path == "deepgram-streaming" { pipeline.chunks = streamed.finalSegments }
                }
                if let joined = stt.joined {
                    pipeline.chunks = joined.chunks
                    pipeline.lastChunkMs = joined.lastChunkMs
                    timeline.chunked = joined
                    if pipeline.path == "apple" { pipeline.chunkFallback = joined.failedCount }
                    if shadowEnabled, pipeline.path == "groq-chunked" {
                        shadow = Task.detached {
                            let raw = await stt.appleFinal.value ?? ""
                            guard ShadowScore.overlap(raw) >= 0.60 else { return nil }
                            return (ShadowScore.nameCount(raw), ShadowScore.nameCount(joined.text), 0)
                        }
                    }
                }
                pipeline.sttMs = Int(Date().timeIntervalSince(chunkedSession == nil && streamingSession == nil ? sttStart : finishedAt) * 1000)
                if shadowEnabled, pipeline.path == "apple", case .success(let raw) = result,
                   ShadowScore.overlap(raw) >= 0.60 {
                    let appleNames = ShadowScore.nameCount(raw)
                    shadow = Task.detached {
                        let wav = WAVEncoder.encode(samples: WAVEncoder.pcm16(from: samples), sampleRate: 24_000)
                        let start = DispatchTime.now()
                        let groqRaw = (try? await groqSTT.transcribe(wav: wav, prompt: vocabularyPrompt)) ?? ""
                        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                        return (appleNames, ShadowScore.nameCount(groqRaw), elapsed)
                    }
                }
                // generation/machine are main-thread state: never read them from this task.
                guard await MainActor.run(body: { myGeneration === self.generation && self.machine.state == .transcribing }) else {
                    incrementalSession?.cancel()
                    return
                }
                timeline.cleanupCalls = incrementalSession?.callCount ?? 0
                if incrementalSession?.needsFallback == true {
                    pipeline.cleanupMode = "incremental_fallback"
                    timeline.cleanupFallbackReason = incrementalSession?.fallbackReason
                }
                if case .success(let raw) = result, !raw.isEmpty, (!policy.usesCleanup || !TranscriptCleaner.shouldClean(raw)) {
                    incrementalSession?.cancel()
                    pipeline.cleanup = policy.usesCleanup ? "skipped:short" : "skipped:capture_only"
                    timeline.incrementalSkipped = !incrementalSTT ? "not_chunked" :
                        (pipeline.chunks ?? 0) <= 2 ? "short" : "short_text"
                } else if case .success(let raw) = result, !raw.isEmpty {
                    let cleanStart = Date()
                    let incremental: IncrementalCleaner.Result?
                    if incrementalSTT, let incrementalSession {
                        incremental = await incrementalSession.finish(totalChunks: pipeline.chunks ?? 0, rawText: raw,
                            single: { fullRaw in
                                trace?.cleanerIn(fullRaw)
                                let outcome = await policy.clean(fullRaw, groq: groqCleaner, local: localCleaner)
                                trace?.cleaned(outcome.text)
                                return .init(text: outcome.text, label: outcome.label, model: outcome.model,
                                             stats: outcome.stats, calls: outcome.calls)
                            })
                    } else {
                        incrementalSession?.cancel()
                        incremental = nil
                    }
                    guard await MainActor.run(body: { myGeneration === self.generation && self.machine.state == .transcribing }) else { return }
                    pipeline.cleanupMode = incremental?.mode ?? "single"
                    timeline.cleanupCalls = incremental?.calls ?? 0
                    timeline.cleanupFallbackReason = incremental?.fallbackReason
                    timeline.incrementalSkipped = incremental?.skippedReason ??
                        (!incrementalSTT ? "not_chunked" : nil)
                    if let text = incremental?.text {
                        pipeline.text = text
                        pipeline.cleanup = incremental?.single?.label ?? "ok"
                        pipeline.cleanupModel = incremental?.single?.model ?? groqCleaner.model
                        timeline.cleanup = incremental?.stats
                        if let label = pipeline.cleanup, label.hasPrefix("cleanup_model_fallback=") {
                            timeline.cleanupModelFallback = String(label.dropFirst("cleanup_model_fallback=".count))
                        }
                    } else {
                        trace?.cleanerIn(raw)
                        let outcome = await policy.clean(raw, groq: groqCleaner, local: localCleaner)
                        trace?.cleaned(outcome.text)
                        pipeline.text = outcome.text
                        pipeline.cleanup = outcome.label
                        pipeline.cleanupModel = outcome.model
                        timeline.cleanup = outcome.stats
                        timeline.cleanupCalls += outcome.calls
                        if outcome.label.hasPrefix("cleanup_model_fallback=") {
                            timeline.cleanupModelFallback = String(outcome.label.dropFirst("cleanup_model_fallback=".count))
                        }
                    }
                    // v1.28 FR3-C: a short sentence-final answer the cleaner dropped is put back (model-independent).
                    if let cleaned = pipeline.text, cleaned != raw, pipeline.cleanup?.hasPrefix("skipped:") != true {
                        let tail = TranscriptCleaner.restoreShortTail(raw: raw, cleaned: cleaned)
                        if tail.restored {
                            pipeline.text = tail.text
                            Self.note("cleanup_tail_restored=1")
                        }
                    }
                    pipeline.cleanupMs = Int(Date().timeIntervalSince(cleanStart) * 1000)
                }
                timeline.cleanupMode = pipeline.cleanupMode
            }
            if fake != nil { timeline.incrementalSkipped = "disabled_fake" }
            if !policy.usesCleanup { pipeline.cleanupMode = "none"; timeline.incrementalSkipped = nil }
            timeline.cleanupMode = pipeline.cleanupMode
            if pipeline.cleanupMode == "single", timeline.incrementalSkipped == nil {
                timeline.incrementalSkipped = EnginePolicy.isIncrementalPath(pipeline.path) ? "none_cleanable_before_finish" : "not_chunked"
            }
            if let shadow, case .success(let raw) = result {
                let pastedNames = ShadowScore.nameCount(pipeline.text ?? raw)
                Task.detached {
                    guard let counts = await shadow.value else { return }
                    Self.note(ShadowScore.line(appleNames: counts.appleNames, pastedNames: pastedNames,
                                              groqNames: counts.groqNames, milliseconds: counts.milliseconds))
                }
            }
            let report = pipeline
            let finalTimeline = timeline
            let finalResult = result
            // 1.30.0 F10 fix round (read finding 4): the stop-time destination read runs off the main thread; when the
            // text is ready first, wait for it (bounded 1 s) instead of holding text whose focus never moved.
            if !Self.f10PendingWaitLegacyForTesting {
                for _ in 0..<50 {
                    let pending = await MainActor.run { myGeneration === self.generation && self.recordingDestinationPending }
                    if !pending { break }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            await MainActor.run {
                guard myGeneration === self.generation, self.machine.state == .transcribing else { return }
                self.incrementalCleaner?.cancel()
                self.incrementalCleaner = nil
                self.machine.transcriptionFinished()
                let latency = Int(Date().timeIntervalSince(finishedAt) * 1000)
                let entry = { (chars: Int, app: String, outcome: DictationOutcome) -> DictationLogEntry in
                    var e = DictationLogEntry(time: Date(), durationSeconds: duration, audioBytes: bytes, latencyMs: latency,
                                              chars: chars, frontmostBundleID: app, outcome: outcome)
                    e.incrementalSkipped = report.cleanupMode == "single" ? finalTimeline.incrementalSkipped : nil
                    e.hedges = finalTimeline.chunked?.hedges
                    e.hedgeWins = finalTimeline.chunked?.hedgeWins
                    if fake == nil {
                        e.path = report.path
                        e.sttMs = report.sttMs
                        e.cleanupMs = report.cleanupMs
                        e.cleanupModel = report.cleanupModel
                        e.cleanup = report.cleanup
                        e.cleanupMode = report.cleanupMode
                        e.chunks = report.chunks
                        e.lastChunkMs = report.lastChunkMs
                        e.chunkFallback = report.chunkFallback
                    }
                    return e
                }
                var delivered: String?
                if case .success(let raw) = finalResult, !raw.isEmpty {
                    delivered = Self.deliveredText(report.text ?? raw, usesPaste: policy.usesPaste)
                }
                // v1.28 FR2-B: a cleaner rejection on weak audio evidence never pastes the raw transcript.
                var noSpeechHold = false
                if case .success(let raw) = finalResult, !raw.isEmpty, policy.usesCleanup,
                   NoSpeechGuard.garbageRejected(cleanupLabel: report.cleanup, fallbackReason: finalTimeline.cleanupFallbackReason) {
                    let evidence = NoSpeechGuard.evidence(samples: samples, text: raw, vocabulary: vocabularyPrompt)
                    Self.note(evidence.note)
                    noSpeechHold = evidence.weak
                }
                switch finalResult {
                case .success(let raw) where !raw.isEmpty && noSpeechHold:
                    // Nothing pasted; the text stays available to "Paste last dictation" only (no pill paste button).
                    self.rememberHeldDictation(delivered ?? raw)
                    self.showOutcome(.held("no_speech"))
                    self.appendLog(entry(0, AppController.frontmostBundleID(), .held("no_speech")), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                case .success(let raw) where !raw.isEmpty && delivered?.isEmpty == true:
                    // v1.18: the whole dictation was the spoken stop phrase -- nothing to paste.
                    self.showOutcome(.held("no_stt"))
                    self.appendLog(entry(0, AppController.frontmostBundleID(), .held("no_stt")), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                case .success(let raw) where !raw.isEmpty:
                    let text = delivered ?? raw
                    if fake == nil, ShadowScore.overlap(raw) >= 0.60 {
                        Self.note(ShadowScore.namesLine(rawNames: ShadowScore.nameCount(raw),
                                                       pastedNames: ShadowScore.nameCount(text), path: report.path,
                                                       pastedText: text))
                    }
                    let start = self.recordingTarget
                    let startDestination = self.recordingDestination, startPending = self.recordingDestinationPending
                    let publicTimeline = DictationTimeline(latency_ms: latency, stt_ms: report.sttMs,
                        cleanup_ms: report.cleanupMs, chunks: report.chunks, path: report.path,
                        cleanup_mode: policy.usesCleanup ? report.cleanupMode : "none", fallback: policy.fallbackLabel)
                    // v1.27 FR1-F: `pasted=` only on success — a capture-only host's delivery here, a paste/type
                    // once it is confirmed (below), the rig's file once written.
                    policy.deliver(text, transcript: {
                        if !policy.usesPaste { trace?.pasted($0) }
                        self.engineOnTranscript?($0, publicTimeline)
                    }, paste: { text in
                        // v1.14: under the rig the paste goes to the row's file, never to the frontmost app.
                        if let rig = self.rig {
                            let row = rig.row ?? "none"
                            do {
                                try RigSink.write(text, row: row, config: rig.config)
                                trace?.pasted(text)
                                Self.note("rig_sink=file row=\(row) chars=\(text.count)")
                                self.showOutcome(.ok)
                                self.appendLog(entry(text.count, "rig", .ok), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                            } catch {
                                Self.note("rig_sink=error row=\(row)")
                                self.showOutcome(.held("rig_sink"), text: text)
                                self.appendLog(entry(text.count, "rig", .held("rig_sink")), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                            }
                            return
                        }
                        var pasteApp = ""
                        self.inserter.insert(text, shouldInsert: {
                            let now = self.currentTarget()
                            pasteApp = now?.bundleID ?? ""
                            var decision = InsertionTarget.decide(start: start, now: now)
                            var moved = decision == .hold
                            if decision == .paste, startPending {
                                decision = .hold
                                AppController.note("insertion_hold=destination_unresolved")
                            } else if decision == .paste, startDestination != nil, self.focusDestinationReader()?.moved(from: startDestination) == true {
                                decision = .hold
                                moved = true
                                AppController.note("insertion_hold=destination_changed")
                            }
                            switch decision {
                            case .paste:
                                self.clearOutcome()
                                self.pill.show(.transcribing, status: "pasting")
                                self.engineOnState?(.transcribing)
                                self.traceFocus("pasting")
                                return true
                            case .hold:
                                if moved && !AppController.f10LegacyForTesting {
                                    AppController.note("held_reason=moved_after_stop")
                                    self.dependencies?.f10Note?("held_reason=moved_after_stop")
                                }
                                self.inserter.pasteboard.clearContents()   // NSPasteboard.general live; a test's own board
                                self.inserter.pasteboard.setString(text, forType: .string)
                                return false
                            }
                        }, onResult: { result in
                            // Finish the original session log even if a newer recording has
                            // started. Only the current generation may change its surface.
                            let outcome: DictationOutcome
                            switch result {
                            case .confirmed:
                                outcome = .ok
                                trace?.pasted(text)
                                if myGeneration === self.generation {
                                    if let cleanup = report.cleanup, cleanup != "skipped:short", cleanup.hasPrefix("skipped:") || cleanup.hasPrefix("rejected:") {
                                        self.showOutcome(.rawPasted(cleanup))
                                    } else { self.showOutcome(.ok) }
                                }
                            case .timedOut, .held:
                                let reason = result == .timedOut ? "paste_timeout" : "focus_changed"
                                outcome = result == .timedOut ? .held("paste_timeout") : .held("focus_changed")
                                let recovery = self.inserter.heldText ?? text
                                self.rememberHeldDictation(recovery)
                                if myGeneration === self.generation { self.showOutcome(.held(reason), text: recovery) }
                            }
                            self.appendLog(entry(text.count, pasteApp, outcome), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                        })
                    })
                    if !policy.usesPaste {
                        self.clearOutcome()
                        self.appendLog(entry(text.count, AppController.frontmostBundleID(), .ok), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                    }
                case .success:
                    self.showOutcome(.held("no_stt"))
                    self.appendLog(entry(0, AppController.frontmostBundleID(), .held("no_stt")), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                case .failure(let error):
                    let reason = (error as? TranscriptionError)?.logReason ?? "unknown"
                    if reason == "rejected_no_stt" {
                        self.showOutcome(.held("no_stt"))
                        self.appendLog(entry(0, AppController.frontmostBundleID(), .held("no_stt")), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                    } else {
                        self.showOutcome(.error(reason))
                        self.appendLog(entry(0, AppController.frontmostBundleID(), .error(reason)), fallback: policy.fallbackFields, session: self.consumeFinishing(myGeneration))
                    }
                }
                if fake == nil {
                    let line = finalTimeline.line(sttMs: report.sttMs, cleanupMs: report.cleanupMs, path: report.path,
                                                  chunkFallback: report.chunkFallback,
                                                  keyState: self.keyStore.missing(for: "groq-api")?.rawValue ?? "ok") + (policy.fallbackFields.map { " fallback=\($0)" } ?? "")
                    self.lastTimelineLine = line              // v1.28 FR2 (diagnostics/tests): the last timeline line
                    AppController.note(line)
                }
            }
        }
        // 1.29.17 M6: Esc during transcription cancels this dictation's own task and provider sessions.
        finishingWork = { work.cancel(); appleSession?.cancel(); chunkedSession?.cancel(); streamingSession?.cancel(); incrementalSession?.cancel() }
    }

    /// Groq first (fastest + best measured). If Groq fails or is slower than
    /// its 1.5 s deadline, the local model runs; raw text is used if both fail.
    /// The log says which one produced the text.
    /// M2: the single network retry's request timeout (the whole retry costs at most this long).
    static let cleanupNetworkRetrySeconds: TimeInterval = 1.5

    static func cleanUp(_ raw: String, groq: TranscriptCleaner, local: TranscriptCleaner, forceLocal: Bool = false) async
        -> (text: String, label: String, model: String, stats: TranscriptCleaner.Stats?, calls: Int) {
        var calls = 0, groqReason = "error"
        if !forceLocal {
            do {
                calls += 1
                let (text, stats) = try await groq.cleanWithStats(raw)
                return (text, "ok", groq.model, stats, calls)
            } catch TranscriptionError.client(429) {
                var retryGroq = TranscriptCleaner(
                    transport: groq.transport,
                    endpoint: groq.endpoint,
                    model: TranscriptCleaner.retryModel,
                    vocabulary: groq.vocabulary,
                    includeExamples: groq.includeExamples,
                    apiKey: groq.apiKey,
                    onGroqRateLimit: groq.onGroqRateLimit
                )
                retryGroq.hintsSentence = groq.hintsSentence
                retryGroq.reloadVocabularyFromHints = groq.reloadVocabularyFromHints
                retryGroq.timeoutInterval = groq.timeoutInterval
                calls += 1
                groqReason = "client_429"
                if let (text, stats) = try? await retryGroq.cleanWithStats(raw) {
                    return (text, "cleanup_model_fallback=\(TranscriptCleaner.retryModelLogName)", TranscriptCleaner.retryModel, stats, calls)
                }
            } catch {
                groqReason = (error as? TranscriptionError)?.logReason ?? "error"
                if case .network? = error as? TranscriptionError {
                    // M2 (2026-10-17 00:43 `network_-1004`): one Groq retry, bounded to `cleanupNetworkRetrySeconds`,
                    // before the local model / raw fallback. 62.8.24: on a FRESH connection (a new session).
                    var retry = groq
                    if groq.transport is URLSessionTransport { retry.transport = URLSessionTransport(timeout: Self.cleanupNetworkRetrySeconds) }
                    retry.timeoutInterval = min(groq.timeoutInterval, Self.cleanupNetworkRetrySeconds)
                    calls += 1
                    do { let (text, stats) = try await retry.cleanWithStats(raw); return (text, "ok", groq.model, stats, calls) }
                    catch { groqReason = (error as? TranscriptionError)?.logReason ?? "error" }
                }
            }
        }
        if Task.isCancelled { return (raw, "skipped:cancelled", groq.model, nil, max(1, calls)) }
        // 62.8.24 (12-03 report): the local model only if its server answered a cheap check (cached 60 s);
        // a failed clean-up still drops standalone uh/um (`fillers_removed=`), never pastes them.
        let reachable: Bool
        if forceLocal { reachable = true }
        else if let probe = Self.localReachableOverride { reachable = await probe() }
        else { reachable = local.transport is URLSessionTransport ? await localReach.check(local.endpoint) : true }
        if !reachable {
            let plain = FillerPass.drop(raw)
            return (plain.text, "skipped:\(groqReason) fillers_removed=\(plain.removed)", groq.model, nil, max(1, calls))
        }
        let deadline = max(2.5, 0.8 + Double(raw.count) / 4 / 45)
        let localTransport: HTTPTransport = local.transport is URLSessionTransport ? URLSessionTransport(timeout: deadline) : local.transport
        var timedLocal = TranscriptCleaner(transport: localTransport, endpoint: local.endpoint,
                                           model: local.model, vocabulary: local.vocabulary, apiKey: local.apiKey)
        timedLocal.reloadVocabularyFromHints = local.reloadVocabularyFromHints
        timedLocal.hintsSentence = local.hintsSentence
        timedLocal.timeoutInterval = deadline
        do {
            let (text, stats) = try await timedLocal.cleanWithStats(raw)
            return (text, "fallback_local", local.model, stats, forceLocal ? 1 : calls + 1)
        } catch TranscriptionError.rejected(let reason) {
            let plain = FillerPass.drop(raw)   // fix pass (Codex read 4): a rejected local answer is a failed clean-up too
            return (plain.text, "rejected:\(reason) fillers_removed=\(plain.removed)", local.model, nil, forceLocal ? 1 : calls + 1)
        } catch {
            let plain = FillerPass.drop(raw)
            return (plain.text, "skipped:\((error as? TranscriptionError)?.logReason ?? "error") fillers_removed=\(plain.removed)", local.model, nil, forceLocal ? 1 : calls + 1)
        }
    }

    /// Test seam for the local server check (nil = the real cached check).
    @TaskLocal static var localReachableOverride: (@Sendable () async -> Bool)?
    private static let localReach = LocalReachability()
    private actor LocalReachability {
        private var checked: (at: Date, ok: Bool)?
        func check(_ endpoint: URL) async -> Bool {
            // A yes holds 60 s, a no only 5 s (fix pass, Fable read 3): Ollama may just be starting.
            if let checked, Date().timeIntervalSince(checked.at) < (checked.ok ? 60 : 5) { return checked.ok }
            var request = URLRequest(url: URL(string: "/api/tags", relativeTo: endpoint)?.absoluteURL ?? endpoint)
            request.timeoutInterval = 0.3
            let ok = (try? await URLSession.shared.data(for: request)) != nil   // any HTTP answer
            if !Task.isCancelled { checked = (Date(), ok) }
            return ok
        }
    }

    /// One stderr line per dictation: where the time went. Counts and ms only.
    struct Timeline {
        /// v1.11 L1: where low-speech sentences left the text: `none`, `chunk` (the v1.10 novelty
        /// rule, off by default), `opening`, `tail`, or a `+` join (counts only).
        static func droppedPosition(_ chunked: GroqChunkedTranscriber.Result) -> String {
            let positions = [(chunked.droppedLowSpeechSentences, "chunk"), (chunked.droppedOpeningSentences, "opening"),
                             (chunked.droppedTailSentences, "tail")].filter { $0.0 > 0 }.map(\.1)
            return positions.isEmpty ? "none" : positions.joined(separator: "+")
        }

        var media: String
        var warmMs: Int?
        var capture: AudioRecorder.CaptureStats
        var micFallback = false
        var btStart = "none"
        var capturedSeconds: Double
        var peakDBFS: Double
        var cleanup: TranscriptCleaner.Stats?
        var chunked: GroqChunkedTranscriber.Result?
        var cleanupMode = "single"
        var cleanupCalls = 0
        /// M2: repetition runs collapsed on the joined raw text (any STT path), added to the chunk count.
        var rawLoopCollapses = 0
        var cleanupFallbackReason: String?
        var cleanupModelFallback: String?
        var incrementalSkipped: String?
        var keepWarmPings = 0
        /// v1.19: the streaming provider's counts/reasons (nil on the Groq/Apple-only paths).
        var streaming: StreamingSTTResult?

        func line(sttMs: Int?, cleanupMs: Int?, path: String, chunkFallback: Int?, keyState: String) -> String {
            var fields = [
                "timeline:", "keys=groq:\(keyState)", "bt_start=\(btStart)",
                "mic=\"\(capture.device)\"", "warm_ms=\(warmMs.map(String.init) ?? "-")", "media=\(media)",
                "conflict=\(AppController.conflictingDictationApps())", "fmt=\(capture.startFormat)",
                capture.startupFields,
                "format_changes=\(capture.formatChanges)", "config_changes=\(capture.configChanges)",
                "bridge_ms=\(capture.bridgeMs.map(String.init) ?? "-")", "bridge_src=\(capture.bridgeSource)",
                "tap2_to_first_kept_buffer_ms=\(capture.tap2ToFirstKeptMs.map(String.init) ?? "-")",
                String(format: "captured_s=%.1f", capturedSeconds), String(format: "peak_dbfs=%.1f", peakDBFS),
                "path=\(path)", "stt_ms=\(sttMs.map(String.init) ?? "-")",
                "cleanup_first_byte_ms=\(cleanup?.firstByteMs.map(String.init) ?? "-")", "cleanup_ms=\(cleanupMs.map(String.init) ?? "-")",
                "completion_tokens=\(cleanup?.completionTokens.map(String.init) ?? "-")",
                "cleanup_mode=\(cleanupMode)", "cleanup_calls=\(cleanupCalls)", "keepwarm_pings=\(keepWarmPings)",
            ]
            // v1.28 (B1): cold-on-HFP — `bt_start=hfp … warm_ms=<n> warm=0 reason=transient`.
            if capture.transientHFP { fields.insert(contentsOf: ["warm=0", "reason=transient"], at: 5) }
            if let route = capture.btRoute { fields.append(route) }     // v1.28 FR3-D: every Bluetooth start
            if let cleanupFallbackReason { fields.append("fallback_reason=\(cleanupFallbackReason)") }
            if let cleanupModelFallback { fields.append("cleanup_model_fallback=\(cleanupModelFallback)") }
            if cleanupMode == "single", let incrementalSkipped {
                fields.append("incremental_skipped=\(incrementalSkipped)")
            }
            if let reason = capture.bridgeReason { fields.append("bridge_reason=\(reason)") }
            if capture.bridgeSwitchback > 0 { fields.append("bridge_switchback=\(capture.bridgeSwitchback)") }
            if let restart = capture.headsetRestart { fields.append("headset_restart=1 headset_restart_result=\(restart)") }
            if micFallback { fields.append("mic_fallback=builtin") }
            fields.append("stt_dropped_loop=\((chunked?.droppedLoops ?? 0) + rawLoopCollapses)")
            if let chunked {
                if chunked.scribeNoKey { fields.append("stt_lane=scribe:no_key") }
                else if chunked.scribeChunks > 0 { fields.append("stt_lane=scribe chunks_scribe=\(chunked.scribeChunks)") }
                if chunked.localChunks + chunked.localFallbacks > 0 {
                    fields.append("stt_local=\(chunked.localChunks) stt_local_fallbacks=\(chunked.localFallbacks)")
                }
                fields += ["chunks=\(chunked.chunks)", "last_chunk_ms=\(chunked.lastChunkMs)",
                           "hedges=\(chunked.hedges)", "hedge_wins=\(chunked.hedgeWins)", "rejoins=\(chunked.rejoins)",
                           "scribe_hedge_wins=\(chunked.calls.filter { $0.winningRequest == 3 }.count)",
                           "stt_dropped_low_speech_sentence=\(chunked.droppedLowSpeechSentences + chunked.droppedOpeningSentences + chunked.droppedTailSentences)",
                           "stt_dropped_low_speech_pos=\(Self.droppedPosition(chunked))",
                           "stt_dropped_artifact=\(chunked.droppedArtifacts)",
                           "stt_dropped_silent_chunk=\(chunked.droppedSilentChunks)",
                           "stt_dropped_segment_conf=\(chunked.droppedSegmentConf)",
                           "rpm_remaining=\(chunked.rateLimits?.rpmRemaining ?? "-")",
                           "rpd_remaining=\(chunked.rateLimits?.rpdRemaining ?? "-")"]
                for call in chunked.calls {
                    fields.append("chunk_\(call.index)_attempt_\(call.attempt)_ms=\(call.milliseconds)")
                }
                if let limits = chunked.rateLimits {
                    for name in GroqChunkedTranscriber.RateLimits.names where limits.headers[name] != nil {
                        fields.append("\(name)=\(limits.count(name))")
                    }
                }
            }
            if let chunkFallback { fields.append("chunk_fallback=\(chunkFallback)") }
            if let streaming { fields.append(streaming.fields) }
            return fields.joined(separator: " ")
        }
    }

    /// What happened between the finish tap and the paste, for the log.
    struct PipelineReport {
        var cleanupModel: String?
        var path = "apple"
        var sttMs: Int?
        var cleanupMs: Int?
        var cleanup: String?
        var cleanupMode = "single"
        var text: String?
        var chunks: Int?
        var lastChunkMs: Int?
        var chunkFallback: Int?
    }

    private func cancelAll() {
        inserter.cancelTyping()
        micStarting = false
        let owned = takeSessionForOutcome()      // before the generation that owns it is replaced
        generation = CaptureEpoch()
        statusItem?.setRecording(false)
        let duration = Date().timeIntervalSince(recordingStarted ?? Date())
        dropTranscriber()   // fix pass (M8-b): closed before stop() flushes the queued chunks
        capture.end(.cancel) // discard: nothing is kept
        finishingWork?(); finishingWork = nil
        let mediaEvents = resumeMedia()
        if mediaEvents != "-" { AppController.note("cancel media=\(mediaEvents)") }
        apple?.cancel()
        apple = nil
        pill.hide()
        traceFocus("pill hidden, cancelled")
        appendLog(DictationLogEntry(time: Date(), durationSeconds: duration, audioBytes: 0, latencyMs: 0, chars: 0,
                                    frontmostBundleID: AppController.frontmostBundleID(), outcome: .cancel),
                  fallback: sessionPolicy.fallbackFields, session: owned)
    }

    private func fail(reason: String, duration: TimeInterval, bytes: Int, latencyMs: Int, session: SessionEnd?? = nil) {
        let owned = session ?? takeSessionForOutcome()
        generation = CaptureEpoch()
        micStarting = false
        machine = DictationStateMachine()
        dropTranscriber()
        capture.end(.fail)
        apple?.cancel()
        apple = nil
        let mediaEvents = resumeMedia()
        if mediaEvents != "-" { Self.note("fail media=\(mediaEvents)") }
        statusItem?.setRecording(false)
        showOutcome(.error(reason))
        appendLog(DictationLogEntry(time: Date(), durationSeconds: duration, audioBytes: bytes, latencyMs: latencyMs,
                                    chars: 0, frontmostBundleID: AppController.frontmostBundleID(), outcome: .error(reason)),
                  fallback: sessionPolicy.fallbackFields, session: owned)
    }

    private func log(duration: TimeInterval, bytes: Int, latencyMs: Int, chars: Int, app: String, outcome: DictationOutcome) {
        appendLog(DictationLogEntry(
            time: Date(), durationSeconds: duration, audioBytes: bytes, latencyMs: latencyMs,
            chars: chars, frontmostBundleID: app, outcome: outcome
        ), fallback: sessionPolicy.fallbackFields)
    }

    func appendLog(_ entry: DictationLogEntry, fallback: String?) {
        appendLog(entry, fallback: fallback, session: takeSessionForOutcome())
    }

    /// Writes the outcome and closes exactly the session that produced it.
    func appendLog(_ entry: DictationLogEntry, fallback: String?, session: SessionEnd?) {
        if let session {
            noteSessionEnd(id: session.id, stats: session.stats ?? recorder.stats, outcome: entry.outcome.label, entry: entry)
        }
        Self.note("summary: " + entry.formatted())
        guard let fallback else { DictationLog.append(entry, to: paths.logURL); return }
        // DictateCore's line is unchanged; quota adds only its agreed label.
        do {
            try FileManager.default.createDirectory(at: paths.logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: paths.logURL.path) {
                guard FileManager.default.createFile(atPath: paths.logURL.path, contents: nil) else { return }
            }
            let handle = try FileHandle(forWritingTo: paths.logURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((entry.formatted() + " fallback=\(fallback)\n").utf8))
        } catch { /* Same best-effort diagnostic behavior as DictationLog. */ }
    }

    /// `session=<id> event=end outcome=… duration_ms=… bytes=… chars=…` + the capture's
    /// `CaptureStats.sessionEndFields` (kind=… recording_ms=… … carrier=… headset_carried_ms=… io_ops=…
    /// io_held=…; counts only). A host writing its own session line appends the same fields.
    private func noteSessionEnd(id: String, stats: AudioRecorder.CaptureStats, outcome: String, entry: DictationLogEntry?) {
        // v1.27 FR1-F: the session's trace is closed with its end line (a later write is ignored).
        if let trace = transcriptTraces.removeValue(forKey: id) {
            trace.close()
            if transcriptTrace === trace { transcriptTrace = nil }
        }
        var line = "session=\(id) event=end outcome=\(outcome)"
        if let entry {
            line += " duration_ms=\(Int((entry.durationSeconds * 1000).rounded())) bytes=\(entry.audioBytes) chars=\(entry.chars)"
        }
        sessionNote(line + " " + stats.sessionEndFields + (rig.map { " rig=1 rig_row=\($0.row ?? "none")" } ?? ""))
    }

    private func traceFocus(_ event: String) {
        guard trace else { return }
        AppController.note("\(event) frontmost=\(AppController.frontmostBundleID()) onScreen=\(pill.isOnScreen) frame=\(NSStringFromRect(pill.frame))")
    }

    /// Another dictation app listening for the same ⌥⌥ pastes its own text
    /// alongside ours (seen 01:0x: Wispr Flow reopened → raw + cleaned pasted).
    static func conflictingDictationApps() -> String {
        let ids = NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)
        let hits = ids.filter { $0.hasPrefix("com.electron.wispr") }
        return hits.isEmpty ? "none" : "wispr_running"
    }

    private static func frontmostBundleID() -> String {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
    }

    private func currentTarget() -> InsertionTarget? {
        if let dependencies { return dependencies.frontmostTarget() }
        return Self.frontmostTarget()
    }

    private var focusDestinationReader: () -> FocusDestination? {
        guard let dependencies else { return AXFocus.destination }
        return dependencies.focusDestination ?? { nil }
    }

    private static func frontmostTarget() -> InsertionTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return InsertionTarget(pid: app.processIdentifier, bundleID: app.bundleIdentifier ?? "")
    }

    private func rememberHeldDictation(_ text: String) {
        lastDictationTimer?.invalidate()
        lastDictation = text
        statusItem?.setLastDictationAvailable(true)
        let timer = Timer(timeInterval: 10 * 60, repeats: false) { [weak self] _ in
            self?.lastDictation = nil
            self?.statusItem?.setLastDictationAvailable(false)
            self?.lastDictationTimer = nil
        }
        lastDictationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Diagnostics go to stderr (the LaunchAgent routes it to dictate.stderr.log),
    /// never to dictate.log, and never contain transcript text or the key.
    private static let noteLock = NSLock()
    nonisolated(unsafe) private static var noteSink: (@Sendable (String) -> Void)?
    /// A host's diagnostics sink (the process stderr is the host's, not dictate.stderr.log).
    static func setNoteSink(_ sink: (@Sendable (String) -> Void)?) { noteLock.withLock { noteSink = sink } }

    static func note(_ message: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[\(formatter.string(from: Date()))] dictate: \(message)"
        FileHandle.standardError.write(Data((line + "\n").utf8))
        noteLock.withLock { noteSink }?(line)
    }
}

/// v1.12.1 (L7): a host's read-only copy of the PCM the transcribers receive. Each chunk is handed to a
/// private serial utility queue as it is appended to the transcribers — same chunks, same order — so a
/// slow host closure never blocks capture. Nothing is stored; no handler, no work.
final class PCMTapRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "dictate.pcm-tap", qos: .utility)
    private var handler: (([Int16]) -> Void)?

    func set(_ handler: (([Int16]) -> Void)?) { lock.withLock { self.handler = handler } }

    func send(_ pcm: [Int16]) {
        guard let handler = lock.withLock({ handler }) else { return }
        queue.async { handler(pcm) }
    }

    /// Tests: returns once every chunk sent so far has reached the handler.
    func drain() { queue.sync {} }

    /// 1.29.12: the display-only per-IO-buffer copy (`DictationEngine.onDisplayPCMTap`), on the recorder's display queue.
    private var displayHandler: (([Int16]) -> Void)?
    func setDisplay(_ handler: (([Int16]) -> Void)?) { lock.withLock { displayHandler = handler } }
    func sendDisplay(_ pcm: [Int16]) { lock.withLock { displayHandler }?(pcm) }
}
