import Foundation

/// Keyboard- and language-independent online character n-gram model for the keystroke attacker.
///
/// Starts completely blank (uniform prior, zero hardcoded English or German statistics) and learns
/// character unigram/bigram/trigram transition frequencies passively from the typing it observes.
/// Persists only aggregate transition counts (never text or typing order) to Application Support.
public final class KeystrokeLanguageModel: @unchecked Sendable {
    public static let shared = KeystrokeLanguageModel()

    public struct Candidate: Sendable, Equatable {
        public let label: String
        /// Natural-log acoustic probability of this key for the click.
        public let logp: Double
        public init(label: String, logp: Double) { self.label = label; self.logp = logp }
    }

    public var letterWeight: Double = 0.6
    public var wordWeight: Double = 0
    public var unknownWordPenalty: Double = 0
    public var beamWidth: Int = 40

    /// Longest context is `order - 1` characters. Orders above `persistedOrder` live in memory only:
    /// long n-grams of everything typed would come too close to storing text.
    static let order = 5
    static let persistedOrder = 3
    private static let vocabSize = 60.0
    private static let discount = 0.75

    private let lock = NSLock()
    private var totalObserved: Int = 0
    /// `counts[n][context of n characters][next character]`.
    private var counts: [[String: [String: Int]]] = Array(repeating: [:], count: order)
    private var totals: [[String: Int]] = Array(repeating: [:], count: order)
    private var history: String = ""
    private var unsavedUpdates: Int = 0

    private struct StoredCounts: Codable {
        let version: Int
        let totalObserved: Int
        let unigram: [String: Int]
        let bigram: [String: [String: Int]]
        let trigram: [String: [String: Int]]
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Squelch", isDirectory: true)
            .appendingPathComponent("language-counts.json")
    }

    private init() {
        _ = load()
    }

    /// For tests: a blank model that neither loads nor saves.
    public init(inMemory: Bool) {}
    private var persists: Bool { self === Self.shared }

    /// Observes a single revealed character to update aggregate character transition counts.
    public func observe(_ label: String) {
        let c = label.lowercased()
        guard c.count == 1 else { return }

        lock.lock()
        totalObserved += 1
        for n in 0..<Self.order where history.count >= n {
            let ctx = String(history.suffix(n))
            counts[n][ctx, default: [:]][c, default: 0] += 1
            totals[n][ctx, default: 0] += 1
        }
        history.append(c)
        if history.count > Self.order { history.removeFirst(history.count - Self.order) }
        unsavedUpdates += 1
        let shouldSave = persists && unsavedUpdates >= 25
        if shouldSave { unsavedUpdates = 0 }
        lock.unlock()

        if shouldSave { try? save() }
    }

    public func reset() {
        lock.lock()
        totalObserved = 0
        counts = Array(repeating: [:], count: Self.order)
        totals = Array(repeating: [:], count: Self.order)
        history = ""
        unsavedUpdates = 0
        let p = persists
        lock.unlock()
        if p { try? FileManager.default.removeItem(at: Self.defaultURL) }
    }

    /// Kept for API compatibility; returns false since no hardcoded dictionary is used.
    public func isWord(_ s: String) -> Bool { false }

    public func decode(_ clicks: [[Candidate]]) -> [String] {
        decode(clicks, letterWeight: letterWeight, temperature: 1, beamWidth: beamWidth)
    }

    /// Decodes a run of clicks combining acoustic log-probabilities with the self-learned character model:
    /// interpolated absolute discounting up to `order`, backing off to uniform, so a model that has seen
    /// nothing changes nothing. The context is the decoder's own guesses, never the typed keys.
    /// Until 30 characters have been observed it returns the acoustic first choice.
    ///
    /// Give it every key the sound model knows, not a short list: in a third of the clicks it gets wrong
    /// the right key is below rank six, and only the context can bring it back.
    public func decode(_ clicks: [[Candidate]], letterWeight: Double, temperature: Double, beamWidth: Int) -> [String] {
        guard !clicks.isEmpty else { return [] }
        if letterWeight <= 0 {
            return clicks.map { $0.first?.label ?? "" }
        }

        lock.lock()
        let obs = totalObserved
        let cnt = counts
        let tot = totals
        lock.unlock()

        guard obs >= 30 else {
            return clicks.map { $0.first?.label ?? "" }
        }

        let maxCtx = Self.order - 1
        var cache: [String: Double] = [:]
        func logProb(_ c: String, after ctx: String) -> Double {
            let key = ctx + "\u{0}" + c
            if let v = cache[key] { return v }
            var p = 1.0 / Self.vocabSize
            var n = 0
            while n <= ctx.count && n < Self.order {
                let k = n == 0 ? "" : String(ctx.suffix(n))
                guard let t = tot[n][k], t > 0, let d = cnt[n][k] else { break }
                p = (max(Double(d[c] ?? 0) - Self.discount, 0) + Self.discount * Double(d.count) * p) / Double(t)
                n += 1
            }
            // Always keep a little uniform probability, so a transition never seen before costs a bounded
            // amount and cannot overrule a key the sound model is sure of.
            let v = log(0.95 * p + 0.05 / Self.vocabSize)
            cache[key] = v
            return v
        }

        struct Hyp {
            var ctx: String
            var score: Double
            var node: Int
        }
        // Back-pointer arena: (parent node, label), so hypotheses never copy their whole text.
        var arena: [(parent: Int, label: String)] = []
        arena.reserveCapacity(clicks.count * beamWidth * 8)
        var beam = [Hyp(ctx: "", score: 0, node: -1)]
        let margin = 14.0
        let maxCands = 16

        for cands in clicks {
            var next: [Hyp] = []
            next.reserveCapacity(beam.count * min(maxCands, max(1, cands.count)))
            let best = cands.first?.logp ?? 0
            for h in beam {
                var used = 0
                for c in cands {
                    let ac = c.logp / temperature
                    if used > 0 && (used >= maxCands || ac < best / temperature - margin) { break }
                    used += 1
                    let s = h.score + ac + letterWeight * logProb(c.label, after: h.ctx)
                    arena.append((h.node, c.label))
                    var ctx = h.ctx + c.label
                    if ctx.count > maxCtx { ctx.removeFirst(ctx.count - maxCtx) }
                    next.append(Hyp(ctx: ctx, score: s, node: arena.count - 1))
                }
            }
            if next.isEmpty {
                // A click the sound model has no candidates for keeps its place as an empty guess.
                next = beam.map { h in
                    arena.append((h.node, ""))
                    return Hyp(ctx: h.ctx, score: h.score, node: arena.count - 1)
                }
            }
            next.sort { $0.score > $1.score }
            var seen = Set<String>()
            beam = []
            for h in next where seen.insert(h.ctx).inserted {
                beam.append(h)
                if beam.count >= beamWidth { break }
            }
        }

        guard let bestHyp = beam.max(by: { $0.score < $1.score }) else {
            return clicks.map { $0.first?.label ?? "" }
        }
        var out: [String] = []
        out.reserveCapacity(clicks.count)
        var node = bestHyp.node
        while node >= 0 {
            out.append(arena[node].label)
            node = arena[node].parent
        }
        return out.reversed()
    }

    // MARK: - Persistence

    public func save(to url: URL = KeystrokeLanguageModel.defaultURL) throws {
        lock.lock()
        let stored = StoredCounts(
            version: 1,
            totalObserved: totalObserved,
            unigram: counts[0][""] ?? [:],
            bigram: counts[1],
            trigram: counts[2]
        )
        lock.unlock()

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(stored)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    public func load(from url: URL = KeystrokeLanguageModel.defaultURL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(StoredCounts.self, from: data),
              stored.version == 1 else {
            return false
        }
        lock.lock()
        totalObserved = stored.totalObserved
        counts = Array(repeating: [:], count: Self.order)
        totals = Array(repeating: [:], count: Self.order)
        counts[0] = stored.unigram.isEmpty ? [:] : ["": stored.unigram]
        counts[1] = stored.bigram
        counts[2] = stored.trigram
        for n in 0..<Self.persistedOrder {
            totals[n] = counts[n].mapValues { $0.values.reduce(0, +) }
        }
        lock.unlock()
        return true
    }
}
