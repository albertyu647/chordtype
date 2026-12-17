import Foundation

/// Grammar and punctuation fixes from a small language model running locally in Ollama.
/// Nothing leaves the Mac: requests go to Ollama on localhost only.
final class Ghost {
    var model = "qwen3.5:2b"
    private(set) var isAvailable = false
    private let endpoint = URL(string: "http://127.0.0.1:11434")!

    static let instructions = """
    You fix typing. Correct spelling, grammar, capitalization and punctuation in the text the user sends. \
    Keep their exact words, meaning, tone and slang wherever possible. Do not rephrase, add, remove, \
    explain or answer anything. If the text is already correct, return it unchanged. \
    Output only the corrected text.
    """

    /// Checks whether Ollama is running and has the model.
    func refresh(_ done: @escaping (Bool) -> Void = { _ in }) {
        var req = URLRequest(url: endpoint.appendingPathComponent("api/tags"))
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { [self] data, _, _ in
            let names = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["models"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String } ?? []
            let ok = names.contains(model) || names.contains(model + ":latest")
            DispatchQueue.main.async {
                if ok && !self.isAvailable { self.correct("warm up") { _ in } }   // first load takes ~7 s; do it now
                self.isAvailable = ok
                done(ok)
            }
        }.resume()
    }

    func correct(_ text: String, _ done: @escaping (String?) -> Void) {
        var req = URLRequest(url: endpoint.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "model": model, "stream": false, "think": false, "keep_alive": "30m",
            "options": ["temperature": 0, "num_predict": 200],
            "messages": [["role": "system", "content": Self.instructions], ["role": "user", "content": text]],
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let msg = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["message"] as? [String: Any])?["content"] as? String
            var out = msg?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let o = out, o.count >= 2, o.first == "\"", o.last == "\"" { out = String(o.dropFirst().dropLast()) }
            DispatchQueue.main.async { done(out) }
        }.resume()
    }

    /// Rejects answers that rewrote too much (the model answering or rephrasing instead of fixing).
    static func plausible(_ a: String, _ b: String) -> Bool {
        if b.isEmpty || b.contains("\n") { return false }
        let wa = a.split(separator: " "), wb = b.split(separator: " ")
        if wa.count != wb.count { return false }   // fix words in place; adding or dropping words changes what was said
        // Don't let it capitalise words mid-sentence ("wow" -> "WoW"): only the first word of a sentence may change case.
        if wa.count == wb.count {
            for i in 1..<max(1, wa.count) where wa[i] != wb[i] && wa[i].lowercased() == wb[i].lowercased() {
                if !(wa[i - 1].last.map { ".!?".contains($0) } ?? false) { return false }
            }
        }
        let x = Array(a.lowercased().utf8), y = Array(b.lowercased().utf8)
        return levenshtein(x, y) <= max(4, x.count * 3 / 10)
    }

    private static func levenshtein(_ a: [UInt8], _ b: [UInt8]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = prev
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}
