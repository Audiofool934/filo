import XCTest
import CoreAudio
@testable import FiloCore

private final class ControllerDevices: DeviceAccess {
    private static func output(id: UInt32, uid: String, rate: Double) -> OutputDevice {
        let stream = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                                                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        return OutputDevice(id: id, uid: uid, name: uid, rate: rate,
                            supportedRates: [44100, 48000, 96000, 192000], formats: [PCMFormat(stream)],
                            hogPID: -1, isDefault: id == 1, transport: 0)
    }
    var outputs = [ControllerDevices.output(id: 1, uid: "speakers", rate: 48000),
                   ControllerDevices.output(id: 2, uid: "dac", rate: 96000)]
    var current: UInt32 = 1
    var writes: [Double] = []
    var acceptedRates: [Double] = [44100, 48000, 96000, 192000]
    enum WriteFailure { case beforeChange, afterChange }
    var nextWriteFailure: WriteFailure?
    func devices() -> [OutputDevice] {
        outputs.map { var value = $0; value.isDefault = value.id == current; return value }
    }
    func defaultOutput() -> UInt32 { current }
    func setDefaultOutput(_ id: UInt32) { current = id }
    func rate(_ id: UInt32) throws -> Double {
        guard let output = outputs.first(where: { $0.id == id }) else { throw AudioFailure("Disconnected") }
        return output.rate
    }
    func setRate(_ id: UInt32, _ rate: Double) throws {
        guard let index = outputs.firstIndex(where: { $0.id == id }) else { throw AudioFailure("Disconnected") }
        guard acceptedRates.contains(rate) else { throw UnsupportedSampleRate(rate) }
        let failure = nextWriteFailure
        nextWriteFailure = nil
        if failure == .beforeChange { throw AudioFailure("The output did not confirm the requested rate") }
        outputs[index].rate = rate; writes.append(rate)
        if failure == .afterChange { throw AudioFailure("The output did not confirm the requested rate") }
    }
}

private final class ControllerReader: PlaybackReading {
    var onState: ((PlayerState) -> Void)?
    var requests = 0
    var starts = 0
    var isRunning = true
    func start(source: MusicSource, executable: URL) { starts += 1; isRunning = true }
    func request() { requests += 1 }
    func stop() {}
}

private final class ControllerMonitor: DecoderObserving {
    var onFormat: ((SourceFormat) -> Void)?
    var onError: ((String) -> Void)?
    var startError: String?
    func start() throws { if let startError { throw AudioFailure(startError) } }
    func stop() {}
}

private final class ControllerProcessProbe {
    var calls = 0
    func processes() throws -> [AudioProcess] {
        calls += 1
        throw AudioFailure("Audio process enumeration unavailable")
    }
}

private final class ControllerFixture {
    let devices: ControllerDevices
    let reader: ControllerReader
    let monitor: ControllerMonitor
    let processProbe: ControllerProcessProbe
    let controller: ConnectionController
    var snapshot = ConnectionSnapshot()
    var snapshots: [ConnectionSnapshot] = []
    /// Delayed work, run by the test instead of the clock.
    var scheduled: [() -> Void] = []
    /// Read and moved only on the controller queue.
    var now = Date()
    init(journalURL: URL? = nil, prepare: (ControllerDevices) -> Void = { _ in }) {
        let devices = ControllerDevices(), reader = ControllerReader()
        let monitor = ControllerMonitor(), processProbe = ControllerProcessProbe()
        self.devices = devices; self.reader = reader; self.monitor = monitor; self.processProbe = processProbe
        prepare(devices)
        var enqueue: ((@escaping () -> Void) -> Void)?
        let start = now
        var time: () -> Date = { start }
        controller = ConnectionController(access: devices, journalURL: journalURL, monitorFactory: { _ in monitor },
                                          readerFactory: { _ in reader }, processList: processProbe.processes,
                                          schedule: { _, work in enqueue?(work) }, clock: { time() })
        enqueue = { [weak self] in self?.scheduled.append($0) }
        time = { [weak self] in self?.now ?? start }
        controller.onSnapshot = { [weak self] in self?.snapshot = $0; self?.snapshots.append($0) }
    }
    func connect(source: MusicSource = .appleMusic) {
        controller.connect(source: source, outputUID: "dac", mode: .format, manualRate: nil,
                           executable: URL(fileURLWithPath: "/unused-fake-player"))
    }
    func advance(_ seconds: TimeInterval) { controller.queue.async { self.now += seconds } }
    func send(_ state: PlayerState) {
        controller.queue.async { self.reader.onState?(state) }
    }
}

final class ConnectionControllerTests: XCTestCase {
    func testConnectedOutputChangesRestoreOriginalRouteAndEachDeviceRate() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.controller.queue.async { fixture.devices.current = 2 }
        func connect(_ uid: String, rate: Double) {
            fixture.controller.connect(source: .appleMusic, outputUID: uid, mode: .format,
                                       manualRate: rate, executable: URL(fileURLWithPath: "/unused-fake-player"))
            drain(fixture)
            XCTAssertTrue(fixture.snapshot.connected)
            XCTAssertNil(fixture.snapshot.error)
        }
        connect("dac", rate: 44100)
        XCTAssertEqual(fixture.devices.current, 2)
        XCTAssertEqual(try fixture.devices.rate(2), 44100)
        connect("speakers", rate: 96000)
        XCTAssertEqual(fixture.devices.current, 1)
        XCTAssertEqual(try fixture.devices.rate(2), 96000)
        XCTAssertEqual(try fixture.devices.rate(1), 96000)
        connect("dac", rate: 48000)
        XCTAssertEqual(fixture.devices.current, 2)
        XCTAssertEqual(try fixture.devices.rate(1), 48000)
        XCTAssertEqual(try fixture.devices.rate(2), 48000)
        fixture.controller.disconnect(); drain(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertEqual(fixture.devices.current, 2)
        XCTAssertEqual(try fixture.devices.rate(1), 48000)
        XCTAssertEqual(try fixture.devices.rate(2), 96000)
    }
    func testKnownLocalDepthReportsLimitedOutputAndClearsOnNextTrack() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.controller.queue.async {
            var description = fixture.devices.outputs[1].formats[0].asbd
            description.mBitsPerChannel = 16
            description.mBytesPerFrame = 4; description.mBytesPerPacket = 4
            fixture.devices.outputs[1].formats = [PCMFormat(description)]
        }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "24-bit", localRate: 48000, localBits: 24))
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.bits, 24)
        XCTAssertTrue(fixture.snapshot.depthLimited)
        XCTAssertEqual(fixture.snapshot.title, "Output depth limited")
        fixture.send(PlayerState(playing: true, trackID: "16-bit", localRate: 44100, localBits: 16))
        drain(fixture)
        XCTAssertFalse(fixture.snapshot.depthLimited)
        XCTAssertEqual(fixture.snapshot.title, "Format matched")
    }
    func testRepeatedMatchedSourceDoesNotHideAnExternalRateChange() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        let state = PlayerState(playing: true, trackID: "same", localRate: 48000)
        fixture.send(state); drain(fixture)
        fixture.controller.queue.async { fixture.devices.outputs[1].rate = 44100 }
        fixture.send(state); drain(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertTrue(fixture.snapshot.error?.contains("outside filo") == true)
        XCTAssertEqual(try fixture.devices.rate(2), 44100)
        XCTAssertEqual(fixture.devices.writes, [48000])
    }
    func testUnchangedPlaybackDoesNotRepublishTimestampOnlyUpdates() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "same", localRate: 48000, primaryObservedAt: Date()))
        drain(fixture)
        let count = fixture.snapshots.count
        fixture.send(PlayerState(playing: true, trackID: "same", localRate: 48000, primaryObservedAt: Date()))
        drain(fixture)
        XCTAssertEqual(fixture.snapshots.count, count)
    }
    /// The marker follows controller work and all snapshots it enqueued on the main queue.
    private func drain(_ fixture: ControllerFixture) {
        let drained = expectation(description: "Controller and snapshots drained")
        fixture.controller.queue.async { DispatchQueue.main.async { drained.fulfill() } }
        wait(for: [drained], timeout: 5)
    }

    func testAutomaticLocalTracksMatchDownwardAndRestoreWithoutProcessDiscovery() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        for (index, rate) in [192000.0, 44100.0, 48000.0].enumerated() {
            let state = PlayerState(playing: true, trackID: "track-\(index)", localRate: rate)
            fixture.send(state); drain(fixture)
            fixture.send(state); drain(fixture)
            fixture.controller.queue.async { fixture.controller.poll() }
            drain(fixture)
            XCTAssertTrue(fixture.snapshot.connected)
            XCTAssertNil(fixture.snapshot.error)
            XCTAssertEqual(fixture.snapshot.sourceFormat?.rate, rate)
            XCTAssertEqual(fixture.snapshot.output?.rate, rate)
            XCTAssertEqual(fixture.snapshot.title, "Format matched")
            XCTAssertEqual(try fixture.devices.rate(2), rate)
        }
        XCTAssertEqual(fixture.devices.writes, [192000, 44100, 48000])
        XCTAssertEqual(fixture.processProbe.calls, 0)
        fixture.controller.disconnect(); drain(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertEqual(fixture.devices.writes, [192000, 44100, 48000, 96000])
        XCTAssertEqual(try fixture.devices.rate(2), 96000)
        XCTAssertEqual(fixture.devices.current, 1)
        XCTAssertEqual(fixture.snapshot.devices.first { $0.id == 2 }?.rate, 96000)
    }

    func testExternalRateBeforeFirstMetadataIsPreservedEvenIfItMatchesTheSource() throws {
        for userRate in [44100.0, 48000.0] {
            let fixture = ControllerFixture()
            defer { fixture.controller.shutdown() }
            fixture.connect(); drain(fixture)
            fixture.controller.queue.async { fixture.devices.outputs[1].rate = userRate }
            fixture.send(PlayerState(playing: true, trackID: "first-track", localRate: 44100))
            drain(fixture)
            XCTAssertFalse(fixture.snapshot.connected)
            XCTAssertTrue(fixture.snapshot.error?.contains("outside filo") == true)
            XCTAssertEqual(try fixture.devices.rate(2), userRate)
            XCTAssertTrue(fixture.devices.writes.isEmpty)
            XCTAssertEqual(fixture.devices.current, 1)
            fixture.send(PlayerState(playing: true, trackID: "late-callback", localRate: 192000))
            drain(fixture)
            XCTAssertFalse(fixture.snapshot.connected)
            XCTAssertEqual(try fixture.devices.rate(2), userRate)
        }
    }

    func testDecoderStartupFailurePersistsAndLocalFileStillMatches() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.monitor.startError = "Decoder observation unavailable"
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "stream")); drain(fixture)
        fixture.controller.queue.async { fixture.controller.poll() }
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertEqual(fixture.snapshot.detectionError, "Decoder observation unavailable")
        XCTAssertEqual(fixture.snapshot.title, "Automatic detection unavailable")
        XCTAssertTrue(fixture.snapshot.needsAttention)
        XCTAssertTrue(fixture.devices.writes.isEmpty)
        fixture.controller.queue.async { fixture.monitor.onFormat?(SourceFormat(rate: 192000, evidence: .decoder)) }
        drain(fixture)
        XCTAssertNil(fixture.snapshot.sourceFormat)
        XCTAssertTrue(fixture.devices.writes.isEmpty)
        fixture.send(PlayerState(playing: true, trackID: "readable-file", localRate: 44100)); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertEqual(fixture.snapshot.title, "Format matched")
        XCTAssertEqual(fixture.snapshot.sourceFormat?.evidence, .localFile)
        XCTAssertEqual(try fixture.devices.rate(2), 44100)
        XCTAssertFalse(fixture.snapshot.needsAttention)
    }

    func testDecoderRuntimeFailureClearsEvidenceAndRejectsLateCallbacks() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "stream")); drain(fixture)
        fixture.controller.queue.async { fixture.monitor.onFormat?(SourceFormat(rate: 192000, evidence: .decoder)) }
        drain(fixture)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.rate, 192000)
        fixture.controller.queue.async { fixture.monitor.onError?("Decoder observation stopped") }
        drain(fixture)
        fixture.controller.queue.async {
            fixture.controller.poll()
            fixture.monitor.onFormat?(SourceFormat(rate: 48000, evidence: .decoder))
        }
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertNil(fixture.snapshot.sourceFormat)
        XCTAssertEqual(fixture.snapshot.detectionError, "Decoder observation stopped")
        XCTAssertEqual(fixture.snapshot.title, "Automatic detection unavailable")
        XCTAssertTrue(fixture.snapshot.needsAttention)
        XCTAssertEqual(fixture.devices.writes, [192000])
        XCTAssertEqual(try fixture.devices.rate(2), 192000)
    }

    func testUnsupportedSourceKeepsPlaybackConnectedAndNextSupportedTrackResumesMatching() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "unsupported-track", localRate: 88200))
        drain(fixture)
        fixture.controller.queue.async { fixture.controller.poll() }
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.rate, 88200)
        XCTAssertEqual(fixture.snapshot.unsupportedRate, 88200)
        XCTAssertEqual(fixture.snapshot.title, "Source rate not supported")
        XCTAssertTrue(fixture.snapshot.needsAttention)
        XCTAssertTrue(fixture.devices.writes.isEmpty)
        XCTAssertEqual(try fixture.devices.rate(2), 96000)
        fixture.send(PlayerState(playing: true, trackID: "supported-track", localRate: 44100))
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.unsupportedRate)
        XCTAssertFalse(fixture.snapshot.needsAttention)
        XCTAssertEqual(fixture.snapshot.title, "Format matched")
        XCTAssertEqual(fixture.devices.writes, [44100])
        XCTAssertEqual(try fixture.devices.rate(2), 44100)
    }

    func testMenuRateCandidatesDoNotRejectAFormatTheDeviceAccepts() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.devices.outputs[1].supportedRates = [44100, 48000]
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "supported-unlisted-track", localRate: 192000))
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.unsupportedRate)
        XCTAssertEqual(fixture.snapshot.title, "Format matched")
        XCTAssertEqual(fixture.devices.writes, [192000])
        XCTAssertEqual(try fixture.devices.rate(2), 192000)
    }

    func testUnsupportedMusicRateStaysVisibleWhenPlaybackPauses() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "unsupported-track", localRate: 88200))
        drain(fixture)
        XCTAssertEqual(fixture.snapshot.title, "Source rate not supported")
        fixture.send(PlayerState(playing: false, trackID: "unsupported-track", localRate: 88200))
        drain(fixture)
        fixture.controller.queue.async { fixture.controller.poll() }
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertFalse(fixture.snapshot.player.playing)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertEqual(fixture.snapshot.unsupportedRate, 88200)
        XCTAssertEqual(fixture.snapshot.title, "Source rate not supported")
        XCTAssertTrue(fixture.snapshot.needsAttention)
        XCTAssertTrue(fixture.snapshot.detail.contains("The output remains at"))
        XCTAssertTrue(fixture.snapshot.detail.contains("Automatic matching will resume with a supported track."))
        XCTAssertTrue(fixture.devices.writes.isEmpty)
        XCTAssertEqual(try fixture.devices.rate(2), 96000)
    }

    func testUnsupportedSpotifyProfileIsVisibleBeforePlaybackStarts() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.devices.acceptedRates = [48000]
        fixture.devices.outputs[1].rate = 48000
        fixture.devices.outputs[1].supportedRates = [48000]
        fixture.connect(source: .spotify); drain(fixture)
        fixture.controller.queue.async { fixture.controller.poll() }
        drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertFalse(fixture.snapshot.player.playing)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.evidence, .spotifyPolicy)
        XCTAssertEqual(fixture.snapshot.unsupportedRate, 44100)
        XCTAssertEqual(fixture.snapshot.title, "Source rate not supported")
        XCTAssertTrue(fixture.snapshot.needsAttention)
        XCTAssertTrue(fixture.snapshot.detail.contains("The output remains at"))
        XCTAssertTrue(fixture.snapshot.detail.contains("Choose a supported rate on the card."))
        XCTAssertFalse(fixture.snapshot.detail.contains("Automatic matching will resume"))
        XCTAssertTrue(fixture.devices.writes.isEmpty)
        XCTAssertEqual(try fixture.devices.rate(2), 48000)
    }

    func testFailedWriteNeverReportsMatchedAndRestoresAnyAppliedChange() throws {
        for failure in [ControllerDevices.WriteFailure.beforeChange, .afterChange] {
            let fixture = ControllerFixture()
            defer { fixture.controller.shutdown() }
            fixture.connect(); drain(fixture)
            fixture.controller.queue.async { fixture.devices.nextWriteFailure = failure }
            fixture.send(PlayerState(playing: true, trackID: "first-track", localRate: 192000))
            drain(fixture)
            XCTAssertFalse(fixture.snapshot.connected)
            XCTAssertTrue(fixture.snapshot.error?.contains("did not confirm") == true)
            XCTAssertFalse(fixture.snapshots.contains { $0.title == "Format matched" })
            XCTAssertEqual(try fixture.devices.rate(2), 96000)
            XCTAssertEqual(fixture.devices.current, 1)
            XCTAssertEqual(fixture.devices.writes, failure == .beforeChange ? [] : [192000, 96000])
        }
    }

    // MARK: Staying connected

    private func hardwareChanged(_ fixture: ControllerFixture, _ change: @escaping (ControllerDevices) -> Void = { _ in }) {
        fixture.controller.queue.async { change(fixture.devices); fixture.controller.poll(requestPlayback: false) }
        drain(fixture)
    }
    private func runScheduled(_ fixture: ControllerFixture) {
        fixture.controller.queue.async { let work = fixture.scheduled; fixture.scheduled = []; work.forEach { $0() } }
        drain(fixture)
    }
    private func temporaryJournal() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("connection.json")
    }
    /// Unplugs the DAC while filo holds it at 44.1 kHz, as macOS does it: the default output falls back.
    private func unplugged(_ fixture: ControllerFixture) -> OutputDevice {
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "A", localRate: 44100)); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        let dac = fixture.devices.outputs[1]
        hardwareChanged(fixture) { $0.outputs.removeLast(); $0.current = 1 }
        return dac
    }

    func testUnpluggedOutputReconnectsAndRestoresItsOriginalRate() throws {
        let journal = temporaryJournal(), fixture = ControllerFixture(journalURL: journal)
        defer { fixture.controller.shutdown() }
        var dac = unplugged(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertEqual(fixture.snapshot.waiting, .output)
        XCTAssertNil(fixture.snapshot.error)
        XCTAssertEqual(fixture.snapshot.title, "Waiting for dac")
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        dac.id = 9
        hardwareChanged(fixture) { $0.outputs.append(dac) }
        XCTAssertFalse(fixture.snapshot.connected, "A returning device needs a moment")
        runScheduled(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.waiting)
        XCTAssertEqual(fixture.devices.current, 9)
        fixture.controller.disconnect(); drain(fixture)
        XCTAssertEqual(try fixture.devices.rate(9), 96000)
        XCTAssertEqual(fixture.devices.current, 1)
        XCTAssertNil(fixture.snapshot.error)
    }
    func testAnotherOutputWorksWhileAnUnpluggedOneWaitsForRestoration() throws {
        let journal = temporaryJournal(), fixture = ControllerFixture(journalURL: journal)
        defer { fixture.controller.shutdown() }
        let dac = unplugged(fixture)
        fixture.controller.connect(source: .appleMusic, outputUID: "speakers", mode: .format, manualRate: 44100,
                                   executable: URL(fileURLWithPath: "/unused-fake-player")); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.error)
        fixture.controller.disconnect(); drain(fixture)
        XCTAssertEqual(try fixture.devices.rate(1), 48000)
        // The record survives a relaunch and is applied when the DAC returns, without connecting to it.
        let later = ControllerFixture(journalURL: journal) { $0.outputs.removeLast() }
        defer { later.controller.shutdown() }
        hardwareChanged(later)
        XCTAssertNil(later.snapshot.error)
        hardwareChanged(later) { $0.outputs.append(dac) }
        XCTAssertFalse(later.snapshot.connected)
        XCTAssertNil(later.snapshot.error)
        XCTAssertEqual(try later.devices.rate(2), 96000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: journal.deletingLastPathComponent().path), [])
    }
    func testRecordFromAnEarlierVersionNoLongerBlocksOtherOutputs() throws {
        let journal = temporaryJournal()
        try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"ownerPID":0,"outputUID":"gone","originalDefaultUID":"gone","originalRate":48000,"lastRate":44100,"changedDefault":false}"#.utf8).write(to: journal)
        let fixture = ControllerFixture(journalURL: journal)
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.error)
    }
    func testChoosingAnotherOutputWhileWaitingKeepsFiloOff() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        let dac = unplugged(fixture)
        var headphones = dac; headphones.id = 3; headphones.uid = "headphones"
        fixture.advance(10)
        hardwareChanged(fixture) { $0.outputs.append(headphones); $0.current = 3 }
        XCTAssertNil(fixture.snapshot.waiting)
        XCTAssertEqual(fixture.snapshot.detail, "You chose another output, so filo stayed off.")
        hardwareChanged(fixture) { $0.outputs.append(dac) }
        runScheduled(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertEqual(fixture.devices.current, 3)
    }
    func testDefaultOutputMovingJustBeforeRemovalCountsAsUnplugging() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        let dac = fixture.devices.outputs[1]
        hardwareChanged(fixture) { $0.current = 1 }
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertNotNil(fixture.snapshot.error)
        hardwareChanged(fixture) { $0.outputs.removeLast() }
        XCTAssertEqual(fixture.snapshot.waiting, .output)
        XCTAssertNil(fixture.snapshot.error)
        hardwareChanged(fixture) { $0.outputs.append(dac) }
        runScheduled(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
    }
    func testOutsideRouteChangeStaysOff() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        hardwareChanged(fixture) { $0.current = 1 }
        hardwareChanged(fixture); runScheduled(fixture)
        XCTAssertFalse(fixture.snapshot.connected)
        XCTAssertNil(fixture.snapshot.waiting)
        XCTAssertTrue(fixture.snapshot.error?.contains("outside filo") == true)
        XCTAssertEqual(fixture.devices.current, 1)
    }
    func testSleepRestoresTheOutputAndWakeReconnects() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.send(PlayerState(playing: true, trackID: "A", localRate: 44100)); drain(fixture)
        fixture.controller.sleep()
        XCTAssertEqual(try fixture.devices.rate(2), 96000, "Restored before sleep() returns")
        XCTAssertEqual(fixture.devices.current, 1)
        drain(fixture)
        XCTAssertEqual(fixture.snapshot.waiting, .sleep)
        hardwareChanged(fixture); runScheduled(fixture)
        XCTAssertFalse(fixture.snapshot.connected, "A dark wake must not reconnect")
        fixture.controller.wake(); drain(fixture); runScheduled(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertEqual(fixture.devices.current, 2)
    }
    func testReconnectingCanBeTurnedOffOrCancelled() {
        let manual = ControllerFixture()
        defer { manual.controller.shutdown() }
        manual.controller.setReconnects(false)
        _ = unplugged(manual)
        XCTAssertNil(manual.snapshot.waiting)
        XCTAssertNotNil(manual.snapshot.error)
        let cancelled = ControllerFixture()
        defer { cancelled.controller.shutdown() }
        let dac = unplugged(cancelled)
        cancelled.controller.disconnect(); drain(cancelled)
        XCTAssertNil(cancelled.snapshot.waiting)
        hardwareChanged(cancelled) { $0.outputs.append(dac) }
        runScheduled(cancelled)
        XCTAssertFalse(cancelled.snapshot.connected)
    }
    func testAnOutputThatKeepsDroppingIsNotChasedForever() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        let dac = unplugged(fixture)
        for _ in 0..<4 {
            hardwareChanged(fixture) { $0.outputs.append(dac) }
            runScheduled(fixture)
            XCTAssertTrue(fixture.snapshot.connected)
            hardwareChanged(fixture) { $0.outputs.removeLast(); $0.current = 1 }
        }
        XCTAssertNil(fixture.snapshot.waiting)
        XCTAssertTrue(fixture.snapshot.error?.contains("keeps disconnecting") == true)
    }
    func testLaunchResumesWhenTheOutputAppears() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        let dac = fixture.devices.outputs[1]
        fixture.controller.queue.async { fixture.devices.outputs.removeLast() }
        fixture.controller.resume(source: .appleMusic, outputUID: "dac", outputName: "DAC", manualRate: 48000,
                                  executable: URL(fileURLWithPath: "/unused-fake-player")); drain(fixture)
        XCTAssertEqual(fixture.snapshot.title, "Waiting for DAC")
        hardwareChanged(fixture) { $0.outputs.append(dac) }
        runScheduled(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        XCTAssertEqual(fixture.snapshot.output?.rate, 48000)
    }
    func testStoppedPlayerReaderAndDetectionRestart() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        fixture.controller.queue.async { fixture.reader.isRunning = false }
        fixture.send(PlayerState(error: "Playback reader timed out.")); drain(fixture)
        XCTAssertTrue(fixture.snapshot.connected)
        runScheduled(fixture)
        XCTAssertEqual(fixture.reader.starts, 2)
        fixture.controller.queue.async { fixture.monitor.onError?("Stopped") }; drain(fixture)
        XCTAssertEqual(fixture.snapshot.detectionError, "Stopped")
        runScheduled(fixture)
        XCTAssertNil(fixture.snapshot.detectionError)
        // Work scheduled for an ended connection must not touch the next one.
        fixture.controller.queue.async { fixture.monitor.onError?("Stopped again") }; drain(fixture)
        fixture.connect(); drain(fixture)
        let starts = fixture.reader.starts
        runScheduled(fixture)
        XCTAssertEqual(fixture.reader.starts, starts)
    }
    func testDecoderLogDuringALocalFileMatchesTheNextStreamedTrack() throws {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        let start = fixture.now
        func state(_ id: String, at seconds: Double, position: Double, rate: Double? = nil) -> PlayerState {
            PlayerState(playing: true, trackID: id, localRate: rate, primaryObservedAt: start.addingTimeInterval(seconds),
                        position: position, duration: 100)
        }
        fixture.send(state("A", at: 0, position: 0, rate: 44100)); drain(fixture)
        fixture.advance(60)
        fixture.controller.queue.async {
            fixture.monitor.onFormat?(SourceFormat(rate: 192000, bits: 24, evidence: .decoder, observedAt: start.addingTimeInterval(60)))
        }
        drain(fixture)
        XCTAssertEqual(try fixture.devices.rate(2), 44100, "The current track keeps its own rate")
        fixture.advance(39); fixture.send(state("A", at: 99, position: 99, rate: 44100)); drain(fixture)
        fixture.advance(1); fixture.send(state("B", at: 100, position: 0)); drain(fixture)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.evidence, .decoderAhead)
        XCTAssertEqual(fixture.snapshot.sourceFormat?.rate, 192000)
        XCTAssertEqual(try fixture.devices.rate(2), 192000)
    }
    func testLocalFileNoteUsesTheRateFromWhenThePlayerOpened() {
        let fixture = ControllerFixture()
        defer { fixture.controller.shutdown() }
        fixture.connect(); drain(fixture)
        XCTAssertEqual(fixture.snapshot.playerOpenRate, 48000, "The default output before filo connected")
        fixture.send(PlayerState(playing: true, trackID: "A", localRate: 44100)); drain(fixture)
        fixture.controller.playerQuit(.appleMusic); fixture.controller.playerOpened(.appleMusic); drain(fixture)
        XCTAssertEqual(fixture.snapshot.playerOpenRate, 44100)
    }
}
