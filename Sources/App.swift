import Cocoa
import ApplicationServices

// MARK: - Persistence

enum Learned {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ChordType", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("learned.json")
    }
    static func load() -> [UInt32: [String: Int]] {
        guard let d = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: [String: Int]].self, from: d) else { return [:] }
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in UInt32(k).map { ($0, v) } })
    }
    static func save(_ l: [UInt32: [String: Int]]) {
        let raw = Dictionary(uniqueKeysWithValues: l.map { (String($0.key), $0.value) })
        if let d = try? JSONEncoder().encode(raw) { try? d.write(to: url) }
    }
}

// MARK: - HUD

/// Small floating strip at the bottom of the screen showing the pick and the alternatives.
final class HUD {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    private var hideGen = 0

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 34),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let bg = NSVisualEffectView()
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 9
        label.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
        ])
        panel.contentView = bg
    }

    /// One-line notice for automatic fixes.
    func note(_ text: String) {
        let s = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
        s.append(NSAttributedString(string: "    ⌫ undo", attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor]))
        present(s)
    }

    func show(_ c: [Candidate], _ index: Int) {
        guard !c.isEmpty else { panel.orderOut(nil); return }
        let s = NSMutableAttributedString()
        for (i, cand) in c.enumerated() {
            let attrs: [NSAttributedString.Key: Any] = i == index
                ? [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .bold), .foregroundColor: NSColor.labelColor]
                : [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
            s.append(NSAttributedString(string: (i == 0 ? "" : "  ") + cand.word, attributes: attrs))
        }
        s.append(NSAttributedString(string: "    ⇥ next  ⌫ undo",
                                    attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor]))
        present(s)
    }

    private func present(_ s: NSAttributedString) {
        label.attributedStringValue = s
        let w = min(s.size().width + 30, (NSScreen.main?.visibleFrame.width ?? 1200) - 80)
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrame(NSRect(x: screen.midX - w / 2, y: screen.minY + 60, width: w, height: 34), display: true)
        }
        panel.orderFrontRegardless()
        hideGen += 1
        let g = hideGen
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            if self?.hideGen == g { self?.panel.orderOut(nil) }
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: NSStatusItem!
    private let hud = HUD()
    private let typer = ChordTyper.shared
    private let defaults = UserDefaults.standard
    private var showHUD = true


    func applicationDidFinishLaunching(_ n: Notification) {
        defaults.register(defaults: ["minKeys": 2, "timing": 1, "showHUD": true, "spell": true, "ghost": true])
        typer.spellOn = defaults.bool(forKey: "spell")
        typer.ghostOn = defaults.bool(forKey: "ghost")
        typer.ignored = Ignored.load()
        typer.minKeys = defaults.integer(forKey: "minKeys")
        showHUD = defaults.bool(forKey: "showHUD")

        let support = Learned.url.deletingLastPathComponent().path
        typer.engine.load(paths: [
            support + "/words.txt",
            Bundle.main.path(forResource: "words", ofType: "txt") ?? "",
            "/usr/share/dict/words",
        ])
        for p in [support + "/bigrams.txt", Bundle.main.path(forResource: "bigrams", ofType: "txt") ?? ""]
        where FileManager.default.fileExists(atPath: p) { typer.engine.loadBigrams(path: p); break }
        typer.engine.learned = Learned.load()
        typer.onOutput = { [weak self] c, i in if self?.showHUD == true { self?.hud.show(c, i) } }
        typer.onNote = { [weak self] t in if self?.showHUD == true { self?.hud.note(t) } }
        for w in typer.ignored { typer.engine.addPersonal(w) }
        let words = typer.engine.spellWords()
        DispatchQueue.global(qos: .userInitiated).async {     // spelling index takes ~1 s to build
            let sc = SpellChecker(words: words)
            DispatchQueue.main.async { ChordTyper.shared.spell = sc; self.buildMenu() }
        }
        typer.ghost.refresh { [weak self] _ in self?.buildMenu() }

        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()
        startTap()
    }

    private var permTimer: Timer?
    private var ticks = 0

    /// Asks for each missing permission once (macOS shows its own prompt), then waits for all of them.
    private func startTap() {
        let ax = AXIsProcessTrusted(), listen = CGPreflightListenEventAccess(), post = CGPreflightPostEventAccess()
        if !listen { _ = CGRequestListenEventAccess() }           // Input Monitoring prompt
        if !ax {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)               // Accessibility prompt
        } else if !post { _ = CGRequestPostEventAccess() }
        permTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    private func tick() {
        let ax = AXIsProcessTrusted(), listen = CGPreflightListenEventAccess(), post = CGPreflightPostEventAccess()
        if typer.tap == nil, ax, listen { _ = typer.start(); buildMenu() }
        let live = typer.tap != nil && ax && listen
        // The practice page touches this file while it records; a stale one (page closed) is ignored.
        let pausedFile = Learned.url.deletingLastPathComponent().appendingPathComponent("paused").path
        let touched = (try? FileManager.default.attributesOfItem(atPath: pausedFile)[.modificationDate] as? Date) ?? nil
        typer.paused = touched.map { Date().timeIntervalSince($0) < 90 } ?? false
        status.button?.title = !live ? "⌨︎ needs permission" : (typer.paused ? "⌨︎ recording" : typer.enabled ? "⌨︎ chord" : "⌨︎ off")
        ticks += 1
        if ticks % 30 == 0 { let was = typer.ghost.isAvailable; typer.ghost.refresh { [weak self] ok in if ok != was { self?.buildMenu() } } }
        writeStatus("live=\(live) spell=\(typer.spell.isReady) ghost=\(typer.ghost.isAvailable) fixes=\(typer.fixes) ghostEdits=\(typer.ghostEdits) accessibility=\(ax) inputMonitoring=\(listen) post=\(post) enabled=\(typer.enabled) paused=\(typer.paused) "
                    + "words=\(typer.engine.entries.count) keysSeen=\(typer.keysSeen) chords=\(typer.chords) last=\(typer.lastChord)")
    }

    private func writeStatus(_ s: String) {
        try? s.write(to: Learned.url.deletingLastPathComponent().appendingPathComponent("status"), atomically: true, encoding: .utf8)
    }

    private func updateTitle() { tick() }

    private func buildMenu() {
        let m = NSMenu()
        let on = NSMenuItem(title: "Chording enabled", action: #selector(toggle), keyEquivalent: "")
        on.state = typer.enabled ? .on : .off
        m.addItem(on)
        m.addItem(.separator())

        let minMenu = NSMenu()
        for k in 2...5 {
            let it = NSMenuItem(title: "\(k) keys", action: #selector(setMin(_:)), keyEquivalent: "")
            it.tag = k
            it.state = typer.minKeys == k ? .on : .off
            minMenu.addItem(it)
        }
        let minItem = NSMenuItem(title: "Smallest chord", action: nil, keyEquivalent: "")
        minItem.submenu = minMenu
        m.addItem(minItem)


        let spellItem = NSMenuItem(title: typer.spell.isReady ? "Fix spelling as I type" : "Fix spelling as I type (loading…)",
                                   action: #selector(toggleSpell), keyEquivalent: "")
        spellItem.state = typer.spellOn ? .on : .off
        m.addItem(spellItem)
        let ghostItem = NSMenuItem(title: typer.ghost.isAvailable ? "Ghost grammar & punctuation (\(typer.ghost.model))"
                                                                 : "Ghost grammar & punctuation (needs Ollama \(typer.ghost.model))",
                                   action: #selector(toggleGhost), keyEquivalent: "")
        ghostItem.state = typer.ghostOn && typer.ghost.isAvailable ? .on : .off
        m.addItem(ghostItem)
        if !typer.ignored.isEmpty {
            m.addItem(NSMenuItem(title: "Forget \(typer.ignored.count) personal words", action: #selector(forgetIgnored), keyEquivalent: ""))
        }

        let hudItem = NSMenuItem(title: "Show suggestions", action: #selector(toggleHUD), keyEquivalent: "")
        hudItem.state = showHUD ? .on : .off
        m.addItem(hudItem)
        m.addItem(.separator())

        let dict = NSMenuItem(title: "Dictionary: \(typer.engine.entries.count) words, \(typer.engine.bigrams.count) contexts (\((typer.engine.source as NSString).lastPathComponent))",
                              action: nil, keyEquivalent: "")
        dict.isEnabled = false
        m.addItem(dict)
        m.addItem(NSMenuItem(title: "Forget learned picks", action: #selector(forget), keyEquivalent: ""))
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for it in m.items where it.action != nil && it.action != #selector(NSApplication.terminate(_:)) { it.target = self }
        for sub in [minMenu] { for it in sub.items { it.target = self } }
        status.menu = m
    }


    @objc private func toggle() { typer.enabled.toggle(); updateTitle(); buildMenu() }
    @objc private func toggleHUD() { showHUD.toggle(); defaults.set(showHUD, forKey: "showHUD"); buildMenu() }
    @objc private func setMin(_ s: NSMenuItem) { typer.minKeys = s.tag; defaults.set(s.tag, forKey: "minKeys"); buildMenu() }
    @objc private func toggleSpell() { typer.spellOn.toggle(); defaults.set(typer.spellOn, forKey: "spell"); buildMenu() }
    @objc private func toggleGhost() { typer.ghostOn.toggle(); defaults.set(typer.ghostOn, forKey: "ghost"); buildMenu() }
    @objc private func forgetIgnored() { typer.ignored = []; Ignored.save([]); buildMenu() }
    @objc private func forget() { typer.engine.learned = [:]; Learned.save([:]) }
}

@main
struct Main {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
