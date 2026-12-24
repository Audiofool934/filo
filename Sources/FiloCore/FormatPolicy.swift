import Foundation

public enum MusicSource: String, Codable, CaseIterable, Identifiable {
    case appleMusic, spotify
    public var id: String { rawValue }
    public var name: String { self == .appleMusic ? "Apple Music" : "Spotify" }
    public var bundleID: String { self == .appleMusic ? "com.apple.Music" : "com.spotify.client" }
}

public enum FormatEvidence: String, Codable {
    case localFile = "Local file"
    case decoder = "Music decoder"
    case decoderAhead = "Music decoder, buffered early"
    case spotifyPolicy = "Spotify music profile"
    case manual = "Manual selection"
    var isDecoder: Bool { self == .decoder || self == .decoderAhead }
}

public struct SourceFormat: Codable, Equatable {
    public var rate: Double
    public var bits: Int?
    public var evidence: FormatEvidence
    public var observedAt: Date
    public init(rate: Double, bits: Int? = nil, evidence: FormatEvidence, observedAt: Date = Date()) {
        self.rate = rate; self.bits = bits; self.evidence = evidence; self.observedAt = observedAt
    }
}

/// Only decoder-input messages are accepted. Device formats and generic Hz strings are not source evidence.
public enum DecoderFormatParser {
    private static let pattern = try! NSRegularExpression(
        pattern: #"ACAppleLosslessDecoder\.cpp:.*Input format:\s*(\d+) ch,\s*(\d+) Hz, alac .*from (\d+)-bit source"#)

    public static func parse(_ message: String, at date: Date = Date()) -> SourceFormat? {
        let range = NSRange(message.startIndex..., in: message)
        guard let match = pattern.firstMatch(in: message, range: range) else { return nil }
        func number(_ index: Int) -> Int? {
            guard let range = Range(match.range(at: index), in: message) else { return nil }
            return Int(message[range])
        }
        guard number(1) == 2, let rate = number(2), let bits = number(3),
              [16, 20, 24, 32].contains(bits), rate >= 8000, rate <= 768000 else { return nil }
        return SourceFormat(rate: Double(rate), bits: bits, evidence: .decoder, observedAt: date)
    }
}

/// Associates nearby decoder diagnostics with a playback transition.
/// Decoder messages have no track identity, so this is a bounded inference, not authenticated metadata.
public struct FormatPolicy {
    public private(set) var trackID: String?
    public private(set) var trackStarted = Date.distantPast
    public private(set) var current: SourceFormat?
    public private(set) var playing = false
    private var pending: [SourceFormat] = []
    private var transitionRates: Set<Double> = []
    private var assignedRate: Double?
    private var assignedEvents: [SourceFormat] = []
    private var discardedThrough = Date.distantPast
    /// Music can decode the next track long before it plays, and may log it only then.
    private var ahead: SourceFormat?
    private var aheadIsAmbiguous = false
    private struct Progress { let position: Double, duration: Double, at: Date }
    private var progress: Progress?
    private static let window: TimeInterval = 8
    public init() {}

    public mutating func trackChanged(id: String?, playing: Bool, now: Date = Date(), observedAt: Date? = nil,
                                      position: Double? = nil, duration: Double? = nil) {
        let resumedUnknown = playing && !self.playing && current == nil
        let time = observedAt ?? now
        let playedToItsEnd = self.playing && playing && id != trackID && reachedEnd(at: time)
        self.playing = playing
        if playing, let position, let duration, position.isFinite, duration.isFinite, position >= 0, duration > 0 {
            progress = Progress(position: position, duration: duration, at: time)
        } else { progress = nil }
        guard id != trackID || resumedUnknown else { return }
        let buffered = playedToItsEnd && !aheadIsAmbiguous ? ahead : nil
        if id != trackID { ahead = nil; aheadIsAmbiguous = false }
        trackID = id; trackStarted = now; current = nil
        if let observedAt {
            let age = now.timeIntervalSince(observedAt)
            if age.isFinite, age >= -0.1, age <= 3 { trackStarted = observedAt }
        }
        transitionRates.removeAll(); assignedRate = nil
        assignedEvents.removeAll { now.timeIntervalSince($0.observedAt) > 3 }
        // Startup can precede the player's notification. Only previously unassigned
        // diagnostics can be considered, and only once, inside this short window.
        pending.removeAll {
            now.timeIntervalSince($0.observedAt) > 3 ||
                $0.observedAt < trackStarted.addingTimeInterval(-2) || $0.observedAt > now
        }
        if playing, id != nil {
            transitionRates = Set(pending.map(\.rate))
            if transitionRates.count == 1 {
                current = pending.last; assignedRate = current?.rate
                rememberAssigned(pending, now: now)
            } else if transitionRates.isEmpty, let buffered {
                // Fresh evidence at another rate still makes this track unknown.
                current = SourceFormat(rate: buffered.rate, bits: buffered.bits,
                                       evidence: .decoderAhead, observedAt: buffered.observedAt)
                transitionRates = [buffered.rate]; assignedRate = buffered.rate
            }
        }
        pending.removeAll()
    }
    /// A chosen track can be any track. Only one that follows a finished track is the one Music buffered.
    /// The allowance covers Music's longest crossfade, 12 seconds.
    private func reachedEnd(at time: Date) -> Bool {
        guard let progress else { return false }
        let elapsed = time.timeIntervalSince(progress.at)
        return elapsed >= 0 && elapsed <= 10 && progress.position + elapsed >= progress.duration - 13
    }
    private mutating func rememberAhead(_ format: SourceFormat) {
        // Seeking can log the current track again, so its own rate does not contradict a later one.
        if let ahead, ahead.rate != format.rate, ahead.rate != current?.rate { aheadIsAmbiguous = true }
        ahead = format
    }
    public mutating func observe(_ format: SourceFormat, now: Date = Date()) -> SourceFormat? {
        guard now.timeIntervalSince(format.observedAt) >= -0.1,
              now.timeIntervalSince(format.observedAt) <= 3 else { return nil }
        let insideWindow = now.timeIntervalSince(trackStarted) <= Self.window
        if playing, trackID != nil, !insideWindow { rememberAhead(format) }
        // A file read associated with the current track is stronger evidence than
        // an unassociated decoder diagnostic, including a possible prefetch.
        guard current?.evidence != .localFile else { return nil }
        pending.removeAll { now.timeIntervalSince($0.observedAt) > 3 }
        assignedEvents.removeAll { now.timeIntervalSince($0.observedAt) > 3 }
        guard format.observedAt > discardedThrough, !assignedEvents.contains(format) else { return nil }
        guard playing, trackID != nil, insideWindow else {
            pending.append(format)
            return nil
        }
        // A log record can arrive after the playback reply even when decoding
        // preceded the read. The same pre-transition allowance applies either way.
        guard format.observedAt >= trackStarted.addingTimeInterval(-2) else { return nil }
        transitionRates.insert(format.rate)
        // Ambiguity persists for this window. Expiration of an earlier diagnostic
        // does not identify which rate belonged to the currently playing track.
        guard transitionRates.count == 1 else {
            current = nil
            // A rejected different-rate diagnostic may precede the next track's
            // notification. It was never assigned to this track, unlike assignedRate.
            if format.rate != assignedRate { pending.append(format) }
            return nil
        }
        current = format; assignedRate = format.rate
        rememberAssigned([format], now: now)
        return format
    }
    public mutating func useLocal(_ format: SourceFormat) {
        guard playing, trackID != nil, format.evidence == .localFile else { return }
        current = format
        pending.removeAll()
    }
    private mutating func rememberAssigned(_ formats: [SourceFormat], now: Date) {
        for format in formats where !assignedEvents.contains(format) { assignedEvents.append(format) }
        // Bound the three-second replay guard even if diagnostics unexpectedly flood.
        // Evicted observations stay ineligible rather than becoming reusable candidates.
        if assignedEvents.count > 256 {
            discardedThrough = max(now, assignedEvents.map(\.observedAt).max() ?? now)
            assignedEvents.removeAll()
        }
    }
    public mutating func reset() { self = FormatPolicy() }
}
