import FiloCore

/// One plain description of the connection, shared by the card and the menu bar item.
struct ConnectionStatus: Equatable {
    enum Tone { case off, waiting, working, active, caution, failed }
    let tone: Tone
    let label: String
    /// Nil when Connection details explains the state better than one line can.
    let hint: String?

    init(_ state: ConnectionSnapshot, source: MusicSource, output: String?, outputPresent: Bool) {
        let player = source == .appleMusic ? "Music" : "Spotify"
        let output = output ?? "Your output"
        func set(_ tone: Tone, _ label: String, _ hint: String?) -> (Tone, String, String?) { (tone, label, hint) }
        let value: (Tone, String, String?)
        if state.busy {
            value = set(.working, state.title, "This may take a moment.")
        } else if state.error != nil {
            value = set(.failed, "Connection stopped", nil)
        } else if state.waiting == .sleep {
            value = set(.waiting, "Paused for sleep", "filo reconnects when your Mac wakes.")
        } else if state.waiting != nil {
            value = outputPresent ? set(.working, "Reconnecting", "\(output) is back.")
                : set(.waiting, "\(output) is not connected", "filo reconnects when it returns.")
        } else if !state.connected {
            value = outputPresent ? set(.off, "Off", "Turn on to follow \(player).")
                : set(.off, "No output", "Choose your DAC below.")
        } else if state.player.error != nil {
            value = set(.caution, "Cannot read \(player)", nil)
        } else if let rate = state.unsupportedRate {
            value = set(.caution, "\(rateLabel(rate)) kHz is not supported", nil)
        } else if state.sourceFormat == nil, state.detectionError != nil {
            value = set(.caution, "Detection unavailable", nil)
        } else if state.depthLimited {
            value = set(.caution, "Rate matched, bit depth limited", nil)
        } else if !state.player.playing {
            value = set(.waiting, "Waiting for music", "Play a track in \(player).")
        } else if let format = state.sourceFormat {
            let depth = format.bits.map { " · \($0)-bit" } ?? ""
            let title = state.player.title.flatMap { $0.isEmpty ? nil : $0 }
            switch format.evidence {
            case .manual: value = set(.active, "Manual rate", title ?? "Automatic detection is off.")
            case .spotifyPolicy: value = set(.active, "Spotify profile", title ?? "A fixed rate for Spotify music.")
            default: value = set(.active, "Matched" + depth, title ?? "Following \(player).")
            }
        } else {
            value = set(.caution, "Source unknown", nil)
        }
        (tone, label, hint) = value
    }
}
