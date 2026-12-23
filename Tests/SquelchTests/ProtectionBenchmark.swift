import Foundation
import XCTest
@testable import SquelchCore

/// Development benchmark (needs `dev-clicks.bin`, and SQUELCH_BENCH=1 because it is slow): what an attacker
/// who TRAINS on protected audio, and is told when each key was pressed, still recovers. That is a much
/// stronger test of the protection than counting audible onsets.
final class ProtectionBenchmark: XCTestCase {
    func testTrainedAttackerOnProtectedAudio() throws {
        guard ProcessInfo.processInfo.environment["SQUELCH_BENCH"] == "1" else { throw XCTSkip("set SQUELCH_BENCH=1") }
        let url = KeystrokeClassifier.defaultModelURL.deletingLastPathComponent().appendingPathComponent("dev-clicks.bin")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("no dev-clicks.bin") }
        let win = 12_480, rec = 5 + win * 2, n = data.count / rec
        let sr = 48_000.0, block = 512
        let keyDown = win - Int(0.115 * sr), delay = Int(MicPrivacyDSP.lookAheadSeconds * sr)
        var labels: [String] = [], windows: [[Float]] = []
        data.withUnsafeBytes { raw in
            for i in 0..<n {
                let b = i * rec
                labels.append(String(UnicodeScalar(raw[b])))
                windows.append((0..<win).map { j in
                    Float(Int16(bitPattern: UInt16(raw[b + 5 + 2 * j]) | (UInt16(raw[b + 6 + 2 * j]) << 8))) / 32767
                })
            }
        }
        var seen: [String: Int] = [:]
        let fold = labels.map { l -> Int in seen[l, default: 0] += 1; return seen[l]! % 5 }

        /// `eventAfterMs`: when the key event reaches the DSP after the key-down time; nil = it never does.
        func protect(_ w: [Float], eventAfterMs: Double?, gate: Bool, passwordMuteAfterMs: Double? = nil) -> [Float] {
            let dsp = MicPrivacyDSP(sampleRate: sr, keystrokeDucking: true, lowPass8kHz: true, hardNoiseGate: gate)
            let input = w + [Float](repeating: 0, count: delay)
            var out: [Float] = [], pos = 0, fired = false
            while pos < input.count {
                let end = min(input.count, pos + block)
                if let ms = eventAfterMs, !fired, end >= keyDown + Int(ms / 1000 * sr) { dsp.triggerKeystroke(); fired = true }
                if let ms = passwordMuteAfterMs, end >= keyDown + Int(ms / 1000 * sr) { dsp.passwordEntry = true }
                var chunk = Array(input[pos..<end]); dsp.process(&chunk); out += chunk; pos = end
            }
            return Array(out[delay...]) // the attacker undoes the fixed delay
        }
        func score(_ ws: [[Float]], _ y: [String]) -> Double {
            let lo = keyDown - Int(0.022 * sr), hi = keyDown + Int(0.025 * sr)
            let peaks = ws.map { KeystrokeClassifier.refineClickPeak(in: $0, searchStart: lo, searchEnd: hi) }
            var hit = 0
            for k in 0..<5 {
                let c = KeystrokeClassifier()
                for i in 0..<n where fold[i] != k { c.addSample(label: y[i], from: ws[i], peakIndex: peaks[i], refitImmediately: false) }
                c.refit()
                for i in 0..<n where fold[i] == k {
                    if c.candidates(slice: KeystrokeClassifier.extractSlice(from: ws[i], around: peaks[i]), k: 1, temperature: 1).first?.label == y[i] { hit += 1 }
                }
            }
            return 100 * Double(hit) / Double(n)
        }
        let top = Double(Dictionary(grouping: labels, by: { $0 }).values.map(\.count).max() ?? 0) / Double(n) * 100
        print(String(format: "PROT %d clicks, always guessing the commonest key: %.1f%%", n, top))
        let around = (keyDown - Int(0.022 * sr))..<(keyDown + Int(0.063 * sr))
        // Password mute at its worst case: the field gets focus and the first key at the same moment.
        let cases: [(name: String, audio: ([Float]) -> [Float])] = [
            ("raw audio", { $0 }),
            ("event +5 ms, gate open", { protect($0, eventAfterMs: 5, gate: false) }),
            ("event +30 ms, gate open", { protect($0, eventAfterMs: 30, gate: false) }),
            ("event +50 ms, gate open", { protect($0, eventAfterMs: 50, gate: false) }),
            ("event +70 ms, gate open", { protect($0, eventAfterMs: 70, gate: false) }),
            ("event +100 ms, gate open", { protect($0, eventAfterMs: 100, gate: false) }),
            ("no event, gate open (someone speaking)", { protect($0, eventAfterMs: nil, gate: false) }),
            ("no event, gate active (quiet room)", { protect($0, eventAfterMs: nil, gate: true) }),
            ("no event, password mute 35 ms after the first key", { protect($0, eventAfterMs: nil, gate: false, passwordMuteAfterMs: 35) }),
        ]
        var right = [Double](repeating: 0, count: cases.count), leaked = right
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: cases.count) { c in
            let p = windows.map(cases[c].audio)
            let r = score(p, labels)
            let l = 100 * Double(p.filter { w in w[around].contains { abs($0) > 1e-6 } }.count) / Double(n)
            lock.lock(); right[c] = r; leaked[c] = l; lock.unlock()
        }
        for (c, k) in cases.enumerated() {
            print(String(format: "PROT %@: %.1f%% right, sound left near the click in %.0f%% of keys", k.name, right[c], leaked[c]))
        }
        XCTAssertEqual(leaked.last ?? 100, 0, "nothing may be left of a key typed into a password field")
        XCTAssertEqual(leaked[2], 0, "nothing may be left when the key event is on time")
    }
}
