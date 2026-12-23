import AVFoundation
import Foundation
import Vision

/// Squelch's own attack on the pulse. It reads a saved video and nothing else, like somebody who recorded the call.
public enum PulseAttack {
    public struct Findings: Sendable {
        /// What each way of attacking read clearly, in beats per minute. Ways that found nothing clear are left out.
        public var clear: [Double] = []
        /// The strongest rate each way saw, however weak.
        public var strongest: [Double] = []
        public init(clear: [Double] = [], strongest: [Double] = []) { self.clear = clear; self.strongest = strongest }

        /// For somebody who knows the real pulse: does it still show? Guessing gets about 7% of the ways right.
        public func shows(_ pulse: Double) -> Bool {
            if let agreed = PulseAttack.agreed(clear), abs(agreed - pulse) <= 5 { return true }
            return Double(strongest.filter { abs($0 - pulse) <= 4 }.count) >= 0.3 * Double(max(1, strongest.count))
        }
    }

    public static func findings(in video: URL) -> Findings {
        let places = colours(in: video)
        guard let wall = places["wall"] else { return Findings() }
        var tries: [[PulseReader.Sample]] = []
        for name in ["face", "forehead", "cheeks"] {
            guard let skin = places[name] else { continue }
            tries.append(skin)
            // Whatever lies on the background too, a mask for example, is taken off the face.
            tries.append(less(skin, wall, fitted: false))
            tries.append(less(skin, wall, fitted: true))
        }
        if let cheeks = places["cheeks"], let forehead = places["forehead"] { tries.append(less(cheeks, forehead, fitted: true)) }
        var findings = Findings()
        for samples in tries {
            for method in PulseReader.Method.allCases {
                if let rate = PulseReader.beatsPerMinute(samples, method) { findings.clear.append(rate) }
                if let rate = PulseReader.strongest(samples, method) { findings.strongest.append(rate) }
            }
        }
        return findings
    }

    /// The rate that several ways agree on, or nil.
    public static func agreed(_ readings: [Double]) -> Double? {
        let best = readings.map { one in readings.filter { abs($0 - one) <= 4 } }.max { $0.count < $1.count } ?? []
        guard best.count >= 3, best.count * 2 > readings.count else { return nil }
        return best.reduce(0, +) / Double(best.count)
    }

    /// Mean colours over time of the face, parts of it, and the background beside it.
    private static func colours(in video: URL) -> [String: [PulseReader.Sample]] {
        let asset = AVURLAsset(url: video)
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { return [:] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        guard reader.startReading() else { return [:] }
        var result: [String: [PulseReader.Sample]] = [:]
        var face: CGRect?
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
            if count % 5 == 0 {
                let request = VNDetectFaceRectanglesRequest()
                try? VNImageRequestHandler(cvPixelBuffer: frame).perform([request])
                if let box = request.results?.map(\.boundingBox).max(by: { $0.width < $1.width }) {
                    let now = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                    func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a * 0.6 + b * 0.4 }
                    face = face.map { CGRect(x: mix($0.minX, now.minX), y: mix($0.minY, now.minY), width: mix($0.width, now.width), height: mix($0.height, now.height)) } ?? now
                }
            }
            count += 1
            guard let face, CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { continue }
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            func part(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> SIMD4<Double> {
                sum(frame, CGRect(x: face.minX + face.width * x, y: face.minY + face.height * y, width: face.width * w, height: face.height * h), step: 1)
            }
            let onTheLeft = face.minX > 1 - face.maxX
            let beside = CGRect(x: onTheLeft ? 0.03 : face.maxX + 0.08, y: 0.05, width: max(0.05, (onTheLeft ? face.minX : 1 - face.maxX) - 0.11), height: 0.35)
            for (name, total) in [("face", part(0.15, 0.1, 0.7, 0.8)), ("forehead", part(0.25, 0.02, 0.5, 0.2)),
                                  ("cheeks", part(0.12, 0.5, 0.25, 0.22) + part(0.63, 0.5, 0.25, 0.22)), ("wall", sum(frame, beside, step: 3))] where total.w > 0 {
                result[name, default: []].append(.init(time: time, colour: SIMD3(total.x, total.y, total.z) / total.w))
            }
        }
        return result
    }

    /// Red, green and blue added up, and the number of pixels.
    private static func sum(_ frame: CVPixelBuffer, _ place: CGRect, step: Int) -> SIMD4<Double> {
        guard let address = CVPixelBufferGetBaseAddress(frame) else { return .zero }
        let base = address.assumingMemoryBound(to: UInt8.self), stride = CVPixelBufferGetBytesPerRow(frame)
        let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
        func clip(_ v: CGFloat, _ n: Int) -> Int { max(0, min(n, Int(v * CGFloat(n)))) }
        var r = 0, g = 0, b = 0, n = 0
        for y in Swift.stride(from: clip(place.minY, h), to: clip(place.maxY, h), by: step) {
            for x in Swift.stride(from: clip(place.minX, w), to: clip(place.maxX, w), by: step) {
                let p = base + y * stride + x * 4
                b += Int(p[0]); g += Int(p[1]); r += Int(p[2]); n += 1
            }
        }
        return SIMD4(Double(r), Double(g), Double(b), Double(n))
    }

    /// Takes the changes of one place off another, as they are or with the factor that fits best.
    private static func less(_ skin: [PulseReader.Sample], _ other: [PulseReader.Sample], fitted: Bool) -> [PulseReader.Sample] {
        guard skin.count == other.count else { return skin }
        let a = PulseReader.changes(skin), b = PulseReader.changes(other)
        guard a.count == skin.count, b.count == skin.count else { return skin }
        var factor = SIMD3<Double>(repeating: 1)
        if fitted {
            var ab = SIMD3<Double>.zero, bb = SIMD3<Double>(repeating: 1e-12)
            for i in a.indices { ab += a[i] * b[i]; bb += b[i] * b[i] }
            factor = ab / bb
        }
        return skin.indices.map { .init(time: skin[$0].time, colour: 1 + a[$0] - factor * b[$0]) }
    }
}
