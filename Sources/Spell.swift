import Foundation

/// SymSpell's symmetric-delete spelling correction (github.com/wolfgarbe/SymSpell).
/// Every dictionary word is indexed under all the strings you get by deleting up to two letters
/// from its first 7 letters. A typo is looked up the same way, so candidates come from a few
/// dozen hash lookups instead of comparing against every word.
final class SpellChecker {
    let maxEdit = 2
    let prefixLength = 7
    private var keys: [UInt64] = []   // sorted delete hashes
    private var vals: [Int32] = []    // word index for each key
    private var words: [[UInt8]] = []

    init() {}

    init(words: [[UInt8]]) {
        self.words = words
        var pairs: [(UInt64, Int32)] = []
        pairs.reserveCapacity(words.count * 30)
        for (i, w) in words.enumerated() {
            for h in deletes(Array(w.prefix(prefixLength))) { pairs.append((h, Int32(i))) }
        }
        pairs.sort { $0.0 < $1.0 }
        keys = pairs.map(\.0)
        vals = pairs.map(\.1)
    }

    var isReady: Bool { !keys.isEmpty }

    /// Dictionary word indexes within `maxEdit` of `typed` (Damerau-Levenshtein), with their distance.
    func candidates(_ typed: [UInt8]) -> [(index: Int, distance: Int)] {
        var seen = Set<Int32>()
        var out: [(Int, Int)] = []
        for h in deletes(Array(typed.prefix(prefixLength))) {
            var lo = 0, hi = keys.count
            while lo < hi { let mid = (lo + hi) / 2; if keys[mid] < h { lo = mid + 1 } else { hi = mid } }
            while lo < keys.count, keys[lo] == h {
                let v = vals[lo]
                lo += 1
                guard seen.insert(v).inserted else { continue }
                let w = words[Int(v)]
                guard abs(w.count - typed.count) <= maxEdit else { continue }
                let d = Self.distance(typed, w, limit: maxEdit)
                if d <= maxEdit { out.append((Int(v), d)) }
            }
        }
        return out
    }

    /// The word itself plus every string with 1...maxEdit letters removed, as hashes.
    private func deletes(_ w: [UInt8]) -> Set<UInt64> {
        var out: Set<UInt64> = [Self.hash(w)]
        var frontier: Set<[UInt8]> = [w]
        for _ in 0..<maxEdit {
            var next = Set<[UInt8]>()
            for s in frontier where s.count > 1 {
                for i in 0..<s.count {
                    var t = s
                    t.remove(at: i)
                    if next.insert(t).inserted { out.insert(Self.hash(t)) }
                }
            }
            frontier = next
        }
        return out
    }

    private static func hash(_ s: [UInt8]) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h ^ UInt64(s.count)
    }

    /// Optimal string alignment distance (edits, plus swapping two neighbouring letters).
    static func distance(_ a: [UInt8], _ b: [UInt8], limit: Int) -> Int {
        if a == b { return 0 }
        let n = a.count, m = b.count
        if abs(n - m) > limit { return limit + 1 }
        var prev2 = [Int](repeating: 0, count: m + 1)
        var prev = Array(0...m)
        var cur = [Int](repeating: 0, count: m + 1)
        for i in 1...max(n, 1) where n > 0 {
            cur[0] = i
            var rowMin = cur[0]
            for j in 1...max(m, 1) where m > 0 {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                var v = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { v = min(v, prev2[j - 2] + 1) }
                cur[j] = v
                rowMin = min(rowMin, v)
            }
            if rowMin > limit { return limit + 1 }
            (prev2, prev, cur) = (prev, cur, prev2)
        }
        return n == 0 ? m : prev[m]
    }
}

extension ChordEngine {
    /// Builds the spelling index (a second or so); call off the main thread.
    /// Snapshot the words on the main thread, then build the index anywhere.
    func spellWords() -> [[UInt8]] { entries.map(\.bytes) }

    func isKnown(_ word: String) -> Bool { wordIndex[word] != nil }

    /// Best replacement for a misspelt word, or nil if it's a known word or nothing is close.
    /// Closer spellings win; among equally close ones, common words and words that fit after `prev` win.
    func correction(for word: String, prev: String?, using spell: SpellChecker) -> String? {
        let lower = word.lowercased()
        guard lower.count >= 3, !isKnown(lower), spell.isReady,
              lower.utf8.allSatisfy({ $0 >= 97 && $0 <= 122 }) else { return nil }
        let next = prev.flatMap { bigrams[$0] }
        let prevCount = prev.flatMap { rowCount($0) } ?? 0
        var best: (Double, String)?
        for (i, d) in spell.candidates(lower.utf8.map { $0 - 97 }) {
            let e = entries[i]
            let s = e.logFreq - 3.0 * Double(d)
                + contextScore(word: e.word, next: next, prevCount: prevCount)
            if s > (best?.0 ?? -.infinity) { best = (s, e.word) }
        }
        return best?.1
    }
}
