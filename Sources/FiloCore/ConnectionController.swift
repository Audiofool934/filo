import Foundation
import CoreAudio

protocol PlaybackReading: AnyObject {
    var onState: ((PlayerState) -> Void)? { get set }
    var isRunning: Bool { get }
    func start(source: MusicSource, executable: URL) throws
    func request()
    func stop()
}
extension PlayerReader: PlaybackReading {}

protocol DecoderObserving: AnyObject {
    var onFormat: ((SourceFormat) -> Void)? { get set }
    var onError: ((String) -> Void)? { get set }
    func start() throws
    func stop()
}
extension DecoderMonitor: DecoderObserving {}

public enum ConnectionMode: String, CaseIterable, Identifiable, Codable {
    case format, relay, exclusive
    public var id: String { rawValue }
    public var name: String {
        switch self {
        case .format: return "Format matching"
        case .relay: return "Direct relay"
        case .exclusive: return "Exclusive preview"
        }
    }
}

/// Metadata arrival must not discard opening frames from an already armed fixed-rate path.
enum ExclusivePlaybackPolicy {
    static func hasExplicitRate(_ format: SourceFormat?) -> Bool {
        format?.evidence == .manual || format?.evidence == .spotifyPolicy
    }
    static func canArm(format: SourceFormat?, state: PlayerState, processesAvailable: Bool) -> Bool {
        guard format != nil, state.error == nil, processesAvailable else { return false }
        return hasExplicitRate(format) || (state.playing && state.trackID?.isEmpty == false)
    }
    static func requiresRearm(previous: PlayerState, current: PlayerState, format: SourceFormat?) -> Bool {
        if current.error != nil { return true }
        if hasExplicitRate(format) { return previous.playing && !current.playing }
        return previous.trackID != current.trackID || previous.playing != current.playing
    }
}

/// Why a connection that is still switched on is paused.
public enum WaitReason: Equatable { case output, sleep }

public struct ConnectionSnapshot: Equatable {
    public var devices: [OutputDevice] = []
    public var connected = false
    public var busy = false
    public var waiting: WaitReason?
    /// The output rate when the player was opened, as far as filo knows.
    public var playerOpenRate: Double?
    public var title = "Ready when you are"
    public var detail = "Choose your music app and output, then connect."
    public var sourceFormat: SourceFormat?
    public var output: OutputDevice?
    public var virtualSource: OutputDevice?
    public var player = PlayerState()
    public var metrics: TransportMetrics?
    public var exclusiveMetrics: ExclusiveRelayMetrics?
    public var exclusiveOutputFormat: PCMFormat?
    public var exclusivePhysicalFormat: PCMFormat?
    public var clockPitch: Float?
    public var processingSummary: String?
    public var unverifiedControls: [String] = []
    public var segmentNote: String?
    public var tapFormat: PCMFormat?
    public var relayRunning = false
    public var needsAttention = false
    public var detectionError: String?
    public var unsupportedRate: Double?
    public var depthLimited = false
    public var error: String?
    public init() {}
}

/// One serial queue owns all hardware changes and source events.
public final class ConnectionController {
    public let queue = DispatchQueue(label: "filo.connection", qos: .userInitiated)
    private let access: DeviceAccess
    private let lease: DeviceLease
    private let processList: () throws -> [AudioProcess]
    private let recoverExclusive: () -> [String]
    private let audio = AudioSession()
    private let exclusive = ExclusiveRelaySession()
    private var monitor: DecoderObserving!
    private var reader: PlaybackReading!
    private var timer: DispatchSourceTimer?
    private var clockTimer: DispatchSourceTimer?
    private let automaticallyPoll: Bool
    private var hardwareMonitor: HardwareMonitor?
    private var lastHardwareRead = Date.distantPast
    private var lastPublished: ConnectionSnapshot?
    private var source: MusicSource = .appleMusic
    private var mode: ConnectionMode = .format
    private var selectedUID: String?
    private var manualRate: Double?
    private var policy = FormatPolicy()
    private var snapshot = ConnectionSnapshot()
    private var lastProcesses: [UInt32] = []
    private var relayStarted = Date.distantPast
    private var lastCallbackCount: UInt64 = 0
    private var lastCallbackProgress = Date.distantPast
    private var lastRate: Double?
    private var lastClockPublish: TimeInterval = 0
    /// What the user switched on. It outlives sleep and unplugging, and ends when the user or another app takes over.
    private struct Intent {
        let source: MusicSource, outputUID: String, outputName: String
        let mode: ConnectionMode, manualRate: Double?, executable: URL
    }
    private struct Waiting {
        let intent: Intent
        var since: Date
        /// The output macOS fell back to. A different choice made meanwhile is the user's.
        var fallbackUID: String?
        /// At launch there is no earlier output to compare with.
        var fromLaunch = false
        var attempts = 0
    }
    private var intent: Intent?
    private var waiting: Waiting?
    private var stopped: (intent: Intent, at: Date)?
    private var resumedAt: [Date] = []
    private var resumeScheduled = false
    private var asleep = false
    private var reconnects = true
    private var connection = 0
    private var readerRetries = 0
    private var monitorRetries = 0
    private var openRates: [MusicSource: Double] = [:]
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private let clock: () -> Date
    public var onSnapshot: ((ConnectionSnapshot) -> Void)?

    public static func isExclusiveSourceDevice(_ device: OutputDevice) -> Bool {
        device.uid.hasPrefix("BlackHole") && device.name == "BlackHole 2ch"
        && device.formats.count == 1 && device.formats[0].channels == 2
    }

    public convenience init() {
        self.init(access: SystemDeviceAccess(), journalURL: DeviceLease.defaultJournalURL,
                  monitorFactory: { DecoderMonitor(queue: $0) }, readerFactory: { PlayerReader(queue: $0) },
                  processList: HAL.processes, recoverExclusive: { ExclusiveRecoveryJournal.recoverOrphaned() },
                  automaticallyPoll: true)
    }
    /// Dependency injection keeps controller transition tests away from the user's audio devices and players.
    init(access: DeviceAccess, journalURL: URL? = nil,
         monitorFactory: (DispatchQueue) -> DecoderObserving,
         readerFactory: (DispatchQueue) -> PlaybackReading,
         processList: @escaping () throws -> [AudioProcess] = { [] },
         recoverExclusive: @escaping () -> [String] = { [] }, automaticallyPoll: Bool = false,
         schedule: ((TimeInterval, @escaping () -> Void) -> Void)? = nil, clock: @escaping () -> Date = Date.init) {
        self.access = access
        self.clock = clock
        let queue = queue
        self.schedule = schedule ?? { delay, work in queue.asyncAfter(deadline: .now() + delay, execute: work) }
        self.automaticallyPoll = automaticallyPoll
        self.lease = DeviceLease(access: access, journalURL: journalURL)
        self.processList = processList
        self.recoverExclusive = recoverExclusive
        monitor = monitorFactory(queue)
        reader = readerFactory(queue)
        monitor.onFormat = { [weak self] format in self?.received(format) }
        monitor.onError = { [weak self] error in
            guard let self, self.snapshot.connected else { return }
            self.snapshot.detectionError = error
            self.policy.reset()
            self.retryDetection()
            if self.snapshot.sourceFormat?.evidence.isDecoder == true {
                self.snapshot.sourceFormat = nil
                if self.mode == .exclusive {
                    do { try self.stopSegment("Source-format detection stopped. Reconnect to resume automatic detection.") }
                    catch { self.fail(error.localizedDescription); return }
                }
            }
            self.updateStatus(); self.publish()
        }
        reader.onState = { [weak self] state in self?.received(state) }
        queue.async { [weak self] in
            guard let self else { return }
            if automaticallyPoll, access is SystemDeviceAccess {
                self.hardwareMonitor = HardwareMonitor(queue: self.queue) { [weak self] in
                    self?.poll(requestPlayback: false)
                }
            }
            self.recoverOrphaned()
            self.poll(requestPlayback: false)
        }
    }
    private func publish() {
        // Observation timestamps are evidence for policy, not changes to the visible UI.
        var visible = snapshot
        visible.player.primaryObservedAt = nil
        visible.player.position = nil
        visible.player.processing?.observedAt = nil
        visible.player.processing?.trackObservedAt = nil
        visible.sourceFormat?.observedAt = .distantPast
        guard visible != lastPublished else { return }
        lastPublished = visible
        let value = snapshot
        DispatchQueue.main.async { [weak self] in self?.onSnapshot?(value) }
    }
    private func startPolling() {
        guard automaticallyPoll, timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: mode == .format ? 2 : 1, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // Device callbacks are immediate; this slow refresh also covers drivers that miss notifications.
            self.poll(refreshHardware: Date().timeIntervalSince(self.lastHardwareRead) >= 10)
        }
        self.timer = timer; timer.resume()
    }
    private func updateClockTimer() {
        guard automaticallyPoll, snapshot.connected, mode == .exclusive, exclusive.running else {
            clockTimer?.cancel(); clockTimer = nil; return
        }
        guard clockTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.clockTick() }
        clockTimer = timer; timer.resume()
    }
    private func recoverOrphaned() {
        // A route must not return to a DAC whose non-mixable format is still leased.
        var errors = recoverExclusive()
        if errors.isEmpty {
            lease.setAsideMissingOutput()
            errors += lease.recoverOrphaned()
            if errors.isEmpty { errors += lease.recoverReturnedOutputs() }
        }
        snapshot.error = errors.isEmpty ? nil : errors.joined(separator: " ")
        if !errors.isEmpty { snapshot.title = "Recovery needed" }
    }
    public func connect(source: MusicSource, outputUID: String, mode: ConnectionMode, manualRate: Double?, executable: URL) {
        queue.async {
            self.waiting = nil; self.stopped = nil; self.resumedAt = []
            let name = self.snapshot.devices.first { $0.uid == outputUID }?.name ?? "your output"
            self.open(Intent(source: source, outputUID: outputUID, outputName: name, mode: mode,
                             manualRate: manualRate, executable: executable))
        }
    }
    /// Continues a connection from an earlier launch. The output may still be starting, asleep, or unplugged.
    public func resume(source: MusicSource, outputUID: String, outputName: String, manualRate: Double?, executable: URL) {
        queue.async {
            guard !self.snapshot.connected, self.waiting == nil, self.snapshot.error == nil else { return }
            self.beginWaiting(Waiting(intent: Intent(source: source, outputUID: outputUID, outputName: outputName, mode: .format,
                                                     manualRate: manualRate, executable: executable), since: self.clock(), fromLaunch: true), reason: .output)
            self.poll(requestPlayback: false)
        }
    }
    /// Only Format matching reconnects by itself. The experimental paths take over audio and stay deliberate.
    public func setReconnects(_ value: Bool) {
        queue.async {
            self.reconnects = value
            if !value, self.waiting != nil { self.stopWaiting(); self.publish() }
        }
    }
    private func open(_ intent: Intent) {
        stopConnection()
        snapshot.waiting = nil
        if snapshot.error != nil { snapshot.title = "Recovery needed"; publish(); return }
        recoverOrphaned()
        if snapshot.error != nil { publish(); return }
        self.intent = intent
        source = intent.source; selectedUID = intent.outputUID; mode = intent.mode; manualRate = intent.manualRate
        snapshot.busy = true; snapshot.error = nil; snapshot.title = "Connecting"; publish()
        do {
            let devices = try access.devices()
            guard let output = devices.first(where: { $0.uid == intent.outputUID }) else { throw AudioFailure("Connect your output device and try again.") }
            guard output.formats.count == 1, output.formats[0].channels == 2 else {
                throw AudioFailure("filo currently supports outputs with one stereo stream.")
            }
            let route: OutputDevice
            if mode == .exclusive {
                guard let virtual = devices.first(where: Self.isExclusiveSourceDevice) else {
                    throw AudioFailure("Exclusive preview needs BlackHole 2ch installed. Choose Format matching or install BlackHole, then reconnect.")
                }
                guard virtual.uid != output.uid else { throw AudioFailure("Choose your physical DAC as the output. BlackHole is the separate source route.") }
                route = virtual
                snapshot.virtualSource = virtual
                snapshot.segmentNote = "A new relay segment begins when the source is ready. Capture of the first source sample and the DAC input remain unverified."
            } else { route = output }
            // Music may already have been open, so the rate before filo changes anything is the best estimate.
            if openRates[source] == nil { openRates[source] = devices.first(where: \.isDefault)?.rate }
            snapshot.playerOpenRate = openRates[source]
            // Exclusive mode leases the virtual source route. The session separately owns the DAC.
            try lease.begin(output: route)
            snapshot.connected = true; snapshot.output = output
            startPolling()
            policy.reset(); lastRate = route.rate
            if source == .appleMusic && manualRate == nil {
                do { try monitor.start() }
                catch { snapshot.detectionError = error.localizedDescription; retryDetection() }
            }
            try reader.start(source: source, executable: intent.executable)
            if let manualRate { try apply(SourceFormat(rate: manualRate, evidence: .manual)) }
            else if source == .spotify { try apply(SourceFormat(rate: 44100, evidence: .spotifyPolicy)) }
            snapshot.busy = false
            snapshot.title = "Waiting for music"; snapshot.detail = "Play a track in \(source.name)."
            poll()
        } catch { fail(error.localizedDescription) }
    }

    // MARK: Staying connected

    private var name: String { waiting?.intent.outputName ?? intent?.outputName ?? "your output" }
    private func beginWaiting(_ value: Waiting, reason: WaitReason) {
        guard lease.setAsideMissingOutput() else { publish(); return }
        waiting = value; intent = nil
        snapshot.waiting = reason; snapshot.error = nil; snapshot.busy = false
        snapshot.title = "Waiting for \(value.intent.outputName)"
        snapshot.detail = reason == .sleep ? "Paused for sleep. filo reconnects when your Mac wakes."
            : "\(value.intent.outputName) is not connected. filo reconnects when it returns."
        publish()
    }
    private func stopWaiting(_ detail: String? = nil) {
        waiting = nil; snapshot.waiting = nil
        snapshot.title = "Ready when you are"
        snapshot.detail = detail ?? "Choose your music app and output, then connect."
    }
    private func outputDisappeared() {
        guard reconnects, mode == .format, let intent else {
            fail("The output was disconnected. Reconnect the device, then connect filo again."); return
        }
        // Some DACs leave the bus while they change rate. Do not chase one that never settles.
        let now = clock()
        resumedAt.removeAll { now.timeIntervalSince($0) > 60 }
        guard resumedAt.count < 4 else {
            fail("\(intent.outputName) keeps disconnecting. Check its cable and power, then turn filo on again."); return
        }
        stopConnection()
        beginWaiting(Waiting(intent: intent, since: now, fallbackUID: defaultUID), reason: .output)
    }
    private var defaultUID: String? { (try? access.devices())?.first(where: \.isDefault)?.uid }
    /// Runs on every hardware change while disconnected.
    private func idle() {
        let present = Set(snapshot.devices.map(\.uid))
        if waiting == nil, !lease.waitingUIDs.isDisjoint(with: present) {
            let (title, error) = (snapshot.title, snapshot.error)
            recoverOrphaned()
            if snapshot.error == nil, error != nil { snapshot.title = title; snapshot.error = error }
        }
        // macOS can move the default output just before an unplugged device disappears.
        if let last = stopped, reconnects, last.intent.mode == .format, !present.contains(last.intent.outputUID) {
            stopped = nil
            if clock().timeIntervalSince(last.at) < 3 {
                beginWaiting(Waiting(intent: last.intent, since: clock(), fallbackUID: defaultUID), reason: .output)
            }
        }
        guard var waiting, !asleep else { return }
        let target = waiting.intent.outputUID
        if !waiting.fromLaunch, let current = snapshot.devices.first(where: \.isDefault)?.uid,
           current != target, current != waiting.fallbackUID {
            if let fallback = waiting.fallbackUID, present.contains(fallback), clock().timeIntervalSince(waiting.since) > 3 {
                stopWaiting("You chose another output, so filo stayed off."); return
            }
            waiting.fallbackUID = current; self.waiting = waiting
        }
        guard let output = snapshot.devices.first(where: { $0.uid == target }), output.formats.count == 1,
              output.formats[0].channels == 2, !resumeScheduled else { return }
        resumeScheduled = true
        // A returning device announces itself before all of its properties are ready.
        schedule(waiting.attempts == 0 ? 1 : 3) { [weak self] in
            guard let self else { return }
            self.resumeScheduled = false
            guard var waiting = self.waiting, waiting.intent.outputUID == target, !self.asleep,
                  (try? self.access.devices())?.contains(where: { $0.uid == target }) == true else { return }
            self.waiting = nil
            self.open(waiting.intent)
            if self.snapshot.connected { self.resumedAt.append(self.clock()); return }
            waiting.attempts += 1
            guard waiting.attempts < 3 else { return }
            self.stopped = nil
            self.beginWaiting(waiting, reason: .output)
            self.poll(requestPlayback: false)
        }
    }
    private func retryReader() {
        let id = connection
        readerRetries += 1
        schedule(readerRetries == 1 ? 5 : 30) { [weak self] in
            guard let self, self.snapshot.connected, self.connection == id, !self.reader.isRunning, let intent = self.intent else { return }
            do { try self.reader.start(source: intent.source, executable: intent.executable) } catch { self.retryReader() }
        }
    }
    private func retryDetection() {
        guard monitorRetries < 5 else { return }
        let id = connection
        monitorRetries += 1
        schedule(monitorRetries == 1 ? 10 : 60) { [weak self] in
            guard let self, self.snapshot.connected, self.connection == id, self.snapshot.detectionError != nil else { return }
            do { try self.monitor.start(); self.snapshot.detectionError = nil; self.updateStatus(); self.publish() }
            catch { self.retryDetection() }
        }
    }
    /// Music is reported to keep converting local files to the rate the output had when Music opened.
    public func playerOpened(_ source: MusicSource) {
        queue.async {
            self.openRates[source] = (try? self.access.devices())?.first(where: \.isDefault)?.rate
            guard self.snapshot.connected, self.source == source else { return }
            self.snapshot.playerOpenRate = self.openRates[source]; self.publish()
        }
    }
    public func playerQuit(_ source: MusicSource) { queue.async { self.openRates[source] = nil } }

    public func disconnect() {
        queue.async {
            if self.waiting != nil { self.stopWaiting(); self.publish(); return }
            self.snapshot.busy = true; self.snapshot.title = "Disconnecting"; self.publish()
            self.stopConnection(); self.poll(requestPlayback: false)
        }
    }
    public func sourceDidChange() { queue.async { if self.snapshot.connected { self.reader.request() } } }
    public func refreshDevices() { queue.async { self.poll(requestPlayback: false) } }
    /// Synchronous, so the output is restored before the Mac sleeps.
    public func sleep() {
        queue.sync {
            asleep = true
            guard snapshot.connected else { return }
            let intent = mode == .format && reconnects ? intent : nil
            stopConnection()
            guard snapshot.error == nil else { publish(); return }
            if let intent { beginWaiting(Waiting(intent: intent, since: clock(), fallbackUID: defaultUID), reason: .sleep) }
            else { snapshot.detail = "Disconnected for sleep. Reconnect when you are ready."; publish() }
        }
    }
    public func wake() {
        queue.async {
            self.asleep = false; self.waiting?.since = self.clock()
            self.poll(requestPlayback: false)
        }
    }
    public func shutdown() {
        queue.sync {
            hardwareMonitor?.stop(); hardwareMonitor = nil
            stopConnection()
        }
    }
    private func stopAudio() -> [String] {
        // Release the physical output and virtual clock before restoring the route/rate lease.
        exclusive.stop(); audio.stop()
        clockTimer?.cancel(); clockTimer = nil
        snapshot.relayRunning = false; lastProcesses = []
        snapshot.tapFormat = nil; snapshot.exclusiveOutputFormat = nil; snapshot.exclusivePhysicalFormat = nil
        snapshot.clockPitch = nil
        return exclusive.cleanupErrors
    }
    private func stopSegment(_ reason: String) throws {
        // Freeze both callbacks before deciding whether an intentional rearm is safe.
        // A fault immediately before metadata arrival must not disappear with the old bridge.
        let finalMetrics = exclusive.running ? exclusive.finishMetrics() : snapshot.exclusiveMetrics
        let errors = stopAudio()
        snapshot.metrics = nil; snapshot.exclusiveMetrics = finalMetrics
        snapshot.segmentNote = reason
        guard errors.isEmpty else { throw AudioFailure(errors.joined(separator: " ")) }
        if let fault = finalMetrics?.fault, fault != 0 {
            throw AudioFailure(ExclusiveRelaySession.failureDescription(fault))
        }
        snapshot.exclusiveMetrics = nil
    }
    private func stopConnection() {
        timer?.cancel(); timer = nil
        var restorationErrors = stopAudio()
        monitor.stop(); reader.stop()
        if restorationErrors.isEmpty { restorationErrors += lease.restore() }
        intent = nil; connection += 1; readerRetries = 0; monitorRetries = 0
        snapshot.connected = false; snapshot.busy = false; snapshot.playerOpenRate = nil
        snapshot.sourceFormat = nil; snapshot.metrics = nil; snapshot.exclusiveMetrics = nil
        snapshot.virtualSource = nil; snapshot.player = PlayerState()
        snapshot.processingSummary = nil; snapshot.unverifiedControls = []; snapshot.segmentNote = nil
        snapshot.detectionError = nil; snapshot.needsAttention = false; snapshot.unsupportedRate = nil
        snapshot.depthLimited = false
        snapshot.title = "Ready when you are"; snapshot.detail = "Choose your music app and output, then connect."
        snapshot.error = restorationErrors.isEmpty ? nil : restorationErrors.joined(separator: " ")
        if !restorationErrors.isEmpty { snapshot.title = "Recovery needed" }
        policy.reset(); lastRate = nil; lastCallbackCount = 0
    }
    private func fail(_ message: String) {
        if let intent { stopped = (intent, clock()) }
        let lastExclusiveMetrics = exclusive.running ? exclusive.metrics : snapshot.exclusiveMetrics
        let processingSummary = snapshot.processingSummary, segmentNote = snapshot.segmentNote
        let unverifiedControls = snapshot.unverifiedControls
        stopConnection()
        let restoration = snapshot.error
        snapshot.error = message + (restoration.map { " Restoration: \($0)" } ?? "")
        snapshot.title = "Connection stopped"; snapshot.detail = "Resolve the issue below, then reconnect."
        snapshot.exclusiveMetrics = lastExclusiveMetrics
        snapshot.processingSummary = processingSummary; snapshot.unverifiedControls = unverifiedControls
        snapshot.segmentNote = segmentNote
        publish()
    }
    private func received(_ state: PlayerState) {
        guard snapshot.connected else { return }
        let previous = snapshot.player
        snapshot.player = state
        if state.error == nil { readerRetries = 0 } else if !reader.isRunning { retryReader() }
        do {
            if mode == .exclusive {
                let assessment = SourceProcessingAssessment(state: state, source: source)
                snapshot.processingSummary = assessment.summary
                snapshot.unverifiedControls = assessment.unverifiedControls
                if exclusive.running, ExclusivePlaybackPolicy.requiresRearm(previous: previous, current: state, format: snapshot.sourceFormat) {
                    let note: String
                    if state.error != nil { note = "Playback information was lost. This segment ended without verified track continuity." }
                    else if !state.playing { note = "Playback paused. The relay was rearmed for a new segment; continuity across the pause is unverified." }
                    else { note = "A new playback segment started. Track boundaries and source processing are unverified." }
                    try stopSegment(note)
                }
                if let reason = assessment.blockingReason { fail(reason); return }
            }
            if let error = state.error {
                if source == .appleMusic, manualRate == nil {
                    policy.trackChanged(id: nil, playing: false); snapshot.sourceFormat = nil
                }
                snapshot.title = "Playback access needed"; snapshot.detail = error; publish(); return
            }
            policy.trackChanged(id: state.trackID, playing: state.playing, now: clock(), observedAt: state.primaryObservedAt,
                                position: state.position, duration: state.duration)
            if source == .appleMusic, manualRate == nil {
                if let rate = state.localRate, state.playing {
                    let format = SourceFormat(rate: rate, bits: state.localBits, evidence: .localFile)
                    policy.useLocal(format); try apply(format)
                } else if let detected = policy.current, !detected.evidence.isDecoder || snapshot.detectionError == nil {
                    try apply(detected)
                } else {
                    snapshot.sourceFormat = nil
                }
            }
            poll(requestPlayback: false, refreshHardware: false)
        } catch { fail(error.localizedDescription) }
    }
    private func received(_ format: SourceFormat) {
        guard snapshot.connected, source == .appleMusic, manualRate == nil, snapshot.detectionError == nil else { return }
        // During a local file, a diagnostic can still describe the next track.
        guard snapshot.player.localRate == nil else { _ = policy.observe(format, now: clock()); return }
        guard let accepted = policy.observe(format, now: clock()) else {
            if policy.current == nil {
                snapshot.sourceFormat = nil
                if mode == .exclusive {
                    do { try stopSegment("Source-format evidence became ambiguous. No track boundary is verified.") }
                    catch { fail(error.localizedDescription); return }
                }
            }
            updateStatus(); publish(); return
        }
        do { try apply(accepted); poll(requestPlayback: false) } catch { fail(error.localizedDescription) }
    }
    private func apply(_ format: SourceFormat) throws {
        guard snapshot.connected, let routeUID = lease.outputUID else { return }
        guard let route = try access.devices().first(where: { $0.uid == routeUID }) else { throw AudioFailure("The source route was disconnected.") }
        let changingRate = abs(route.rate - format.rate) > 0.01
        let changingDepth = snapshot.sourceFormat?.bits != format.bits
        if mode == .exclusive {
            guard snapshot.output?.supportedRates.contains(format.rate) == true, route.supportedRates.contains(format.rate) else {
                throw AudioFailure("The selected source rate is not supported by both BlackHole and your DAC.")
            }
            if let bits = format.bits, bits > 24 {
                throw AudioFailure("This source exceeds 24-bit precision. A Float32 process tap cannot verify all of its original sample values.")
            }
            if (changingRate || changingDepth), exclusive.running {
                try stopSegment("The source format changed. The relay was rearmed; the transition and opening samples are unverified.")
            }
        }
        if changingRate {
            snapshot.title = "Matching output"; snapshot.busy = true; publish()
            if mode != .exclusive { _ = stopAudio() }
        }
        // Even a no-op match must validate route/rate ownership before reporting success.
        do {
            if mode == .format { try lease.apply(rate: format.rate, sourceBits: format.bits) }
            else { try lease.apply(rate: format.rate) }
        }
        catch let error as UnsupportedSampleRate where mode == .format {
            // Use the device's actual rate ranges, not the menu's conventional-rate shortlist.
            // Ordinary playback continues unchanged; a later supported track can resume matching.
            snapshot.sourceFormat = format; snapshot.unsupportedRate = error.rate; snapshot.busy = false
            return
        }
        lastRate = format.rate
        snapshot.unsupportedRate = nil
        snapshot.sourceFormat = format; snapshot.busy = false
        // Physical-format writes may not produce a new device event on every driver.
        snapshot.devices = try access.devices()
        snapshot.output = snapshot.devices.first { $0.uid == selectedUID }
        lastHardwareRead = Date()
    }
    private func refreshExclusiveSnapshot() {
        snapshot.exclusiveMetrics = exclusive.metrics
        snapshot.tapFormat = exclusive.inputFormat
        snapshot.exclusiveOutputFormat = exclusive.outputFormat
        snapshot.exclusivePhysicalFormat = exclusive.physicalFormat
        snapshot.clockPitch = exclusive.clockPitch
        snapshot.relayRunning = exclusive.running
        updateClockTimer()
    }
    private func clockTick() {
        guard snapshot.connected, mode == .exclusive, exclusive.running else { return }
        do {
            let assessment = SourceProcessingAssessment(state: snapshot.player, source: source)
            snapshot.processingSummary = assessment.summary
            snapshot.unverifiedControls = assessment.unverifiedControls
            if let reason = assessment.blockingReason { fail(reason); return }
            try exclusive.tick()
            refreshExclusiveSnapshot()
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastClockPublish >= 0.5 {
                lastClockPublish = now; updateStatus(); publish()
            }
        } catch { fail(error.localizedDescription) }
    }
    func poll(requestPlayback: Bool = true, refreshHardware: Bool = true) {
        do {
            if refreshHardware {
                snapshot.devices = try access.devices()
                lastHardwareRead = Date()
                hardwareMonitor?.watch(snapshot.devices)
            }
            guard snapshot.connected else { idle(); publish(); return }
            guard let output = snapshot.devices.first(where: { $0.uid == selectedUID }) else { outputDisappeared(); return }
            snapshot.output = output
            guard let route = snapshot.devices.first(where: { $0.uid == lease.outputUID }) else {
                fail("The music source route was disconnected. Reconnect filo after the device returns."); return
            }
            if mode == .exclusive { snapshot.virtualSource = route }
            try lease.validateRepresentation(route)
            guard route.isDefault else { fail("The system output changed outside filo. Your new selection has been preserved."); return }
            if let lastRate, abs(route.rate - lastRate) > 0.01 {
                fail("The source route's rate changed outside filo. Your new rate has been preserved."); return
            }
            if requestPlayback { reader.request() }
            // Muting a tapped process can change its audible-output flag.
            let processes = mode == .format ? [] : try processList()
                .filter { $0.bundleID == source.bundleID && kill($0.pid, 0) == 0 }.map(\.id).sorted()
            if mode == .exclusive {
                let assessment = SourceProcessingAssessment(state: snapshot.player, source: source)
                snapshot.processingSummary = assessment.summary
                snapshot.unverifiedControls = assessment.unverifiedControls
                if let reason = assessment.blockingReason { fail(reason); return }
                let ready = ExclusivePlaybackPolicy.canArm(format: snapshot.sourceFormat, state: snapshot.player,
                                                           processesAvailable: !processes.isEmpty)
                if !ready {
                    if exclusive.running { try stopSegment("The source is not ready. This playback segment is unverified.") }
                } else if !exclusive.running || processes != lastProcesses {
                    if exclusive.running { try stopSegment("The source process changed. A new unverified playback segment starts here.") }
                    let depth = snapshot.sourceFormat?.bits
                    // 20-bit values are exactly representable on the 24-bit grid.
                    let bits: UInt32 = depth == 16 ? 16 : (depth == 20 || depth == 24 ? 24 : 0)
                    try exclusive.start(processIDs: processes, source: route, output: output, sourceBits: bits, captureFrames: 0)
                    lastProcesses = processes
                    refreshExclusiveSnapshot()
                } else { refreshExclusiveSnapshot() }
            } else if mode == .relay {
                if processes.isEmpty { _ = stopAudio() }
                else if !audio.running || processes != lastProcesses {
                    audio.stop()
                    try audio.startCapture(processIDs: processes, output: output, relay: true)
                    relayStarted = Date(); lastProcesses = processes
                    lastCallbackCount = 0; lastCallbackProgress = relayStarted
                    snapshot.relayRunning = true
                }
                if audio.running {
                    let metrics = audio.metrics; snapshot.metrics = metrics; snapshot.tapFormat = audio.inputFormat
                    if metrics.callbacks != lastCallbackCount { lastCallbackCount = metrics.callbacks; lastCallbackProgress = Date() }
                    if metrics.invalidBuffers > 0 { fail("The audio buffer layout changed. The relay stopped to avoid altering samples."); return }
                    if metrics.callbacks == 0 && Date().timeIntervalSince(relayStarted) > 3 {
                        fail("No audio callbacks arrived. Check System Audio Recording permission, then reconnect."); return
                    }
                    if Date().timeIntervalSince(lastCallbackProgress) > 3 {
                        fail("The audio device stopped delivering callbacks. The relay was released; reconnect to try again."); return
                    }
                }
            }
            updateStatus(); publish()
        } catch { if snapshot.connected { fail(error.localizedDescription) } else { snapshot.error = error.localizedDescription; publish() } }
    }
    private func updateStatus() {
        snapshot.needsAttention = snapshot.player.error != nil
        snapshot.depthLimited = mode == .format && snapshot.sourceFormat?.bits.map { bits in
            guard let pcm = snapshot.output?.formats.first else { return true }
            return pcm.precisionBits < bits
        } == true
        if let error = snapshot.player.error { snapshot.title = "Playback access needed"; snapshot.detail = error }
        else if mode == .exclusive, exclusive.running, !snapshot.player.playing,
                let format = snapshot.sourceFormat, ExclusivePlaybackPolicy.hasExplicitRate(format) {
            snapshot.title = "Armed at the selected rate"
            snapshot.detail = "Listening at \(format.rate / 1000) kHz. Play a track when ready; source identity and the DAC input remain unverified."
        }
        else if mode == .format, let format = snapshot.sourceFormat,
                snapshot.unsupportedRate == format.rate, let output = snapshot.output {
            snapshot.needsAttention = true
            snapshot.title = "Source rate not supported"
            let guidance = format.evidence == .manual || format.evidence == .spotifyPolicy
                ? "Choose a supported rate on the card."
                : "Automatic matching will resume with a supported track."
            snapshot.detail = "Your output does not support \(format.rate / 1000) kHz. The output remains at \(output.rate / 1000) kHz. \(guidance)"
        }
        else if snapshot.sourceFormat == nil, let error = snapshot.detectionError {
            snapshot.needsAttention = true
            snapshot.title = "Automatic detection unavailable"; snapshot.detail = error
        }
        else if snapshot.depthLimited {
            snapshot.needsAttention = true
            snapshot.title = "Output depth limited"
            snapshot.detail = "The sample rate is matched, but the output format cannot preserve the observed source's full bit depth. Playback continues."
        }
        else if !snapshot.player.playing {
            snapshot.title = "Waiting for music"; snapshot.detail = "Play a track in \(source.name)."
        } else if snapshot.sourceFormat == nil {
            snapshot.needsAttention = true
            snapshot.title = snapshot.detectionError == nil ? "Source format unknown" : "Automatic detection unavailable"
            snapshot.detail = snapshot.detectionError ?? (mode == .exclusive
                ? "Automatic format evidence can arrive after playback starts. Choose a known track rate manually and connect before Play to arm early."
                : "The output rate is unchanged. filo will match when Music reports a format. If you know the rate, choose it on the card.")
        } else if mode == .exclusive {
            if snapshot.exclusiveMetrics?.started == true {
                snapshot.title = "Exclusive preview active"
                snapshot.detail = "Integer output is exclusive. Source processing and the DAC's received bytes remain unverified."
            } else {
                snapshot.title = "Waiting for source audio"
                snapshot.detail = "The exclusive path is preparing. Check recording permission if captured frames do not arrive."
            }
        } else if let format = snapshot.sourceFormat {
            snapshot.title = format.evidence == .spotifyPolicy ? "Spotify profile active" : (format.evidence == .manual ? "Your rate is set" : "Format matched")
            snapshot.detail = mode == .format
                ? (format.evidence == .spotifyPolicy ? "Output follows the fixed 44.1 kHz profile. This is not per-track format detection."
                   : format.evidence == .manual ? "Output follows your selected rate. Automatic format detection is off."
                   : "Output sample rate matches the observed source. Your player handles playback.")
                : "One music app. No gain, EQ, or resampling in filo."
        }
    }
}
