import Foundation

/// Turns an unordered set of pressed letters (a chord) into ranked word guesses.
///
/// SymSpell's symmetric-delete index assumes the letters arrive in order, which a chord
/// doesn't give you. Here every word is reduced to a 26-bit "which letters does it use"
/// mask, and a chord is matched by mask overlap. Scanning ~80k masks takes well under a
/// millisecond, so no index is needed. SymSpell's word-frequency list is still the most
/// useful part: it decides which of the many matching words is most likely.
struct Candidate {
    let word: String
    let score: Double
}

final class ChordEngine {
    struct Entry {
        let word: String
        let bytes: [UInt8]   // letter indexes 0...25
        let mask: UInt32
        let unique: Int
        let logFreq: Double
    }

    private(set) var entries: [Entry] = []
    private(set) var wordIndex: [String: Int] = [:]
    private(set) var source = "none"

    /// word -> raw count, and prev word -> next word -> count (SymSpell bigram list, if installed)
    private var counts: [String: Double] = [:]
    private(set) var bigrams: [String: [String: Double]] = [:]
    private var total: Double = 1
    var contextWeight = 1.0

    /// chord mask -> word -> times the user picked it
    var learned: [UInt32: [String: Int]] = [:]

    static func index(_ c: Character) -> Int? {
        guard let a = c.lowercased().first?.asciiValue, a >= 97, a <= 122 else { return nil }
        return Int(a - 97)
    }

    static func mask(_ letters: [Character]) -> UInt32 {
        letters.reduce(0) { m, c in Self.index(c).map { m | (1 << UInt32($0)) } ?? m }
    }

    /// Loads the first dictionary that exists. Lines are `word count` (SymSpell format)
    /// or a bare `word` per line.
    func load(paths: [String]) {
        for p in paths where FileManager.default.fileExists(atPath: p) {
            guard let text = try? String(contentsOfFile: p, encoding: .utf8) else { continue }
            load(text: text, hasCounts: !p.hasPrefix("/usr/share/dict"))
            source = p
            if !entries.isEmpty { return }
        }
    }

    func load(text: String, hasCounts: Bool) {
        var best: [String: Double] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first else { continue }
            let w = first.lowercased().replacingOccurrences(of: "\u{FEFF}", with: "")  // SymSpell file starts with a BOM
            guard w.count >= 2, w.count <= 20, w.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { continue }
            var lf: Double
            if hasCounts, parts.count > 1, let n = Double(parts[1]) {
                lf = log10(max(n, 1))
            } else {
                // No counts: guess that shorter words are more common, and boost a core list.
                lf = 4.0 - Double(w.count) * 0.15
            }
            if let r = Self.commonRank[w] { lf = max(lf, 10.0 - Double(r) * 0.02) }
            if lf > (best[w] ?? -.infinity) { best[w] = lf }
        }
        wordIndex = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($1.word, $0) })
        counts = best.mapValues { pow(10, $0) }
        total = counts.values.reduce(0, +)
        entries = best.map { w, lf in
            let b = w.utf8.map { $0 - 97 }
            let m = b.reduce(UInt32(0)) { $0 | (1 << UInt32($1)) }
            return Entry(word: w, bytes: b, mask: m, unique: m.nonzeroBitCount, logFreq: lf)
        }
    }

    /// Lines are `first second count`.
    func loadBigrams(path: String) {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        var b: [String: [String: Double]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            guard parts.count == 3, let n = Double(parts[2]) else { continue }
            let a = parts[0].lowercased().replacingOccurrences(of: "\u{FEFF}", with: "")
            b[a, default: [:]][parts[1].lowercased(), default: 0] += n
        }
        bigrams = b
        var right: [String: Double] = [:]
        var all = 0.0
        rowTotal = b.mapValues { row in
            var sum = 0.0
            for (w, c) in row { sum += c; right[w, default: 0] += c }
            all += sum
            return sum
        }
        colTotal = right
        pairTotal = max(all, 1)
    }

    func rowCount(_ w: String) -> Double? { rowTotal[w] }
    private var rowTotal: [String: Double] = [:], colTotal: [String: Double] = [:], pairTotal = 1.0

    /// How much more likely `word` is right after `prev` than in general, in log10 units, so it adds
    /// directly to the word's log frequency (turning P(word) into P(word | prev)). 0 when unknown.
    /// Uses totals from the pair list itself, since its counts aren't on the same scale as the word list.
    func contextScore(word: String, next: [String: Double]?, prevCount: Double) -> Double {
        guard let next, let c = next[word], prevCount > 0, let col = colTotal[word], col > 0 else { return 0 }
        let lift = c * pairTotal / (prevCount * col)
        return min(3, max(0, log10(lift)))
    }

    /// `pressed` is in key-down order; order is used only as a weak hint.
    /// `prev` is the word just before the cursor, if known.
    func lookup(_ pressed: [Character], prev: String? = nil, limit: Int = 6) -> [Candidate] {
        var order: [Int] = []
        var chord: UInt32 = 0
        for c in pressed {
            guard let i = Self.index(c), chord & (1 << UInt32(i)) == 0 else { continue }
            chord |= 1 << UInt32(i)
            order.append(i)
        }
        let n = order.count
        guard n >= 2 else { return [] }
        let maxExtras = n >= 4 ? 1 : 0       // tolerate one stray key on bigger chords
        let picks = learned[chord] ?? [:]
        let next = prev.flatMap { bigrams[$0] }
        let prevCount = prev.flatMap { rowTotal[$0] } ?? 0
        let strayLimit = n >= 4 ? maxExtras + 1 : maxExtras          // a slipped finger (key next to the right one) doesn't count as stray

        var scored: [(Double, Int)] = []
        scored.reserveCapacity(4096)
        for (k, e) in entries.enumerated() {
            var hits = (chord & e.mask).nonzeroBitCount
            var extras = n - hits
            if extras > strayLimit || hits < 2 { continue }
            var slips = 0
            if extras > 0 {
                var missing = e.mask & ~chord
                var stray = chord & ~e.mask
                while stray != 0 && missing != 0 {
                    let b = stray.trailingZeroBitCount
                    stray &= stray - 1
                    let near = Self.neighbors[b] & missing
                    if near != 0 { missing &= ~(near & (~near + 1)); slips += 1 }
                }
                hits += slips; extras -= slips
            }
            if extras > maxExtras { continue }

            let coverage = Double(hits) / Double(e.unique)
            var s = e.logFreq + 7.0 * coverage - 4.0 * Double(extras) - 2.5 * Double(slips)
            s += chord & (1 << UInt32(e.bytes[0])) != 0 ? 1.0 : -1.5          // first letter struck
            if chord & (1 << UInt32(e.bytes[e.bytes.count - 1])) != 0 { s += 0.5 } // last letter struck
            s += 0.2 * orderAgreement(order, e.bytes)   // press order barely matters in real chords
            if let c = picks[e.word] { s += 8.0 + log2(Double(c)) }
            if next != nil { s += contextWeight * contextScore(word: e.word, next: next, prevCount: prevCount) }
            scored.append((s, k))
        }
        scored.sort { $0.0 > $1.0 }
        return scored.prefix(limit).map { Candidate(word: entries[$0.1].word, score: $0.0) }
    }

    /// QWERTY neighbours of each letter, as masks: a key hit instead of its neighbour is a slip, not a stray.
    static let neighbors: [UInt32] = {
        let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map { Array($0) }
        var m = [UInt32](repeating: 0, count: 26)
        func pos(_ c: Character) -> (Int, Int)? {
            for (r, row) in rows.enumerated() { if let i = row.firstIndex(of: c) { return (r, i) } }
            return nil
        }
        for c in "abcdefghijklmnopqrstuvwxyz" {
            guard let (r, i) = pos(c) else { continue }
            var near: [Character] = []
            if i > 0 { near.append(rows[r][i - 1]) }
            if i + 1 < rows[r].count { near.append(rows[r][i + 1]) }
            for dr in [-1, 1] where r + dr >= 0 && r + dr < 3 {
                // rows are staggered: the keys above/below sit at i-1...i (upper) or i...i+1 (lower) roughly
                for j in (dr < 0 ? [i, i + 1] : [i - 1, i]) where j >= 0 && j < rows[r + dr].count { near.append(rows[r + dr][j]) }
            }
            for n in near { m[index(c)!] |= 1 << UInt32(index(n)!) }
        }
        return m
    }()

    /// +1 if the keys went down in the same order the letters appear in the word, -1 if reversed.
    private func orderAgreement(_ order: [Int], _ bytes: [UInt8]) -> Double {
        var pos = [Int](repeating: -1, count: order.count)
        for (j, i) in order.enumerated() {
            if let p = bytes.firstIndex(of: UInt8(i)) { pos[j] = p }
        }
        var agree = 0, total = 0
        for a in 0..<pos.count where pos[a] >= 0 {
            for b in (a + 1)..<pos.count where pos[b] >= 0 {
                total += 1
                agree += pos[a] < pos[b] ? 1 : -1
            }
        }
        return total == 0 ? 0 : Double(agree) / Double(total)
    }

    /// Adds a personal word: it's never "corrected" and chords can produce it.
    func addPersonal(_ word: String) {
        let w = word.lowercased()
        guard wordIndex[w] == nil, w.count >= 2, w.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return }
        let b = w.utf8.map { $0 - 97 }
        let m = b.reduce(UInt32(0)) { $0 | (1 << UInt32($1)) }
        wordIndex[w] = entries.count
        entries.append(Entry(word: w, bytes: b, mask: m, unique: m.nonzeroBitCount, logFreq: 7.5))
    }

    func learn(chord: UInt32, word: String) {
        learned[chord, default: [:]][word, default: 0] += 1
    }

    // Used only when no frequency list is installed.
    static let commonRank: [String: Int] = {
        let list = """
        the be to of and in that have it for not on with he as you do at this but his by from they we say her she \
        or an will my one all would there their what so up out if about who get which go me when make can like time \
        no just him know take people into year your good some could them see other than then now look only come its \
        over think also back after use two how our work first well way even new want because any these give day most \
        us is are was were been has had did said very through where much before right too mean old same tell boy \
        follow came show around form three small set put end does another large must big high such turn here why ask \
        went men read need land different home move try kind hand picture again change off play spell air away animal \
        house point page letter mother answer found study still learn should world thing life long great little man \
        woman child place number part found never last own while might next sound below saw something thought both few \
        those always looked often together asked going important until children side feet car mile night walk white \
        began grow took river four carry state once book hear stop without second later miss idea enough eat face watch \
        far really almost let above girl sometimes mountain cut young talk soon list song being leave family because
        """
        var d: [String: Int] = [:]
        for (i, w) in list.split(whereSeparator: { $0 == " " || $0 == "\n" }).enumerated() where d[String(w)] == nil {
            d[String(w)] = i
        }
        return d
    }()
}
