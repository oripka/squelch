import Foundation

/// Reads a pulse from the mean skin colour of a face, as a remote attacker would, and says so when there is none.
public enum PulseReader {
    public struct Sample: Sendable {
        public var time: Double
        /// Mean red, green and blue of the skin, any scale.
        public var colour: SIMD3<Double>
        public init(time: Double, colour: SIMD3<Double>) { self.time = time; self.colour = colour }
    }

    static let range = 45...180
    static let windowSeconds = 8.0

    /// Beats per minute, or nil when no clear pulse is there. A movement spoils a few seconds, not the whole
    /// recording: every 8 s piece is read alone, and most of them have to be clear and name the same rate.
    public static func beatsPerMinute(_ samples: [Sample], _ method: Method = .greenRed) -> Double? {
        guard let first = samples.first?.time, let last = samples.last?.time, last - first >= 14 else { return nil }
        let signal = signal(samples, method)
        var pieces = 0
        var clear: [Double] = []
        for start in stride(from: first, through: last - windowSeconds, by: 1) {
            pieces += 1
            let piece = signal.filter { $0.time >= start && $0.time <= start + windowSeconds }
            if piece.count >= 80, let read = spectrum(piece), read.share >= clearShare { clear.append(read.bpm) }
        }
        guard !clear.isEmpty else { return nil }
        let middle = clear.sorted()[clear.count / 2]
        let agreeing = clear.filter { abs($0 - middle) <= 6 }
        guard Double(agreeing.count) >= Double(pieces) * agreement else { return nil }
        return agreeing.reduce(0, +) / Double(agreeing.count)
    }

    /// The strongest rate of the whole recording, however weak it is.
    static func strongest(_ samples: [Sample], _ method: Method) -> Double? { spectrum(signal(samples, method))?.bpm }

    static let clearShare = 0.6
    static let agreement = 0.6

    /// How the three colours become one signal.
    public enum Method: CaseIterable, Sendable {
        /// Green alone: blood changes it most.
        case green
        /// Green against red: light and shadow change both alike.
        case greenRed
        /// All three (POS, Wang 2017): also cancels most movement.
        case pos
    }

    /// Each colour relative to its average over the surrounding 1.6 s: slow light changes disappear.
    static func changes(_ samples: [Sample]) -> [SIMD3<Double>] {
        var result: [SIMD3<Double>] = []
        var lo = 0, hi = 0
        var sum = SIMD3<Double>.zero
        for s in samples {
            while hi < samples.count, samples[hi].time <= s.time + 0.8 { sum += samples[hi].colour; hi += 1 }
            while samples[lo].time < s.time - 0.8 { sum -= samples[lo].colour; lo += 1 }
            let mean = sum / Double(hi - lo)
            guard mean.min() > 0 else { return [] }
            result.append(s.colour / mean - 1)
        }
        return result
    }

    static func signal(_ samples: [Sample], _ method: Method) -> [(time: Double, value: Double)] {
        let c = changes(samples)
        guard c.count == samples.count else { return [] }
        let values: [Double]
        switch method {
        case .green: values = c.map(\.y)
        case .greenRed: values = c.map { $0.y - $0.x }
        case .pos: values = pos(c)
        }
        return samples.indices.map { (samples[$0].time, values[$0]) }
    }

    private static func pos(_ c: [SIMD3<Double>]) -> [Double] {
        var out = [Double](repeating: 0, count: c.count)
        let length = 48
        guard c.count > length else { return out }
        func spread(_ v: [Double]) -> Double {
            let mean = v.reduce(0, +) / Double(v.count)
            return (v.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(v.count)).squareRoot()
        }
        for start in 0..<(c.count - length) {
            let piece = c[start..<start + length]
            let x = piece.map { $0.y - $0.z }, y = piece.map { $0.y + $0.z - 2 * $0.x }
            let ratio = spread(x) / max(1e-12, spread(y))
            let mixed = x.indices.map { x[$0] + ratio * y[$0] }
            let mean = mixed.reduce(0, +) / Double(length), size = max(1e-12, spread(mixed))
            for i in 0..<length { out[start + i] += (mixed[i] - mean) / size * (1 - cos(2 * .pi * Double(i) / Double(length - 1))) }
        }
        return out
    }

    /// The strongest rate and its share of everything in the range of human pulses.
    static func spectrum(_ signal: [(time: Double, value: Double)]) -> (bpm: Double, share: Double)? {
        guard let start = signal.first?.time, let end = signal.last?.time, end > start else { return nil }
        let power = range.map { bpm -> Double in
            var re = 0.0, im = 0.0
            for s in signal {
                let window = 0.5 * (1 - cos(2 * .pi * (s.time - start) / (end - start)))
                let angle = 2 * .pi * Double(bpm) / 60 * (s.time - start)
                re += s.value * window * cos(angle); im -= s.value * window * sin(angle)
            }
            return re * re + im * im
        }
        guard let top = power.indices.max(by: { power[$0] < power[$1] }), top > 0, top < power.count - 1 else { return nil }
        let total = power.reduce(0, +)
        // The width of one peak in a recording of this length.
        let width = Int((120 / (end - start)).rounded())
        let peak = power[max(0, top - width)...min(power.count - 1, top + width)].reduce(0, +)
        return total > 0 ? (Double(range.lowerBound + top), peak / total) : nil
    }
}
