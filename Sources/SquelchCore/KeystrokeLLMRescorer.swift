import AppKit
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// End-of-clip acoustic lattice rescorer combining:
/// 1. Per-word acoustic beam search over Top-4 acoustic candidates.
/// 2. macOS multilingual `NSSpellChecker` filtering (works in any macOS language, zero hardcoded wordlists).
/// 3. Optional on-device Apple `FoundationModels` (`SystemLanguageModel.default`, macOS 26+) multiple-choice
///    sentence reranker that ONLY chooses among pre-verified acoustic candidates (zero hallucination possible).
///
/// Runs strictly once at the end of a test clip (never during live typing, so 0% typing CPU overhead).
public enum KeystrokeLLMRescorer {

    /// Rescores a sequence of per-onset acoustic candidate lists into the most plausible text.
    /// Returns the acoustic Top-1 fallback if no valid word candidates exist within the acoustic margin.
    public static func rescore(
        onsetCandidates: [[KeystrokeLanguageModel.Candidate]],
        useOnDeviceLLM: Bool = true
    ) -> String {
        guard !onsetCandidates.isEmpty else { return "" }

        // Split onsets into word segments separated by high-confidence space predictions.
        struct Segment {
            let isSpace: Bool
            let onsets: [[KeystrokeLanguageModel.Candidate]]
        }

        var segments: [Segment] = []
        var currentWord: [[KeystrokeLanguageModel.Candidate]] = []
        for cands in onsetCandidates {
            if cands.first?.label == " " {
                if !currentWord.isEmpty {
                    segments.append(Segment(isSpace: false, onsets: currentWord))
                    currentWord = []
                }
                segments.append(Segment(isSpace: true, onsets: [cands]))
            } else {
                currentWord.append(cands)
            }
        }
        if !currentWord.isEmpty {
            segments.append(Segment(isSpace: false, onsets: currentWord))
        }

        // For each word segment, find up to 3 valid acoustic word options within the acoustic margin.
        var segmentOptions: [[(word: String, logp: Double)]] = []
        for seg in segments {
            if seg.isSpace {
                segmentOptions.append([(" ", 0.0)])
                continue
            }
            let top1Word = seg.onsets.map { $0.first?.label ?? "" }.joined()
            let top1LogP = seg.onsets.reduce(0.0) { $0 + ($1.first?.logp ?? -5.0) }

            // Only run word beam search on letter sequences of length 2...16
            guard seg.onsets.count >= 2, seg.onsets.count <= 16,
                  seg.onsets.allSatisfy({ cands in cands.contains(where: { $0.label.first?.isLetter == true }) }) else {
                segmentOptions.append([(top1Word, top1LogP)])
                continue
            }

            let options = bestValidWordOptions(for: seg.onsets, top1Word: top1Word, top1LogP: top1LogP)
            segmentOptions.append(options)
        }

        // Fast path: if every segment has only 1 option (or LLM disabled), join directly.
        let hasAmbiguity = segmentOptions.contains { $0.count > 1 }
        let topPhrases = buildTopPhrases(from: segmentOptions, limit: 5)
        guard let bestAcousticPhrase = topPhrases.first?.phrase else {
            return onsetCandidates.map { $0.first?.label ?? "" }.joined()
        }

        guard useOnDeviceLLM, hasAmbiguity, topPhrases.count >= 2 else {
            return bestAcousticPhrase
        }

        // Ask on-device Apple FoundationModels to pick the best option index (1...N).
        // Because it can ONLY pick an index from pre-verified acoustic phrases, hallucination is impossible.
        if let picked = pickPhraseWithOnDeviceLLM(topPhrases.map(\.phrase)) {
            return picked
        }
        return bestAcousticPhrase
    }

    // MARK: - Per-Word Acoustic Beam + Multilingual Spellcheck

    private static func bestValidWordOptions(
        for onsets: [[KeystrokeLanguageModel.Candidate]],
        top1Word: String,
        top1LogP: Double
    ) -> [(word: String, logp: Double)] {
        // Beam search over top-4 letter candidates per click
        var beam: [(String, Double)] = [("", 0.0)]
        for cands in onsets {
            let letterCands = cands.filter { $0.label != " " }.prefix(4)
            guard !letterCands.isEmpty else {
                return [(top1Word, top1LogP)]
            }
            var next: [(String, Double)] = []
            next.reserveCapacity(beam.count * letterCands.count)
            for (prefix, sc) in beam {
                for c in letterCands {
                    next.append((prefix + c.label, sc + c.logp))
                }
            }
            next.sort { $0.1 > $1.1 }
            beam = Array(next.prefix(36))
        }

        // Allow a candidate word only if its acoustic score is reasonably close to Top-1
        // (prevents overriding confident random strings or repeated keys like "ddddd").
        let maxDrop = max(1.8, 0.55 * Double(onsets.count))
        let minLogP = top1LogP - maxDrop

        let valid = checkWordsMultilingual(beam.filter { $0.1 >= minLogP })
        if valid.isEmpty {
            return [(top1Word, top1LogP)]
        }

        // Keep up to 3 best valid words, preferring higher acoustic score
        var out = Array(valid.prefix(3))
        // If top1Word itself is valid and wasn't included, keep it too
        if !out.contains(where: { $0.word == top1Word }) && isSingleWordValid(top1Word) {
            out.append((top1Word, top1LogP))
        }
        return out
    }

    private static func checkWordsMultilingual(_ candidates: [(String, Double)]) -> [(word: String, logp: Double)] {
        // NSSpellChecker is thread-safe on main or via shared instance; guard with a simple check
        let runCheck = { () -> [(word: String, logp: Double)] in
            let checker = NSSpellChecker.shared
            var out: [(word: String, logp: Double)] = []
            for (w, lp) in candidates {
                guard w.count >= 2, w.allSatisfy(\.isLetter) else { continue }
                let range = checker.checkSpelling(
                    of: w,
                    startingAt: 0,
                    language: nil,
                    wrap: false,
                    inSpellDocumentWithTag: 0,
                    wordCount: nil
                )
                if range.location == NSNotFound {
                    out.append((w, lp))
                }
            }
            return out
        }
        if Thread.isMainThread {
            return runCheck()
        }
        return DispatchQueue.main.sync(execute: runCheck)
    }

    private static func isSingleWordValid(_ w: String) -> Bool {
        !checkWordsMultilingual([(w, 0.0)]).isEmpty
    }

    private static func buildTopPhrases(
        from segmentOptions: [[(word: String, logp: Double)]],
        limit: Int
    ) -> [(phrase: String, logp: Double)] {
        var beam: [(String, Double)] = [("", 0.0)]
        for opts in segmentOptions {
            var next: [(String, Double)] = []
            next.reserveCapacity(beam.count * opts.count)
            for (prefix, sc) in beam {
                for opt in opts {
                    next.append((prefix + opt.word, sc + opt.logp))
                }
            }
            next.sort { $0.1 > $1.1 }
            beam = Array(next.prefix(max(limit * 2, 10)))
        }
        return Array(beam.prefix(limit))
    }

    // MARK: - On-Device Apple FoundationModels Multiple-Choice Picker

    private static func pickPhraseWithOnDeviceLLM(_ phrases: [String]) -> String? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else { return nil }
        guard case .available = SystemLanguageModel.default.availability else { return nil }

        let numbered = phrases.enumerated().map { "\($0.offset + 1)) \($0.element)" }.joined(separator: "\n")
        let instructions = """
        You are choosing the most natural human-typed phrase from numbered candidates decoded from keyboard audio.
        Candidates may be in any language (English, German, Spanish, etc.).
        Reply with ONLY the single best option number (e.g. "1" or "2") and nothing else.
        """
        let prompt = "Candidates:\n\(numbered)\n\nBest option number:"

        let sem = DispatchSemaphore(value: 0)
        var pickedIndex: Int?
        Task {
            do {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt)
                let digits = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: CharacterSet.decimalDigits.inverted)
                    .first { !$0.isEmpty }
                if let d = digits, let idx = Int(d), idx >= 1, idx <= phrases.count {
                    pickedIndex = idx - 1
                }
            } catch {
                pickedIndex = nil
            }
            sem.signal()
        }
        // Strict 2.5s timeout so Test results never hang
        _ = sem.wait(timeout: .now() + 2.5)
        if let idx = pickedIndex {
            return phrases[idx]
        }
        #endif
        return nil
    }
}
