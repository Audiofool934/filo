import AppKit
import Combine
import FiloCore

/// The menu bar item: a click opens the card, and a right-click or Control-click opens a short menu.
final class StatusItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: 20)
    private let model: AppModel
    private let openCard: (AppModel.PanelPage) -> Void
    private var changes: AnyCancellable?
    var button: NSStatusBarButton? { item.button }

    init(model: AppModel, openCard: @escaping (AppModel.PanelPage) -> Void) {
        self.model = model; self.openCard = openCard
        super.init()
        button?.target = self; button?.action = #selector(clicked)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        update()
        // Published values change after this signal, so read them on the next turn.
        changes = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.update() }
    }
    func remove() { changes = nil; NSStatusBar.system.removeStatusItem(item) }

    private func update() {
        guard let button else { return }
        let status = model.status
        let needsAttention = status.tone == .caution || status.tone == .failed
        button.image = needsAttention ? MenuBarIcon.attention : MenuBarIcon.normal
        // The system's own dimming for an item that is off.
        button.appearsDisabled = !model.isOn && !needsAttention
        let rate = model.showsRate && model.snapshot.connected ? model.displayedOutput.map { rateLabel($0.rate) } : nil
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .small) + 1, weight: .regular)
        button.title = rate ?? ""
        button.imagePosition = rate == nil ? .imageOnly : .imageLeading
        item.length = rate == nil ? 20 : NSStatusItem.variableLength
        let summary = [status.label, model.displayedOutput.map { "\($0.name) at \(rateLabel($0.rate)) kHz" }]
            .compactMap { $0 }.joined(separator: "\n")
        if button.toolTip != summary { button.toolTip = summary }
        button.setAccessibilityLabel("filo, \(status.label)")
    }
    @objc private func clicked() {
        let event = NSApp.currentEvent
        guard event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true else { openCard(.main); return }
        let menu = NSMenu()
        menu.autoenablesItems = false; menu.delegate = self
        menu.addItem(withTitle: model.status.label, action: nil, keyEquivalent: "").isEnabled = false
        let canSwitch = !model.snapshot.busy && (model.isOn || (model.selectedOutput != nil && model.connectionRequirement == nil))
        add(model.isOn ? "Turn off" : "Turn on", #selector(toggle), to: menu).isEnabled = canSwitch
        menu.addItem(.separator())
        add("Open \(model.source.name)", #selector(openSource), to: menu)
        add("Settings…", #selector(openSettings), to: menu)
        menu.addItem(.separator())
        add("Quit filo", #selector(quit), to: menu)
        // Assigning the menu keeps the system's placement and highlight; menuDidClose gives clicks back to the card.
        item.menu = menu
        button?.performClick(nil)
    }
    @discardableResult private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }
    func menuDidClose(_ menu: NSMenu) { item.menu = nil }
    @objc private func toggle() { model.toggleConnection() }
    @objc private func openSource() { model.openSource() }
    @objc private func openSettings() { openCard(.settings) }
    @objc private func quit() { NSApp.terminate(nil) }
}
