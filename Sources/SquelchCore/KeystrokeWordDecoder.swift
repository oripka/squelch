import Foundation

/// Whole-line word decoder for the keystroke attacker: reads a run of clicks as words from the built-in
/// German/English word list wherever the sound allows it, and as the letters it heard where it does not.
///
/// This is the one part of the attacker with built-in language. It never replaces the sound-only guess on
/// its own authority: the live view lets it compete with the other settings on keys already revealed.
///
/// Method (after the word decoder in the keytremor report): a dynamic program over the line. At every
/// position either a non-letter key follows (space, digit, punctuation, Return), or a word of length n
/// starts. A listed word scores the sum of its letters' sound log-probabilities plus `wordWeight` times
/// its log prior; the letters the sound model heard are always a candidate too, at `unlistedPenalty` per
/// letter. The last word of the line may be the beginning of a listed word, because it may be unfinished.
///
/// How hard it pushes towards listed words is the per-letter penalty for an unlisted one, and that is a
/// real trade-off. Simulated with real recorded clicks, characters right (sound only, `careful`, `strong`):
///
///     English course text        61%   67%   72.5%
///     German course text         59%   69%   76%
///     unrelated English text     60%   66%   69%
///     30% of words mistyped      61%   66%   68%
///     random letters             55%   53%   35%
///     one key repeated           57%   54%   35%
///
/// So `strong` rewrites what is not a word into words, and both settings compete live.
public final class KeystrokeWordDecoder: @unchecked Sendable {
    public static let shared = KeystrokeWordDecoder()

    /// Best in simulation: sound flattened by 4, half weight on the word prior.
    public static let temperature = 4.0
    static let wordWeight = 0.5
    /// Penalty per letter of a word that is not in the list (already times `wordWeight`).
    public enum Strength: Double, Sendable {
        case careful = -1.25
        case strong = -2.5
    }
    static let doubleSpacePenalty = -3.0
    static let maxWordLength = 18

    /// Listed words by length: letters as 0...25 in one flat array, and each word's weighted log prior.
    private struct Bucket {
        var letters: [UInt8] = []
        var prior: [Double] = []
    }
    private let buckets: [Bucket]
    /// Best weighted log prior of any listed word starting with this prefix.
    private let prefixPrior: [String: Double]

    private init() {
        var b = [Bucket](repeating: Bucket(), count: Self.maxWordLength + 1)
        var prefixes: [String: Double] = [:]
        let a = UInt8(ascii: "a"), z = UInt8(ascii: "z")
        for line in KeystrokeLanguageData.words.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 2, let cost = Double(parts[1]) else { continue }
            let word = Array(parts[0].utf8)
            guard !word.isEmpty, word.count <= Self.maxWordLength, word.allSatisfy({ $0 >= a && $0 <= z }) else { continue }
            // The list stores a cost in eighths of a bit.
            let prior = Self.wordWeight * (-cost / 8.0 * log(2.0))
            b[word.count].letters.append(contentsOf: word.map { $0 - a })
            b[word.count].prior.append(prior)
            var prefix = ""
            for ch in parts[0].dropLast() {
                prefix.append(ch)
                if prior > (prefixes[prefix] ?? -.infinity) { prefixes[prefix] = prior }
            }
        }
        // Most likely words first, so a scan can stop once no later word can win.
        for n in b.indices where !b[n].prior.isEmpty {
            let order = b[n].prior.indices.sorted { b[n].prior[$0] > b[n].prior[$1] }
            var sorted = Bucket()
            sorted.letters.reserveCapacity(b[n].letters.count)
            for w in order {
                sorted.letters.append(contentsOf: b[n].letters[(w * n)..<(w * n + n)])
                sorted.prior.append(b[n].prior[w])
            }
            b[n] = sorted
        }
        buckets = b
        prefixPrior = prefixes
    }

    /// Decodes a run of clicks. Each click's candidates should be every key the sound model knows, with
    /// log-probabilities at temperature 1. Returns one label per click (empty for a click without candidates).
    public func decode(_ clicks: [[KeystrokeLanguageModel.Candidate]], strength: Strength = .careful) -> [String] {
        decode(clicks, strengths: [strength])[0]
    }

    /// Several strengths at once share the search for listed words, which is most of the work.
    public func decode(_ clicks: [[KeystrokeLanguageModel.Candidate]], strengths: [Strength]) -> [[String]] {
        let m = clicks.count
        guard m > 0 else { return strengths.map { _ in [] } }
        let floor = -30.0

        // Per position: sound log-probability of each letter a–z, the best letter of any alphabet (for
        // unlisted words), the best non-letter key, and the space.
        var letter = [Double](repeating: floor, count: m * 26)
        var topLetter = [String](repeating: "", count: m)
        var topLetterLP = [Double](repeating: floor, count: m)
        var other = [String](repeating: "", count: m)
        var otherLP = [Double](repeating: floor, count: m)
        var spaceLP = [Double](repeating: floor, count: m)
        var empty = [Bool](repeating: false, count: m)
        for (i, cands) in clicks.enumerated() {
            if cands.isEmpty { empty[i] = true; continue }
            for c in cands {
                let lp = max(floor, c.logp / Self.temperature)
                guard let ch = c.label.first, c.label.count == 1 else { continue }
                if ch.isLetter {
                    if let ascii = ch.asciiValue, ascii >= 97, ascii <= 122 { letter[i * 26 + Int(ascii) - 97] = lp }
                    if lp > topLetterLP[i] { topLetterLP[i] = lp; topLetter[i] = c.label }
                } else {
                    if c.label == " " { spaceLP[i] = lp }
                    if lp > otherLP[i] { otherLP[i] = lp; other[i] = c.label }
                }
            }
        }
        var cumTop = [Double](repeating: 0, count: m + 1)
        for i in 0..<m { cumTop[i + 1] = cumTop[i] + topLetterLP[i] }
        // Best a–z letter per position: no listed word can score more than their sum plus its prior.
        var cumBest = [Double](repeating: 0, count: m + 1)
        for i in 0..<m { cumBest[i + 1] = cumBest[i] + (letter[(i * 26)..<(i * 26 + 26)].max() ?? floor) }

        // The best listed word for every span, whatever the strength.
        let L = Self.maxWordLength
        var listedScore = [Double](repeating: -.infinity, count: m * (L + 1))
        var listedWord = [Int](repeating: -1, count: m * (L + 1))
        letter.withUnsafeBufferPointer { lp in
            for i in 0..<m {
                var n = 1
                while n <= L, i + n <= m, !empty[i + n - 1] {
                    defer { n += 1 }
                    let bucket = buckets[n]
                    let bound = cumBest[i + n] - cumBest[i]
                    var score = -Double.infinity
                    var bestWord = -1
                    bucket.letters.withUnsafeBufferPointer { letters in
                        for w in 0..<bucket.prior.count {
                            var s = bucket.prior[w]
                            if s + bound <= score { break } // sorted by prior: none of the rest can win
                            let base = w * n
                            for k in 0..<n {
                                s += lp[(i + k) * 26 + Int(letters[base + k])]
                                if s <= score { break }
                            }
                            if s > score { score = s; bestWord = w }
                        }
                    }
                    listedScore[i * (L + 1) + n] = score
                    listedWord[i * (L + 1) + n] = bestWord
                }
            }
        }
        var prefixCache: [Int: (text: [String], score: Double)?] = [:]

        return strengths.map { strength in
        let unlistedPenalty = strength.rawValue

        // States at position i (i keys consumed): after a word, after a space, after another non-letter.
        // A click without candidates is passed through as an empty guess and ends a word.
        enum Back { case none, key(from: Int, state: Int, label: String), word(from: Int, state: Int, text: [String]) }
        let W = 0, S = 1, O = 2
        var best = [[Double]](repeating: [Double](repeating: -.infinity, count: 3), count: m + 1)
        var back = [[Back]](repeating: [Back](repeating: .none, count: 3), count: m + 1)
        best[0][O] = 0

        for i in 0..<m {
            for state in 0..<3 where best[i][state] > -.infinity {
                let here = best[i][state]
                if empty[i] {
                    if here > best[i + 1][O] { best[i + 1][O] = here; back[i + 1][O] = .key(from: i, state: state, label: "") }
                    continue
                }
                // A non-letter key: the space, or the best other one.
                let sp = here + spaceLP[i] + (state == S ? Self.doubleSpacePenalty : 0)
                if sp > best[i + 1][S] { best[i + 1][S] = sp; back[i + 1][S] = .key(from: i, state: state, label: " ") }
                if !other[i].isEmpty, other[i] != " " {
                    let o = here + otherLP[i]
                    if o > best[i + 1][O] { best[i + 1][O] = o; back[i + 1][O] = .key(from: i, state: state, label: other[i]) }
                }
                // A word may only start after a non-letter.
                guard state != W else { continue }
                var n = 1
                while n <= Self.maxWordLength, i + n <= m, !empty[i + n - 1] {
                    defer { n += 1 }
                    // The letters as heard, or the best listed word of this length.
                    var score = cumTop[i + n] - cumTop[i] + unlistedPenalty * Double(n)
                    var text: [String]? = nil
                    let w = listedWord[i * (L + 1) + n]
                    if w >= 0, listedScore[i * (L + 1) + n] > score {
                        score = listedScore[i * (L + 1) + n]
                        let bucket = buckets[n]
                        text = (0..<n).map { String(UnicodeScalar(bucket.letters[w * n + $0] + 97)) }
                    }
                    let total = here + score
                    if total > best[i + n][W] {
                        best[i + n][W] = total
                        back[i + n][W] = .word(from: i, state: state, text: text ?? Array(topLetter[i..<(i + n)]))
                    }
                }
                // The last word of the line may be unfinished: the beginning of a listed word.
                let rest = m - i
                if rest >= 2, rest < Self.maxWordLength, !empty[i..<m].contains(true) {
                    if prefixCache[i] == nil { prefixCache[i] = .some(bestPrefix(letter: letter, from: i, count: rest)) }
                    if let (text, score) = prefixCache[i] ?? nil {
                        let total = here + score
                        if total > best[m][W] {
                            best[m][W] = total
                            back[m][W] = .word(from: i, state: state, text: text)
                        }
                    }
                }
            }
        }

        var out = [String](repeating: "", count: m)
        var pos = m
        var state = (0..<3).max { best[m][$0] < best[m][$1] } ?? O
        while pos > 0 {
            switch back[pos][state] {
            case .none:
                // Unreachable for a consistent table; fall back to what was heard.
                return clicks.map { $0.first?.label ?? "" }
            case let .key(from, prev, label):
                out[from] = label
                pos = from
                state = prev
            case let .word(from, prev, text):
                for (k, t) in text.enumerated() { out[from + k] = t }
                pos = from
                state = prev
            }
        }
        return out
        }
    }

    /// Best beginning-of-a-listed-word reading of `count` clicks from `from`: a beam over prefixes.
    private func bestPrefix(letter: [Double], from: Int, count: Int) -> (text: [String], score: Double)? {
        var beam: [(prefix: String, sound: Double)] = [("", 0)]
        for k in 0..<count {
            var next: [(prefix: String, sound: Double)] = []
            for h in beam {
                for c in 0..<26 {
                    let lp = letter[(from + k) * 26 + c]
                    guard lp > -29 else { continue }
                    let p = h.prefix + String(UnicodeScalar(UInt8(97 + c)))
                    guard prefixPrior[p] != nil else { continue }
                    next.append((p, h.sound + lp))
                }
            }
            guard !next.isEmpty else { return nil }
            next.sort { $0.sound + (prefixPrior[$0.prefix] ?? 0) > $1.sound + (prefixPrior[$1.prefix] ?? 0) }
            beam = Array(next.prefix(24))
        }
        guard let top = beam.first, let prior = prefixPrior[top.prefix] else { return nil }
        return (top.prefix.map(String.init), top.sound + prior)
    }
}
