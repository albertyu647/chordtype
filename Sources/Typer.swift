import Cocoa
import Carbon

private let kMagic: Int64 = 0x43484F52          // tags events we post so our own tap ignores them
private let kTab: UInt16 = 48, kDelete: UInt16 = 51

/// Apps where text isn't prose (terminals, code editors): chords still work, but nothing is auto-corrected.
private let noFixApps: Set<String> = [
    "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
    "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.apple.dt.Xcode", "dev.zed.Zed",
    "com.jetbrains.intellij", "com.sublimetext.4", "net.kovidgoyal.kitty", "io.alacritty",
]

/// Sits in a keyboard event tap and does three things:
/// 1. Chords: letters pressed together become a word (letters typed one by one pass through).
/// 2. Spelling: when a word ends (space or punctuation), a misspelt word is swapped for SymSpell's best guess.
/// 3. Ghost: after a short pause, a local language model fixes grammar and punctuation in the recent text.
/// Backspace straight after any automatic change puts back what was there.
final class ChordTyper {
    static let shared = ChordTyper()

    let engine = ChordEngine()
    var spell = SpellChecker()
    let ghost = Ghost()
    var enabled = true
    var paused = false                      // set while the practice page records raw typing
    var spellOn = true
    var ghostOn = true
    var minKeys = 2
    // Chord shape, measured from practice data (normal typing vs chords, Dec 17):
    // a chord keeps 3+ keys held at once for a while; rolled typing never does.
    var holdTogether: TimeInterval = 0.060  // 3+ keys all down at once for this long...
    var releaseSpread: TimeInterval = 0.060 // ...or every key down before the first comes up, released within this
    var twoKeySpread: TimeInterval = 0.025  // 2-key chords: both down this close together (and not already a word)
    var twoKeyHold: TimeInterval = 0.060    // and held together this long
    var ghostPause: TimeInterval = 1.2
    var ignored: Set<String> = []           // personal dictionary: words the user kept; never touch them again
    var onOutput: ((_ candidates: [Candidate], _ index: Int) -> Void)?
    var onNote: ((String) -> Void)?

    fileprivate(set) var tap: CFMachPort?
    var keysSeen = 0, chords = 0, fixes = 0, ghostEdits = 0, lastChord = "-"

    /// Letters pass straight through as they're typed. A group is every letter pressed until all keys
    /// are up again; if it turns out to be chord-shaped, its letters are deleted and the word typed instead.
    fileprivate struct Press {
        let code: UInt16
        let ch: Character
        let time: TimeInterval
        var upTime: TimeInterval?
        let shift: Bool
    }
    private var group: [Press] = []
    private var groupValid = true          // false once something else (Backspace, space, a click) broke in
    private var groupAtWordStart = true    // chords only count at the start of a word...
    private var groupPrefix = ""           // ...or right after a whole word typed without its space ("the" + chord)

    /// A chord the user just undid. If they then get the word another way (a second chord, or typing it),
    /// that word is what they meant: remember it for this letter set.
    private var undone: (mask: UInt32, time: TimeInterval)?
    private var teach: (mask: UInt32, word: String)?

    /// What we believe sits just left of the cursor, typed since the cursor last jumped.
    /// Emptied on clicks, arrows, Return and shortcuts, since we can no longer be sure.
    private(set) var run = ""

    private struct Output { let chord: UInt32; let candidates: [Candidate]; var index: Int; var typed: Int; let capital: Bool }
    private var last: Output?

    /// The latest automatic change, so an immediate Backspace can revert it.
    private struct Change { let removed: String; let inserted: String; let ignoreWord: String? }
    private var lastChange: Change?

    /// The latest spelling fix and where its word started in `run`. If the user deletes back over it
    /// and types the original word again in the same spot, they meant it: keep it and remember it.
    private struct RecentFix { let original: String; let start: Int }
    private var recentFix: RecentFix?

    private var ghostGen = 0
    private var ghostChecked = ""
    private let src = CGEventSource(stateID: .privateState)

    // MARK: event handling

    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == kMagic { return Unmanaged.passUnretained(event) }
        guard enabled, !paused else { return Unmanaged.passUnretained(event) }
        if type == .leftMouseDown || type == .rightMouseDown {
            finishOutput(); forgetRun()
            if !group.isEmpty { groupValid = false }
            EventLog.log("click", [:])
            return Unmanaged.passUnretained(event)
        }

        let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let now = ProcessInfo.processInfo.systemUptime
        if type == .keyDown || type == .keyUp {
            EventLog.key(type == .keyDown, code: code, ch: typedString(event), flags: event.flags,
                         repeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        }

        switch type {
        case .keyDown:
            keysSeen += 1
            ghostGen += 1     // any key cancels a pending ghost pass
            let shortcut = !event.flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

            if !shortcut, let ch = letter(event) {
                if isRepeat {       // auto-repeat while chording would add stray letters
                    return group.filter({ $0.upTime == nil }).count >= 2 ? nil : Unmanaged.passUnretained(event)
                }
                finishOutput()
                lastChange = nil
                if group.isEmpty || group.allSatisfy({ $0.upTime != nil }) {
                    group = []; groupValid = true; groupPrefix = currentWord(); groupAtWordStart = groupPrefix.isEmpty
                }
                group.append(Press(code: code, ch: ch, time: now, upTime: nil, shift: event.flags.contains(.maskShift)))
                appendRun(String(ch))
                scheduleGhost()
                return Unmanaged.passUnretained(event)
            }

            if !group.isEmpty { groupValid = false }
            if !shortcut, !isRepeat {
                if last != nil, code == kTab { cycle(); return nil }
                if last != nil, code == kDelete { undoChord(); return nil }
                if lastChange != nil, code == kDelete { revertChange(); return nil }
            }
            finishOutput()
            lastChange = nil
            return noteKey(event, code: code, shortcut: shortcut) ? nil : Unmanaged.passUnretained(event)

        case .keyUp:
            if let i = group.lastIndex(where: { $0.code == code && $0.upTime == nil }) {
                group[i].upTime = now
                if group.allSatisfy({ $0.upTime != nil }) { groupDone() }
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func letter(_ e: CGEvent) -> Character? {
        guard let s = typedString(e), s.count == 1, let c = s.first, ChordEngine.index(c) != nil else { return nil }
        return c
    }

    private func typedString(_ e: CGEvent) -> String? {
        var len = 0
        var chars = [UniChar](repeating: 0, count: 4)
        e.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &len, unicodeString: &chars)
        return len > 0 ? String(utf16CodeUnits: chars, count: len) : nil
    }

    // MARK: chords

    /// All keys are up: decide whether that was a chord.
    private func groupDone() {
        let g = group
        group = []
        guard g.count >= 2 else { return }
        let shaped = chordShaped(g)
        // A chord straight after a finished word, with no space typed between them, still counts.
        let afterWord = !groupAtWordStart && g.count >= 3 && groupPrefix.count >= 2 && engine.isKnown(groupPrefix.lowercased())
        let ok = shaped && groupValid && (groupAtWordStart || afterWord) && g.count >= minKeys
        if ok, chord(g, space: afterWord) { EventLog.group(g, chord: true, note: lastChord); return }
        EventLog.group(g, chord: false, note: shaped ? (groupValid ? (groupAtWordStart ? "noWord" : "midWord") : "interrupted") : "")
    }

    private func chordShaped(_ g: [Press]) -> Bool {
        let downs = g.map(\.time).sorted(), ups = g.compactMap(\.upTime).sorted()
        guard ups.count == g.count else { return false }
        let overlap = ups[0] - downs[downs.count - 1]
        if g.count == 2 {
            // Two keys that already spell a word ("on", "in") were typed, not chorded.
            if engine.isKnown(String(g.map(\.ch)).lowercased()) { return false }
            return downs[1] - downs[0] <= twoKeySpread && overlap >= twoKeyHold
        }
        if overlap >= -0.005 && ups[ups.count - 1] - ups[0] <= releaseSpread { return true }
        return longestHeld(g, atLeast: 3) >= holdTogether
    }

    /// Longest stretch during which at least `k` keys of the group were down together.
    private func longestHeld(_ g: [Press], atLeast k: Int) -> TimeInterval {
        var edges: [(TimeInterval, Int)] = g.map { ($0.time, 1) }
        for p in g { if let u = p.upTime { edges.append((u, -1)) } }
        edges.sort { a, b in a.0 != b.0 ? a.0 < b.0 : a.1 < b.1 }
        var held = 0, start: TimeInterval?, best: TimeInterval = 0
        for (t, d) in edges {
            held += d
            if held >= k, start == nil { start = t }
            if held < k, let s = start { best = max(best, t - s); start = nil }
        }
        return best
    }

    private func chord(_ g: [Press], space: Bool = false) -> Bool {
        let letters = g.map(\.ch)
        guard String(run.suffix(g.count)) == String(letters) else { return false }   // text changed under us
        let typedRun = run
        run.removeLast(g.count)
        let prev = space ? groupPrefix.lowercased() : previousWord()
        run = typedRun
        let candidates = engine.lookup(letters, prev: prev)
        guard !candidates.isEmpty else { return false }
        deleteText(g.count)
        if space { typeText(" ") }
        let mask = ChordEngine.mask(letters)
        if let u = undone, ProcessInfo.processInfo.systemUptime - u.time < 10, u.mask != mask {
            teach = (u.mask, candidates[0].word)    // confirmed in finishOutput if they keep it
        }
        undone = nil
        chords += 1
        lastChord = String(letters) + ">" + candidates[0].word
        last = Output(chord: ChordEngine.mask(letters), candidates: candidates, index: 0, typed: 0, capital: g.contains { $0.shift })
        emit()
        return true
    }

    private func emit() {
        guard var o = last else { return }
        var w = o.candidates[o.index].word
        if o.capital { w = w.prefix(1).uppercased() + w.dropFirst() }
        typeText(w + " ")
        EventLog.log("out", ["word": w, "index": o.index, "cands": o.candidates.prefix(8).map(\.word), "before": String(run.dropLast(w.count + 1).suffix(60))])
        o.typed = w.count + 1
        last = o
        onOutput?(o.candidates, o.index)
        scheduleGhost()
    }

    private func cycle() {
        guard var o = last else { return }
        deleteText(o.typed)
        EventLog.log("cycle", ["from": o.candidates[o.index].word])
        o.index = (o.index + 1) % o.candidates.count
        last = o
        emit()
    }

    private func undoChord() {
        guard let o = last else { return }
        EventLog.log("undoChord", ["word": o.candidates[o.index].word, "cands": o.candidates.prefix(8).map(\.word)])
        deleteText(o.typed)
        last = nil
        teach = nil
        undone = (o.chord, ProcessInfo.processInfo.systemUptime)
        onOutput?([], 0)
    }

    /// The user moved on; if they cycled to a different word, remember it for next time.
    private func finishOutput() {
        guard let o = last else { return }
        last = nil
        if let t = teach { teach = nil; learnFromRedo(t.mask, o.candidates[o.index].word) }
        if o.index > 0 {
            engine.learn(chord: o.chord, word: o.candidates[o.index].word)
            Learned.save(engine.learned)
        }
    }

    // MARK: the text left of the cursor

    private func appendRun(_ s: String) {
        run += s
        if run.count > 4000 { run.removeFirst(run.count - 3000) }
    }

    private func forgetRun() { run = ""; ghostChecked = ""; lastChange = nil; recentFix = nil; ghostGen += 1 }

    private static func isWordChar(_ c: Character) -> Bool { c.isLetter || c == "'" }

    private func currentWord() -> String { String(run.reversed().prefix(while: Self.isWordChar).reversed()) }

    /// The word before the one being typed, if only a single space separates them.
    private func previousWord(before end: String.Index? = nil) -> String? {
        var head = run[..<(end ?? run.index(run.endIndex, offsetBy: -currentWord().count))]
        guard head.last == " " else { return nil }
        head.removeLast()
        let w = String(head.reversed().prefix(while: Self.isWordChar).reversed()).lowercased()
        return w.isEmpty ? nil : w
    }

    /// Tracks a non-letter key. Returns true if we swallowed it (because we typed it ourselves).
    private func noteKey(_ e: CGEvent, code: UInt16, shortcut: Bool) -> Bool {
        if shortcut { forgetRun(); return false }
        if code == kDelete {
            if run.isEmpty { forgetRun() } else { run.removeLast() }
            return false
        }
        guard let s = typedString(e), s.count == 1, let scalar = s.unicodeScalars.first,
              scalar.value >= 0x20, scalar.value != 0x7F, !(0xF700...0xF8FF).contains(scalar.value) else {
            forgetRun()          // Return, Tab, arrows, Esc, function keys: the cursor may have moved
            return false
        }
        if " .,!?;:)\"".contains(s), let u = undone {
            undone = nil
            if ProcessInfo.processInfo.systemUptime - u.time < 15 { learnFromRedo(u.mask, currentWord().lowercased()) }
        }
        if " .,!?;:)\"".contains(s), retypedAfterFix() {
            appendRun(s)
            scheduleGhost()
            return false
        }
        if " .,!?;:)\"".contains(s), let fix = spellingFix() {
            recentFix = RecentFix(original: fix.word, start: run.count - fix.word.count)
            deleteText(fix.word.count)
            typeText(fix.replacement + s)
            lastChange = Change(removed: fix.word + s, inserted: fix.replacement + s, ignoreWord: fix.word.lowercased())
            fixes += 1
            EventLog.log("fix", ["from": fix.word, "to": fix.replacement, "prev": previousWord() ?? ""])
            onNote?("\(fix.word) → \(fix.replacement)")
            scheduleGhost()
            return true
        }
        appendRun(s)
        scheduleGhost()
        return false
    }

    private var fixesAllowed: Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return true }
        return !noFixApps.contains(id)
    }

    /// A correction for the word just finished, unless it looks deliberate (a name, an acronym, a word the user kept).
    private func spellingFix() -> (word: String, replacement: String)? {
        guard spellOn, fixesAllowed else { return nil }
        let w = currentWord()
        guard w.count >= 3, !w.contains("'"), !ignored.contains(w.lowercased()) else { return nil }
        let uppers = w.filter(\.isUppercase).count
        let prev = previousWord()
        if uppers > 1 { return nil }                                        // ACRONYM or camelCase
        if uppers == 1 && !(w.first!.isUppercase && prev == nil) { return nil } // Capitalised mid-sentence: likely a name
        guard var r = engine.correction(for: w, prev: prev, using: spell) else { return nil }
        if w.first!.isUppercase { r = r.prefix(1).uppercased() + r.dropFirst() }
        return r == w ? nil : (w, r)
    }

    /// True when the word just finished is the one we last corrected, retyped by hand where it was.
    private func retypedAfterFix() -> Bool {
        guard let f = recentFix else { return false }
        let w = currentWord()
        let start = run.count - w.count
        if start > f.start { recentFix = nil; return false }   // moved on to a later word
        guard start == f.start, w.lowercased() == f.original.lowercased() else { return false }
        recentFix = nil
        keep(w)
        return true
    }

    /// The user undid a chord and then produced `word` instead: if the chord's letters fit that word, learn it.
    private func learnFromRedo(_ mask: UInt32, _ word: String) {
        guard word.count >= 2, let wm = Optional(ChordEngine.mask(Array(word))), mask & ~wm == 0 || (mask & ~wm).nonzeroBitCount <= 1 && mask.nonzeroBitCount >= 4 else { return }
        engine.learn(chord: mask, word: word)
        Learned.save(engine.learned)
        EventLog.log("learn", ["mask": Int(mask), "word": word])
        onNote?("learned that chord as “\(word)”")
    }

    /// Adds a word to the personal dictionary.
    private func keep(_ word: String) {
        let w = word.lowercased()
        guard !ignored.contains(w) else { return }
        ignored.insert(w)
        Ignored.save(ignored)
        EventLog.log("keep", ["word": w])
        engine.addPersonal(w)
        onNote?("added “\(word)” to your dictionary")
    }

    private func revertChange() {
        guard let c = lastChange else { return }
        lastChange = nil
        EventLog.log("revert", ["removed": c.removed, "inserted": c.inserted])
        deleteText(c.inserted.count)
        typeText(c.removed)
        recentFix = nil
        if let w = c.ignoreWord { keep(w) } else { onNote?("undid grammar fix") }
    }

    // MARK: ghost (grammar + punctuation)

    private func scheduleGhost() {
        guard ghostOn, ghost.isAvailable else { return }
        ghostGen += 1
        let g = ghostGen
        DispatchQueue.main.asyncAfter(deadline: .now() + ghostPause) { [self] in
            if g == ghostGen { runGhost(g) }
        }
    }

    /// Sends the current sentence or two to the model and, if the user is still paused when the
    /// answer comes back, rewrites only the part that changed.
    private func runGhost(_ g: Int) {
        guard fixesAllowed else { return }
        let segment = Self.recentSentences(run)
        guard segment.split(separator: " ").count >= 3, segment != ghostChecked else { return }
        let snapshot = run
        ghost.correct(segment) { [self] fixed in
            guard g == ghostGen, run == snapshot, let fixed else {
                EventLog.log("ghostStale", ["before": segment, "after": fixed ?? ""]); return
            }
            ghostChecked = segment
            var out = fixed
            if segment.hasSuffix(" ") && !out.hasSuffix(" ") { out += " " }   // models drop trailing spaces
            guard out != segment else { return }
            guard Ghost.plausible(segment, out), keepsPersonalWords(segment, out) else {
                EventLog.log("ghostReject", ["before": segment, "after": out]); return
            }
            EventLog.log("ghost", ["before": segment, "after": out])
            let common = zip(segment, out).prefix(while: { $0 == $1 }).count
            let removed = String(segment.dropFirst(common)), inserted = String(out.dropFirst(common))
            deleteText(removed.count)
            typeText(inserted)
            ghostChecked = String(run.suffix(out.count))
            lastChange = Change(removed: removed, inserted: inserted, ignoreWord: nil)
            ghostEdits += 1
            onNote?("✎ " + out.trimmingCharacters(in: .whitespaces))
        }
    }

    /// The model doesn't know the personal dictionary, so drop any answer that changes one of those words.
    private func keepsPersonalWords(_ before: String, _ after: String) -> Bool {
        let words = { (s: String) in s.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init) }
        let afterWords = Set(words(after))
        return words(before).allSatisfy { !ignored.contains($0) || afterWords.contains($0) }
    }

    /// The last one or two sentences of `text`, at most ~300 characters, cut at a word boundary.
    static func recentSentences(_ text: String) -> String {
        var t = Substring(text.suffix(300))
        if t.count < text.count, let sp = t.firstIndex(of: " ") { t = t[t.index(after: sp)...] }
        let enders = t.indices.filter { ".!?".contains(t[$0]) && t.index(after: $0) < t.endIndex && t[t.index(after: $0)] == " " }
        if enders.count >= 2 { t = t[t.index(enders[enders.count - 2], offsetBy: 2)...] }
        return String(t)
    }

    // MARK: posting

    private func post(_ e: CGEvent) {
        e.setIntegerValueField(.eventSourceUserData, value: kMagic)
        e.post(tap: .cgSessionEventTap)
    }

    private func typeText(_ s: String) {
        appendRun(s)
        let units = Array(s.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                post(e)
            }
            i += 16
        }
    }

    private func deleteText(_ n: Int) {
        run.removeLast(min(n, run.count))
        for _ in 0..<n {
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kDelete), keyDown: down) else { continue }
                e.flags = []
                post(e)
            }
        }
    }

    // MARK: tap setup

    func start() -> Bool {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, _ in ChordTyper.shared.handle(type, event) },
            userInfo: nil
        ) else { return false }
        tap = t
        let rl = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), rl, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }
}

enum Ignored {
    static var url: URL { Learned.url.deletingLastPathComponent().appendingPathComponent("ignored.json") }
    static func load() -> Set<String> {
        guard let d = try? Data(contentsOf: url), let a = try? JSONDecoder().decode([String].self, from: d) else { return [] }
        return Set(a)
    }
    static func save(_ s: Set<String>) {
        if let d = try? JSONEncoder().encode(s.sorted()) { try? d.write(to: url) }
    }
}

/// Development log: every key (except in password fields) and every decision the app makes,
/// one JSON object per line, so real sessions can be replayed and mistakes found afterwards.
/// Stays on this Mac: ~/Library/Application Support/ChordType/events.jsonl
enum EventLog {
    static let url = Learned.url.deletingLastPathComponent().appendingPathComponent("events.jsonl")
    private static var handle: FileHandle?
    private static var lastApp = ""

    static func log(_ e: String, _ fields: [String: Any]) {
        var o = fields
        o["e"] = e
        o["t"] = Int(Date().timeIntervalSince1970 * 1000)
        write(o)
    }

    static func key(_ down: Bool, code: UInt16, ch: String?, flags: CGEventFlags, repeat r: Bool) {
        if IsSecureEventInputEnabled() { return }       // password field: don't record
        let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        if app != lastApp { lastApp = app; log("app", ["id": app]) }
        var o: [String: Any] = ["c": Int(code)]
        if let ch, let sc = ch.unicodeScalars.first, sc.value >= 0x20, sc.value != 0x7F, !(0xF700...0xF8FF).contains(sc.value) { o["k"] = ch }
        var m = ""
        if flags.contains(.maskShift) { m += "s" }
        if flags.contains(.maskCommand) { m += "c" }
        if flags.contains(.maskControl) { m += "t" }
        if flags.contains(.maskAlternate) { m += "a" }
        if !m.isEmpty { o["m"] = m }
        if r { o["r"] = 1 }
        log(down ? "d" : "u", o)
    }

    fileprivate static func group(_ g: [ChordTyper.Press], chord: Bool, note: String) {
        guard let t0 = g.first?.time else { return }
        let keys = g.map { p -> [String: Any] in
            var d: [String: Any] = ["k": String(p.ch), "d": Int((p.time - t0) * 1000)]
            if let u = p.upTime { d["u"] = Int((u - t0) * 1000) }
            return d
        }
        log("group", ["chord": chord, "note": note, "keys": keys])
    }

    private static func write(_ o: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: o) else { return }
        if handle == nil {
            if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
        }
        handle?.write(data + Data([10]))
    }
}
