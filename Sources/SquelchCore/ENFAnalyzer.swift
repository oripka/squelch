import AVFoundation
import CoreVideo
import Foundation

/// Honest saved-file Electric Network Frequency (ENF) detector used by Squelch's self-test and unit tests.
/// Reads only the written audio/video clip, searching for 50/60 Hz mains hum harmonics in audio and
/// 100/120 Hz aliased/rolling-shutter light flicker in video.
public enum ENFAnalyzer {
    public struct AudioResult: Sendable, Equatable {
        /// Fundamental grid frequency implied by the clearest mains harmonic (e.g. 49.99 or 60.01 Hz), or nil.
        public let gridHz: Double?
        /// Nominal harmonic where the strongest grid tone was seen (e.g. 50, 100, 200, 60, 120, 240).
        public let strongestHarmonicHz: Int
        /// Peak-to-local-floor SNR in dB across 50/60 Hz harmonics.
        public let snrDB: Double

        public init(gridHz: Double?, strongestHarmonicHz: Int, snrDB: Double) {
            self.gridHz = gridHz
            self.strongestHarmonicHz = strongestHarmonicHz
            self.snrDB = snrDB
        }

        public var detected: Bool { gridHz != nil }
    }

    public struct VideoResult: Sendable, Equatable {
        /// Peak-to-local-floor SNR in dB in the 100/120 Hz -> 30 fps aliased rolling-shutter flicker bands.
        public let snrDB: Double
        /// Dominant spatial-temporal flicker frequency in Hz (e.g. ~10.0 Hz for 100 Hz @ 30 fps).
        public let peakAliasHz: Double

        public init(snrDB: Double, peakAliasHz: Double) {
            self.snrDB = snrDB
            self.peakAliasHz = peakAliasHz
        }

        public var detected: Bool { snrDB >= 9.0 }
    }

    /// Threshold in dB above the surrounding ±2.5...5 Hz local spectrum at which a mains harmonic is readable.
    public static let audioDetectionThresholdDB: Double = 9.0

    /// Searches mono PCM audio for 50 Hz (`50, 100, 150, 200 Hz`) and 60 Hz (`60, 120, 180, 240 Hz`) grid tones.
    public static func analyzeAudio(samples: [Float], sampleRate: Double) -> AudioResult {
        // Downsample 12x to 4 kHz (or nearest integer factor <= 4 kHz) so fine DFT search runs in < 5 ms.
        let decim = max(1, Int((sampleRate / 4_000.0).rounded()))
        let sr = sampleRate / Double(decim)
        let n = samples.count / decim
        guard n >= Int(sr * 2.0) else {
            return AudioResult(gridHz: nil, strongestHarmonicHz: 50, snrDB: 0)
        }
        var decimated = [Double](repeating: 0, count: n)
        let invDecim = 1.0 / Double(decim)
        for i in 0..<n {
            var s = 0.0
            let base = i * decim
            for k in 0..<decim { s += Double(samples[base + k]) }
            decimated[i] = s * invDecim
        }

        // Precompute Hann-windowed samples
        let denom = Double(max(1, n - 1))
        for i in 0..<n {
            decimated[i] *= 0.5 * (1.0 - cos(2.0 * .pi * Double(i) / denom))
        }

        func power(at freq: Double) -> Double {
            guard freq > 10, freq < sr * 0.45 else { return 0 }
            let w = 2.0 * .pi * freq / sr
            let coeff = 2.0 * cos(w)
            var s0 = 0.0, s1 = 0.0, s2 = 0.0
            for x in decimated {
                s0 = x + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let re = s1 - s2 * cos(w)
            let im = s2 * sin(w)
            return re * re + im * im
        }

        var bestSNR = -99.0
        var bestGrid = 50.0
        var bestHarmonic = 50

        for baseGrid in [50.0, 60.0] {
            for mult in 1...4 {
                let nominal = baseGrid * Double(mult)
                var peakP = 0.0
                var peakF = nominal
                let step = 0.01 * Double(mult)
                for k in -15...15 {
                    let f = nominal + Double(k) * step
                    let p = power(at: f)
                    if p > peakP { peakP = p; peakF = f }
                }
                let offsets: [Double] = [-5.0, -4.1, -3.3, -2.6, 2.6, 3.3, 4.1, 5.0]
                let bg = offsets.map { power(at: nominal + $0) }.sorted()
                // Trimmed mean of local background avoids a nearby voice pitch inflating the noise floor.
                let trimmed = bg.dropLast(2)
                let floor = max(1e-24, trimmed.reduce(0, +) / Double(max(1, trimmed.count)))
                let snr = 10.0 * log10(max(1e-24, peakP) / floor)
                if snr > bestSNR {
                    bestSNR = snr
                    bestGrid = peakF / Double(mult)
                    bestHarmonic = Int(nominal.rounded())
                }
            }
        }

        let clampedSNR = max(0.0, bestSNR)
        let detectedGrid = bestSNR >= audioDetectionThresholdDB ? bestGrid : nil
        return AudioResult(gridHz: detectedGrid, strongestHarmonicHz: bestHarmonic, snrDB: clampedSNR)
    }

    /// Extracts instantaneous ENF trajectory around `harmonicHz` in sliding windows (for correlation tests).
    public static func trackAudioFrequency(
        samples: [Float],
        sampleRate: Double,
        nominalHarmonicHz: Double,
        windowSeconds: Double = 4.0,
        stepSeconds: Double = 1.0
    ) -> [Double] {
        let decim = max(1, Int((sampleRate / 2_000.0).rounded()))
        let sr = sampleRate / Double(decim)
        let n = samples.count / decim
        let win = Int((windowSeconds * sr).rounded())
        let step = max(1, Int((stepSeconds * sr).rounded()))
        guard n >= win, win > 16 else { return [] }

        var dec = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var s = 0.0
            for k in 0..<decim { s += Double(samples[i * decim + k]) }
            dec[i] = s / Double(decim)
        }
        let hann = (0..<win).map { 0.5 * (1.0 - cos(2.0 * .pi * Double($0) / Double(win - 1))) }

        var trace: [Double] = []
        var start = 0
        while start + win <= n {
            var bestF = nominalHarmonicHz
            var bestP = -1.0
            for k in -40...40 {
                let f = nominalHarmonicHz + Double(k) * 0.005
                let w = 2.0 * .pi * f / sr
                let coeff = 2.0 * cos(w)
                var s0 = 0.0, s1 = 0.0, s2 = 0.0
                for i in 0..<win {
                    s0 = dec[start + i] * hann[i] + coeff * s1 - s2
                    s2 = s1
                    s1 = s0
                }
                let re = s1 - s2 * cos(w), im = s2 * sin(w)
                let p = re * re + im * im
                if p > bestP { bestP = p; bestF = f }
            }
            trace.append(bestF)
            start += step
        }
        return trace
    }

    /// Reads a saved `.mov` video and checks for coherent 100/120 Hz rolling-shutter / aliased AC flicker.
    public static func analyzeVideo(url: URL) -> VideoResult {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first,
              let reader = try? AVAssetReader(asset: asset) else {
            return VideoResult(snrDB: 0, peakAliasHz: 10.0)
        }
        let out = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        reader.add(out)
        guard reader.startReading() else { return VideoResult(snrDB: 0, peakAliasHz: 10.0) }

        let bands = 36
        var frames: [[Double]] = []
        var times: [Double] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb),
                  CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { continue }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            guard let addr = CVPixelBufferGetBaseAddress(pb) else { continue }
            let base = addr.assumingMemoryBound(to: UInt8.self)
            let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
            let xStep = max(1, w / 64)
            var rowProfile = [Double](repeating: 0, count: bands)
            for b in 0..<bands {
                let y = (2 * b + 1) * h / (2 * bands)
                let row = base + y * bpr
                var s = 0, c = 0
                for x in Swift.stride(from: 0, to: w, by: xStep) {
                    let p = row + x * 4
                    s += (29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])) >> 8
                    c += 1
                }
                rowProfile[b] = Double(s) / Double(max(1, c))
            }
            frames.append(rowProfile)
            times.append(CMSampleBufferGetPresentationTimeStamp(sb).seconds)
        }
        return analyzeRowProfiles(frames: frames, times: times)
    }

    /// Evaluates spatio-temporal rolling-shutter modes on `(frame, band)` luminance averages.
    public static func analyzeRowProfiles(frames: [[Double]], times: [Double]) -> VideoResult {
        let nf = frames.count
        guard nf >= 90, let bands = frames.first?.count, bands >= 8,
              let t0 = times.first, let t1 = times.last, t1 > t0 + 2 else {
            return VideoResult(snrDB: 0, peakAliasHz: 10.0)
        }
        let fps = Double(nf - 1) / (t1 - t0)
        // Subtract static spatial row mean
        var meanRow = [Double](repeating: 0, count: bands)
        for f in frames {
            for b in 0..<bands { meanRow[b] += f[b] / Double(nf) }
        }

        var bestSNR = 0.0
        var bestHz = 10.0
        // Spatial vertical modes k = 0 (global) through 3.5 cycles/frame (rolling-shutter 100/120 Hz bands)
        for k in [0.0, 1.5, 2.16, 2.4, 2.88, 3.33] {
            var reRow = [Double](repeating: 0, count: nf)
            var imRow = [Double](repeating: 0, count: nf)
            for t in 0..<nf {
                var rc = 0.0, rs = 0.0
                for b in 0..<bands {
                    let d = frames[t][b] - meanRow[b]
                    let ang = 2.0 * .pi * k * Double(b) / Double(bands)
                    rc += d * cos(ang)
                    rs += d * sin(ang)
                }
                let win = 0.5 * (1.0 - cos(2.0 * .pi * Double(t) / Double(nf - 1)))
                reRow[t] = (rc / Double(bands)) * win
                imRow[t] = (rs / Double(bands)) * win
            }

            // Temporal alias spectrum across 4.0...13.5 Hz (covers 100 Hz @ 30 fps -> 10.0 Hz and 24/25/29.97 aliases)
            var spectrum: [(hz: Double, p: Double)] = []
            var hz = 4.0
            while hz <= min(13.5, fps * 0.46) {
                var tre = 0.0, tim = 0.0
                for t in 0..<nf {
                    let ang = 2.0 * .pi * hz * (times[t] - t0)
                    let ca = cos(ang), sa = sin(ang)
                    tre += reRow[t] * ca - imRow[t] * sa
                    tim += reRow[t] * sa + imRow[t] * ca
                }
                spectrum.append((hz, tre * tre + tim * tim))
                hz += 0.05
            }
            guard !spectrum.isEmpty else { continue }
            // Check sharpest narrowband ENF line around 10 Hz (100 Hz @ 30 fps) vs broader spectrum floor
            let target = spectrum.filter { abs($0.hz - 10.0) <= 0.4 }.max { $0.p < $1.p }
                ?? spectrum.max { $0.p < $1.p }!
            let background = spectrum.filter { abs($0.hz - target.hz) >= 1.2 }.map(\.p).sorted()
            guard !background.isEmpty else { continue }
            let medianFloor = max(1e-18, background[background.count / 2])
            let snr = max(0.0, 10.0 * log10(max(1e-18, target.p) / medianFloor))
            if snr > bestSNR {
                bestSNR = snr
                bestHz = target.hz
            }
        }
        return VideoResult(snrDB: bestSNR, peakAliasHz: bestHz)
    }
}
