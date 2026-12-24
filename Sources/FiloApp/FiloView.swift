import SwiftUI
import AppKit
import CoreAudio
import ImageIO
import FiloCore

/// Changes of source, artwork or page never resize the menu bar card.
struct FiloView: View {
    static let width: CGFloat = 340
    static let height: CGFloat = 300
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    private var palette: FiloPalette { FiloPalette(scheme: colorScheme) }
    private var state: ConnectionSnapshot { model.snapshot }
    private var status: ConnectionStatus { model.status }
    private var format: SourceFormat? { state.connected ? state.sourceFormat : nil }
    /// Always the output's real rate, so the large number never describes a rate the DAC is not using.
    private var shownRate: Double? { model.displayedOutput?.rate }

    var body: some View {
        ZStack {
            if !reduceTransparency { PanelMaterial() }
            palette.canvas.opacity(reduceTransparency ? 1 : 0.96)
            if model.page == .main, model.panelVisible, !reduceTransparency, contrast != .increased, let artwork = SceneArtwork.image(rate: shownRate) {
                Image(nsImage: artwork).resizable().scaledToFill()
                    .frame(width: Self.width, height: Self.height).clipped()
                    .mask(LinearGradient(stops: [
                        .init(color: .black.opacity(0.12), location: 0),
                        .init(color: .black.opacity(0.7), location: 0.20),
                        .init(color: .black, location: 0.40),
                        .init(color: .black, location: 1)
                    ], startPoint: .top, endPoint: .bottom))
                    .saturation(0.55)
                    .opacity(colorScheme == .dark ? 0.12 : 0.18)
                    .mask(LinearGradient(colors: [.clear, .black.opacity(0.3), .black],
                                         startPoint: .leading, endPoint: .trailing))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            Group {
                switch model.page {
                case .main: main
                case .details: details
                case .settings: settings
                case .about: about
                }
            }.padding(16)
                .foregroundStyle(palette.text)
                .tint(palette.accent)
        }
        .frame(width: Self.width, height: Self.height)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(contrast == .increased ? palette.secondary : palette.border,
                              lineWidth: contrast == .increased ? 1 : 0.5)
                .allowsHitTesting(false)
        }
        .onChange(of: model.mode) { _, _ in model.modeChanged() }
    }
    private var main: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                rateMenu
                Spacer()
                Toggle("Match sample rate", isOn: Binding(get: { model.isOn }, set: { _ in model.toggleConnection() }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(palette.accent)
                    .disabled(state.busy || (!model.isOn && (model.selectedOutput == nil || model.connectionRequirement != nil)))
                    .help(model.isOn ? "Turn filo off and restore your output" : "Match your output to your music")
                moreMenu
            }.frame(height: 24)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 6) {
                headline.lineLimit(1).minimumScaleFactor(0.6)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: shownRate)
                HStack(spacing: 7) {
                    statusIndicator
                    Text(status.label).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(statusColor)
                .help(state.error ?? state.detail).accessibilityElement(children: .combine)
                statusSupport.frame(height: 26, alignment: .topLeading)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            connectionControls
        }
    }
    @ViewBuilder private var headline: some View {
        if let shownRate {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(rateLabel(shownRate)).font(.system(size: 56, weight: .regular))
                    .monospacedDigit().tracking(-2.5).contentTransition(.numericText())
                    .foregroundStyle(model.isOn || state.busy ? palette.text : palette.secondary)
                Text("kHz").font(.system(size: 17, weight: .regular)).foregroundStyle(palette.secondary)
            }.accessibilityElement(children: .combine)
        } else {
            Text(state.waiting == nil ? "Ready" : "Waiting").font(.system(size: 40, weight: .regular)).tracking(-1)
                .foregroundStyle(palette.secondary)
        }
    }
    private var statusColor: Color {
        switch status.tone {
        case .off, .waiting, .working: return palette.secondary
        case .active: return palette.accent
        case .caution: return palette.warning
        case .failed: return palette.failure
        }
    }
    @ViewBuilder private var statusIndicator: some View {
        Group {
            switch status.tone {
            case .working:
                if reduceMotion { Image(systemName: "hourglass") }
                else { ProgressView().controlSize(.mini) }
            case .active: Image(systemName: "checkmark.circle.fill")
            case .caution: Image(systemName: "exclamationmark.triangle")
            case .failed: Image(systemName: "exclamationmark.circle")
            case .waiting: Circle().fill(statusColor).frame(width: 5, height: 5)
            case .off: Circle().strokeBorder(statusColor, lineWidth: 1).frame(width: 6, height: 6)
            }
        }.font(.system(size: 12, weight: .medium))
            .frame(width: 14, height: 14).accessibilityHidden(true)
    }
    @ViewBuilder private var statusSupport: some View {
        if let hint = status.hint {
            Text(hint).font(.system(size: 12)).foregroundStyle(palette.secondary)
                .lineLimit(1).truncationMode(.tail).frame(height: 18).help(hint)
        } else {
            Button { model.page = .details } label: {
                Text("See why").underline().padding(.trailing, 6).frame(height: 18).contentShape(Rectangle().inset(by: -4))
            }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(palette.secondary)
                .accessibilityLabel("See why, in Connection details")
        }
    }
    /// The rate is a listening choice, so it sits on the card and applies while filo is on.
    private var rateMenu: some View {
        Menu {
            let automatic = model.source == .appleMusic ? "Automatic" : "Spotify profile · 44.1 kHz"
            rateChoice(automatic, 0)
            if !model.availableRates.isEmpty {
                Divider()
                ForEach(model.availableRates, id: \.self) { rateChoice("\(rateLabel($0)) kHz", $0) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(rateMenuLabel).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(palette.secondary)
                .padding(.horizontal, 6).frame(height: 24).modifier(QuietControl())
                .accessibilityElement(children: .ignore).accessibilityLabel("Sample rate: \(rateMenuLabel)")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .padding(.leading, -6).disabled(state.busy).help("Choose how filo sets the sample rate")
    }
    private func rateChoice(_ title: String, _ rate: Double) -> some View {
        Button { model.select(rate: rate) } label: {
            if rate == model.rate { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }
    private var rateMenuLabel: String {
        let choice = model.rate != 0 ? "Manual · \(rateLabel(model.rate)) kHz" : (model.source == .appleMusic ? "Automatic" : "Spotify profile")
        return model.mode == .format ? choice : "\(model.mode.name) · \(choice)"
    }
    private var moreMenu: some View {
        Menu {
            Button("Connection details") { model.page = .details }
            Button("Settings") { model.page = .settings }.keyboardShortcut(",")
            Divider()
            Button("Open \(model.source.name)", action: model.openSource)
            Button("About filo") { model.page = .about }
            Divider()
            Button("Quit filo") { NSApp.terminate(nil) }.keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium))
                .frame(width: 24, height: 24).modifier(QuietControl())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("More options").help("More options")
    }
    private var connectionControls: some View {
        HStack(spacing: 7) {
            Menu {
                ForEach(MusicSource.allCases) { source in
                    Button { model.select(source: source) } label: {
                        if source == model.source { Label(source.name, systemImage: "checkmark") }
                        else { Text(source.name) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    if let icon = SceneArtwork.appIcon(model.source) {
                        Image(nsImage: icon).resizable().frame(width: 17, height: 17)
                    }
                    Text(model.source == .appleMusic ? "Music" : "Spotify").lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).frame(height: 30).modifier(QuietControl())
                    .accessibilityElement(children: .ignore).accessibilityLabel("Music app: \(model.source.name)")
            }.fixedSize().accessibilityLabel("Music app: \(model.source.name)")
            Image(systemName: "arrow.right").font(.system(size: 12)).foregroundStyle(palette.secondary).accessibilityHidden(true)
            Menu {
                if model.outputChoices.isEmpty { Text("No outputs available") }
                if model.selectedOutput == nil, let name = model.outputName { Text("\(name) is not connected") }
                ForEach(model.outputChoices) { output in
                    Button { model.select(outputUID: output.uid) } label: {
                        if output.uid == model.outputUID { Label(output.name, systemImage: "checkmark") }
                        else { Text(output.name) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "headphones").font(.system(size: 14))
                    Text(model.outputName ?? "Output").lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(model.selectedOutput == nil ? palette.secondary : palette.text)
                    Spacer(minLength: 3)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .medium))
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).frame(height: 30).modifier(QuietControl())
                    .accessibilityElement(children: .ignore).accessibilityLabel("Output: \(model.outputName ?? "Choose an output")")
            }.frame(maxWidth: .infinity).accessibilityLabel("Output: \(model.outputName ?? "Choose an output")")
                .help(model.outputName ?? "Choose your output device")
        }
        .font(.system(size: 12, weight: .medium)).menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: 42)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(contrast == .increased ? palette.secondary : palette.border,
                              lineWidth: contrast == .increased ? 1 : 0.5)
                .allowsHitTesting(false)
        }.disabled(state.busy)
    }
    private func pageHeader(_ title: String) -> some View {
        HStack(spacing: 8) {
            Button { model.page = .main } label: {
                Image(systemName: "chevron.left").font(.system(size: 12, weight: .medium))
                    .frame(width: 24, height: 24).modifier(QuietControl())
            }.buttonStyle(.plain).accessibilityLabel("Back")
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
        }.frame(height: 24)
    }
    private var details: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageHeader("Connection details")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(state.error ?? model.connectionRequirement ?? state.detail)
                        .foregroundStyle(state.error == nil ? palette.text : palette.failure)
                    detailRow("Source", value: format.map { "\(describe($0))\nFrom: \($0.evidence.rawValue)" } ?? "Not observed")
                    detailRow("Output", value: outputDescription)
                    if let note = localFileNote { Text(note).foregroundStyle(palette.secondary) }
                    Text("filo compares formats. It does not check the samples your DAC receives.")
                        .foregroundStyle(palette.secondary)
                    Button("Copy diagnostics", action: model.copyDiagnostics).controlSize(.small)
                }.font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    .padding(.trailing, 12).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private var localFileNote: String? {
        guard format?.evidence == .localFile, let opened = state.playerOpenRate, let rate = state.output?.rate,
              abs(opened - rate) > 0.01 else { return nil }
        return "Music opened while your output was at \(rateLabel(opened)) kHz, and may still convert files on this Mac to that rate. To rule this out, quit and reopen Music now."
    }
    private func detailRow(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 12)).foregroundStyle(palette.secondary)
            Text(value).font(.system(size: 12, weight: .medium)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func describe(_ format: SourceFormat) -> String {
        "\(rateLabel(format.rate)) kHz" + (format.bits.map { " · \($0)-bit" } ?? " · depth unknown")
    }
    private var outputDescription: String {
        guard let output = model.displayedOutput else { return model.outputName.map { "\($0) is not connected" } ?? "Not chosen" }
        let pcm = state.exclusivePhysicalFormat ?? output.formats.first
        let details = pcm.map { " · \($0.bits)-bit \($0.flags & kAudioFormatFlagIsFloat != 0 ? "float" : "integer") · \($0.channels) ch" } ?? ""
        return "\(output.name)\n\(rateLabel(output.rate)) kHz\(details)"
    }
    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageHeader("Settings")
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    setting("Open at login", note: model.loginNote, isOn: Binding(get: { model.opensAtLogin }, set: model.setOpensAtLogin))
                    setting("Reconnect automatically", note: "After sleep, unplugging, or reopening filo.", isOn: $model.reconnects)
                    setting("Show sample rate in menu bar", isOn: $model.showsRate)
                    Divider()
                    Picker("Audio path", selection: $model.mode) {
                        ForEach(ConnectionMode.allCases) { Text($0.name).tag($0) }
                    }.disabled(model.isOn || state.busy)
                    Text(pathNote).font(.system(size: 12)).foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
    private var pathNote: String {
        if model.isOn { return "Turn filo off to change the audio path." }
        switch model.mode {
        case .format: return "Your player handles playback. The other paths are experiments."
        case .relay: return "Experiment. filo forwards your player's audio and needs recording permission."
        case .exclusive: return "Experiment. filo takes over your DAC. It needs BlackHole 2ch and recording permission."
        }
    }
    private func setting(_ title: String, note: String? = nil, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let note {
                    Text(note).font(.system(size: 12)).foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(palette.accent)
        }
    }
    private var about: some View {
        VStack(alignment: .leading, spacing: 12) {
            pageHeader("About filo")
            Text("filo sets your DAC to the sample rate of the music you play.")
                .font(.system(size: 17)).fixedSize(horizontal: false, vertical: true)
            Text("The name is Italian for thread.").foregroundStyle(palette.secondary)
            Spacer()
            Link("Guide and source code", destination: URL(string: "https://github.com/Audiofool934/filo")!)
            Text("Version \(model.appVersion)").foregroundStyle(palette.secondary)
        }.font(.system(size: 12))
    }
}

private struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        if #available(macOS 26.0, *) {
            let view = NSGlassEffectView()
            view.style = .regular; view.cornerRadius = 20
            return view
        }
        let view = NSVisualEffectView()
        view.material = .popover; view.blendingMode = .behindWindow; view.state = .active
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
/// Only two downsampled scenes stay decoded. Closed panels do not request artwork.
private enum SceneArtwork {
    static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 2; cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()
    static var icons: [MusicSource: NSImage] = [:]
    static func image(rate: Double?) -> NSImage? {
        let name: String
        switch rate ?? 48000 {
        case ...44100: name = "cd"
        case ...48000: name = "studio"
        case ...96000: name = "hifi"
        default: name = "reference"
        }
        if let cached = cache.object(forKey: name as NSString) { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Scenes"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 680,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let result = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        cache.setObject(result, forKey: name as NSString, cost: image.bytesPerRow * image.height)
        return result
    }
    static func appIcon(_ source: MusicSource) -> NSImage? {
        if let icon = icons[source] { return icon }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icons[source] = icon
        return icon
    }
}
