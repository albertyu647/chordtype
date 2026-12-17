import Foundation
// Usage: chordtest <dict> [--bigrams file] chord | prev:chord ...
var a = Array(CommandLine.arguments.dropFirst())
let e = ChordEngine()
e.load(paths: [a.removeFirst()])
if a.first == "--bigrams" { a.removeFirst(); e.loadBigrams(path: a.removeFirst()) }
for w in (ProcessInfo.processInfo.environment["KEEP"] ?? "").split(separator: " ") { e.addPersonal(String(w)) }
print("loaded \(e.entries.count) words, \(e.bigrams.count) contexts")
for arg in a {
    let parts = arg.split(separator: ":").map(String.init)
    let prev = parts.count == 2 ? parts[0] : nil
    let chord = parts.last!
    let t = Date()
    let r = e.lookup(Array(chord), prev: prev)
    let us = Int(Date().timeIntervalSince(t) * 1_000_000)
    print(arg.padding(toLength: 14, withPad: " ", startingAt: 0), "→", r.map(\.word).joined(separator: " · "), "(\(us) µs)")
}
if let fixes = ProcessInfo.processInfo.environment["FIX"] {
    let t0 = Date()
    let sc = SpellChecker(words: e.spellWords())
    print("spell index built in \(Int(Date().timeIntervalSince(t0)*1000)) ms")
    for arg in fixes.split(separator: " ") {
        let parts = arg.split(separator: ":").map(String.init)
        let prev = parts.count == 2 ? parts[0] : nil
        let t = Date()
        let r = e.correction(for: parts.last!, prev: prev, using: sc) ?? "(unchanged)"
        print(String(arg).padding(toLength: 16, withPad: " ", startingAt: 0), "→", r, "(\(Int(Date().timeIntervalSince(t)*1_000_000)) µs)")
    }
}
