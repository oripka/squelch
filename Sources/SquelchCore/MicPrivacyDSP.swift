import Foundation
import os
import Synchronization

/// Real-time safe, hardware-independent privacy DSP pipeline for outgoing microphone audio:
/// 1. 4th-order Butterworth low-pass filter at 7.5 kHz (attenuates 14–20 kHz keycap & 48 kHz pen-scratch harmonics).
/// 2. Hard noise gate at -42 dBFS (outputs exact `0.0` Float32 when silent — zero residual PCM).
/// 3. Keystroke ducking with a 60 ms look-ahead: exact digital silence from before the click until ~70 ms after it,
///    on key-down and key-up (3 ms cosine fade-down, 7 ms fade-up).
public final class MicPrivacyDSP: @unchecked Sendable {
    public let sampleRate: Double

    private struct Config: Sendable {
        var keystrokeDucking: Bool
        var mouseClickDucking: Bool
        var lowPass8kHz: Bool
        var hardNoiseGate: Bool
        var enfScrub: Bool
        var muted: Bool
        var passwordEntry: Bool = false
        var pendingKeystrokeTrigger: Bool = false
        var pendingMouseClickTrigger: Bool = false
    }

    private let configLock: OSAllocatedUnfairLock<Config>

    public var keystrokeDucking: Bool {
        get { configLock.withLock { $0.keystrokeDucking } }
        set { configLock.withLock { $0.keystrokeDucking = newValue } }
    }

    /// Silences sharp physical mouse-click transients while leaving silent trackpad taps during speech untouched.
    public var mouseClickDucking: Bool {
        get { configLock.withLock { $0.mouseClickDucking } }
        set { configLock.withLock { $0.mouseClickDucking = newValue } }
    }

    public var lowPass8kHz: Bool {
        get { configLock.withLock { $0.lowPass8kHz } }
        set { configLock.withLock { $0.lowPass8kHz = newValue } }
    }

    public var hardNoiseGate: Bool {
        get { configLock.withLock { $0.hardNoiseGate } }
        set { configLock.withLock { $0.hardNoiseGate = newValue } }
    }

    /// Scrubs 50/60 Hz power-grid hum and harmonics (Electric Network Frequency timestamping).
    public var enfScrub: Bool {
        get { configLock.withLock { $0.enfScrub } }
        set { configLock.withLock { $0.enfScrub = newValue } }
    }

    public var muted: Bool {
        get { configLock.withLock { $0.muted } }
        set { configLock.withLock { $0.muted = newValue } }
    }

    /// Set while a password field is active. macOS hides key events from other apps then, so ducking is
    /// blind: a trained attacker recovers ~60% of keys from the "protected" audio, as many as from raw.
    /// The output is digital silence until `passwordTailSeconds` after it ends.
    public var passwordEntry: Bool {
        get { configLock.withLock { $0.passwordEntry } }
        set { configLock.withLock { $0.passwordEntry = newValue } }
    }

    /// Covers the ring-out and release of the last key (usually Return).
    public static let passwordTailSeconds: Double = 0.250
    private var passwordTailRemaining = 0

    // MARK: - 4th-order Butterworth LPF (2 cascaded biquads, Direct Form II Transposed)

    private struct BiquadCoeffs {
        let b0: Double
        let b1: Double
        let b2: Double
        let a1: Double
        let a2: Double

        static func lowPass(sampleRate: Double, cutoffHz: Double, q: Double) -> BiquadCoeffs {
            let fc = min(cutoffHz, sampleRate * 0.45)
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosw = cos(w0)
            let sinw = sin(w0)
            let alpha = sinw / (2.0 * q)
            let a0 = 1.0 + alpha
            let b0 = ((1.0 - cosw) * 0.5) / a0
            let b1 = (1.0 - cosw) / a0
            let b2 = b0
            let a1 = (-2.0 * cosw) / a0
            let a2 = (1.0 - alpha) / a0
            return BiquadCoeffs(b0: b0, b1: b1, b2: b2, a1: a1, a2: a2)
        }

        static func highPass(sampleRate: Double, cutoffHz: Double, q: Double) -> BiquadCoeffs {
            let fc = max(10.0, min(cutoffHz, sampleRate * 0.45))
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosw = cos(w0)
            let sinw = sin(w0)
            let alpha = sinw / (2.0 * q)
            let a0 = 1.0 + alpha
            let b0 = ((1.0 + cosw) * 0.5) / a0
            let b1 = -(1.0 + cosw) / a0
            let b2 = b0
            let a1 = (-2.0 * cosw) / a0
            let a2 = (1.0 - alpha) / a0
            return BiquadCoeffs(b0: b0, b1: b1, b2: b2, a1: a1, a2: a2)
        }

        static func notch(sampleRate: Double, centerHz: Double, q: Double) -> BiquadCoeffs {
            let fc = max(10.0, min(centerHz, sampleRate * 0.45))
            let w0 = 2.0 * Double.pi * fc / sampleRate
            let cosw = cos(w0)
            let sinw = sin(w0)
            let alpha = sinw / (2.0 * q)
            let a0 = 1.0 + alpha
            let b0 = 1.0 / a0
            let b1 = (-2.0 * cosw) / a0
            let b2 = 1.0 / a0
            let a1 = (-2.0 * cosw) / a0
            let a2 = (1.0 - alpha) / a0
            return BiquadCoeffs(b0: b0, b1: b1, b2: b2, a1: a1, a2: a2)
        }
    }

    private struct BiquadState {
        var z1: Double = 0
        var z2: Double = 0

        @inline(__always)
        mutating func process(_ x: Double, coeffs c: BiquadCoeffs) -> Double {
            let y = c.b0 * x + z1
            var nz1 = c.b1 * x - c.a1 * y + z2
            var nz2 = c.b2 * x - c.a2 * y
            if abs(nz1) < 1e-24 { nz1 = 0 }
            if abs(nz2) < 1e-24 { nz2 = 0 }
            z1 = nz1
            z2 = nz2
            return y
        }
    }

    private let lpfSection1: BiquadCoeffs
    private let lpfSection2: BiquadCoeffs
    private var lpfState1Ch0 = BiquadState()
    private var lpfState2Ch0 = BiquadState()
    private var lpfState1Ch1 = BiquadState()
    private var lpfState2Ch1 = BiquadState()

    // MARK: - Anti-ENF (82 Hz 4th-order HPF + staggered flat-bottom 50/60 Hz harmonic notches + sub-ms Doppler wander)

    /// 50/60 Hz fundamentals (below voice, fast-settling Q=28 triplets) + 2nd-4th harmonics (ultra-narrow Q=70 triplets).
    private static let enfNotchSpecs: [(hz: Double, q: Double)] = {
        var specs: [(hz: Double, q: Double)] = []
        for f in [50.0, 60.0] {
            specs.append((f * (1.0 - 0.0008), 28.0))
            specs.append((f, 28.0))
            specs.append((f * (1.0 + 0.0008), 28.0))
        }
        for f in [100.0, 120.0, 150.0, 180.0, 200.0, 240.0] {
            specs.append((f * (1.0 - 0.00055), 70.0))
            specs.append((f, 70.0))
            specs.append((f * (1.0 + 0.00055), 70.0))
        }
        return specs
    }()
    private let hpfSection1: BiquadCoeffs
    private let hpfSection2: BiquadCoeffs
    private var hpfState1Ch0 = BiquadState()
    private var hpfState2Ch0 = BiquadState()
    private var hpfState1Ch1 = BiquadState()
    private var hpfState2Ch1 = BiquadState()
    private let enfNotchCoeffs: [BiquadCoeffs]
    private var enfNotchCh0: [BiquadState]
    private var enfNotchCh1: [BiquadState]
    private static let enfRingSize = 128
    private static let enfRingMask = 127
    private var enfRingCh0 = [Float](repeating: 0, count: 128)
    private var enfRingCh1 = [Float](repeating: 0, count: 128)
    private var enfWritePos = 0
    private var enfClockSample: UInt64 = 0
    private let enfPhases: SIMD3<Double>

    // MARK: - Hard noise gate (-42 dBFS threshold, 5 ms attack, 220 ms hold, 60 ms release)

    /// -42 dBFS linear threshold (10^(-42 / 20) ≈ 0.00794328).
    public static let gateThresholdLinear: Float = 0.007943282
    private let gateThresholdSq: Double = Double(gateThresholdLinear) * Double(gateThresholdLinear)
    private let rmsAlphaAttack: Double
    private let rmsAlphaRelease: Double
    private let gateAttackStep: Float
    private let gateReleaseStep: Float
    private let gateHoldFrames: Int
    private var rmsEnvelopeSq: Double = 0
    private var gateGain: Float = 0
    private var gateHoldRemaining: Int = 0

    // MARK: - Keystroke micro-ducking (3 ms fade-down, ~65 ms hold at 0.0, 7 ms fade-up = 75 ms)

    private enum DuckState {
        case idle
        case fadingDown(progress: Int, startGain: Float)
        case holding(remaining: Int)
        case fadingUp(progress: Int)
    }

    private let duckFadeDownFrames: Int
    private let duckHoldFrames: Int
    private let duckFadeUpFrames: Int
    private var duckState: DuckState = .idle
    private var lastDuckGain: Float = 1.0

    // Look-ahead: a key event reaches us only after its click was captured, so the audio runs through a short
    // delay line and the duck lands on the click itself instead of on what follows it.
    /// Extra latency while keystroke ducking is on.
    public static let lookAheadSeconds: Double = 0.060
    private let lookAheadFrames: Int
    private let duckTailFrames: Int
    private let mouseTailFrames: Int
    private let mouseLookBackFrames: Int
    private let maxBlockFrames: Int
    private var currentHoldFrames: Int
    private let delayLine: UnsafeMutablePointer<Float>
    private let delayCapacity: Int
    private var delayPos = 0

    // Transient detector for mouse-click ducking (ignores silent trackpad taps while speaking)
    private let mouseTransientRing: UnsafeMutablePointer<UInt8>
    private var mouseTransientPos = 0
    private var mouseWatchRemaining = 0
    private var mousePrev1: Float = 0
    private var mousePrev2: Float = 0
    private var mouseHFBaseSq: Float = 1e-7

    deinit {
        delayLine.deallocate()
        mouseTransientRing.deallocate()
    }

    public init(
        sampleRate: Double = 48_000,
        keystrokeDucking: Bool = true,
        mouseClickDucking: Bool = true,
        lowPass8kHz: Bool = true,
        hardNoiseGate: Bool = true,
        enfScrub: Bool = true,
        muted: Bool = false
    ) {
        let sr = max(8_000, sampleRate)
        self.sampleRate = sr
        self.configLock = OSAllocatedUnfairLock(initialState: Config(
            keystrokeDucking: keystrokeDucking,
            mouseClickDucking: mouseClickDucking,
            lowPass8kHz: lowPass8kHz,
            hardNoiseGate: hardNoiseGate,
            enfScrub: enfScrub,
            muted: muted
        ))

        self.lpfSection1 = BiquadCoeffs.lowPass(sampleRate: sr, cutoffHz: 7_500.0, q: 0.5411961)
        self.lpfSection2 = BiquadCoeffs.lowPass(sampleRate: sr, cutoffHz: 7_500.0, q: 1.3065630)
        self.hpfSection1 = BiquadCoeffs.highPass(sampleRate: sr, cutoffHz: 82.0, q: 0.5411961)
        self.hpfSection2 = BiquadCoeffs.highPass(sampleRate: sr, cutoffHz: 82.0, q: 1.3065630)
        self.enfNotchCoeffs = Self.enfNotchSpecs.map { BiquadCoeffs.notch(sampleRate: sr, centerHz: $0.hz, q: $0.q) }
        self.enfNotchCh0 = [BiquadState](repeating: BiquadState(), count: Self.enfNotchSpecs.count)
        self.enfNotchCh1 = [BiquadState](repeating: BiquadState(), count: Self.enfNotchSpecs.count)
        self.enfPhases = SIMD3(
            Double.random(in: 0..<(2 * .pi)),
            Double.random(in: 0..<(2 * .pi)),
            Double.random(in: 0..<(2 * .pi))
        )

        self.rmsAlphaAttack = 1.0 - exp(-1.0 / (0.003 * sr))
        self.rmsAlphaRelease = 1.0 - exp(-1.0 / (0.005 * sr))
        self.gateAttackStep = Float(1.0 / max(1.0, 0.005 * sr))
        self.gateReleaseStep = Float(1.0 / max(1.0, 0.060 * sr))
        self.gateHoldFrames = max(1, Int((0.220 * sr).rounded()))

        let totalDuck = max(16, Int((0.075 * sr).rounded()))
        let fadeDown = max(1, Int((0.003 * sr).rounded()))
        let fadeUp = max(1, Int((0.007 * sr).rounded()))
        self.duckFadeDownFrames = fadeDown
        self.duckFadeUpFrames = fadeUp
        self.duckHoldFrames = max(1, totalDuck - fadeDown - fadeUp)
        self.lookAheadFrames = max(1, Int((Self.lookAheadSeconds * sr).rounded()))
        self.duckTailFrames = max(1, Int((0.120 * sr).rounded()))
        self.mouseTailFrames = max(1, Int((0.028 * sr).rounded()))
        self.mouseLookBackFrames = min(self.lookAheadFrames, max(1, Int((0.048 * sr).rounded())))
        self.maxBlockFrames = max(1, Int((0.100 * sr).rounded()))
        self.currentHoldFrames = max(1, totalDuck - fadeDown - fadeUp)
        self.delayCapacity = self.lookAheadFrames * 2
        self.delayLine = .allocate(capacity: self.delayCapacity)
        self.delayLine.initialize(repeating: 0, count: self.delayCapacity)
        self.mouseTransientRing = .allocate(capacity: self.lookAheadFrames)
        self.mouseTransientRing.initialize(repeating: 0, count: self.lookAheadFrames)
    }

    /// Thread-safe trigger called from main/event thread on every keypress.
    /// Arms or seamlessly extends the ~75 ms keystroke ducking window.
    public func triggerKeystroke() {
        configLock.withLock { $0.pendingKeystrokeTrigger = true }
    }

    /// Thread-safe trigger called on mouse-down / mouse-up. Only ducks if a sharp acoustic click transient
    /// is present in the 60 ms look-ahead window, so silent trackpad taps during speech never cut voice out.
    public func triggerMouseClick() {
        configLock.withLock { $0.pendingMouseClickTrigger = true }
    }

    /// Resets filter, noise gate, and keystroke ducking state. Call only when audio processing is stopped.
    public func reset() {
        passwordTailRemaining = 0
        clearSignalPath()
        configLock.withLock {
            $0.pendingKeystrokeTrigger = false
            $0.pendingMouseClickTrigger = false
        }
    }

    private func clearSignalPath() {
        lpfState1Ch0 = BiquadState()
        lpfState2Ch0 = BiquadState()
        lpfState1Ch1 = BiquadState()
        lpfState2Ch1 = BiquadState()
        hpfState1Ch0 = BiquadState()
        hpfState2Ch0 = BiquadState()
        hpfState1Ch1 = BiquadState()
        hpfState2Ch1 = BiquadState()
        for i in enfNotchCoeffs.indices {
            enfNotchCh0[i] = BiquadState()
            enfNotchCh1[i] = BiquadState()
        }
        for i in 0..<Self.enfRingSize {
            enfRingCh0[i] = 0
            enfRingCh1[i] = 0
        }
        enfWritePos = 0
        rmsEnvelopeSq = 0
        gateGain = 0
        gateHoldRemaining = 0
        duckState = .idle
        lastDuckGain = 1.0
        delayLine.update(repeating: 0, count: delayCapacity)
        delayPos = 0
        mouseTransientRing.update(repeating: 0, count: lookAheadFrames)
        mouseTransientPos = 0
        mouseWatchRemaining = 0
        mousePrev1 = 0
        mousePrev2 = 0
        mouseHFBaseSq = 1e-7
    }

    /// Processes interleaved Float32 samples in-place. Lock-free and allocation-free inside the sample loop.
    public func process(samples: UnsafeMutablePointer<Float>, frameCount: Int, channels: Int) {
        guard frameCount > 0, channels > 0 else { return }

        let cfg = configLock.withLock { state -> Config in
            let snap = state
            state.pendingKeystrokeTrigger = false
            state.pendingMouseClickTrigger = false
            return snap
        }

        let totalSamples = frameCount * channels
        if cfg.passwordEntry {
            passwordTailRemaining = Int(Self.passwordTailSeconds * sampleRate)
        }
        if cfg.muted || passwordTailRemaining > 0 {
            if !cfg.passwordEntry { passwordTailRemaining = max(0, passwordTailRemaining - frameCount) }
            samples.initialize(repeating: 0.0, count: totalSamples)
            // Forget what is in the delay line too, or its 60 ms would come out after unmuting.
            clearSignalPath()
            return
        }

        let doDuck = cfg.keystrokeDucking || cfg.mouseClickDucking
        if doDuck {
            if cfg.keystrokeDucking, cfg.pendingKeystrokeTrigger {
                // Silence from the look-ahead before this block, through the block (the click sits somewhere in it),
                // plus a tail for the click's ring-out.
                currentHoldFrames = lookAheadFrames + min(frameCount, maxBlockFrames) + duckTailFrames
                armOrExtendDuck()
            }
            if cfg.mouseClickDucking, cfg.pendingMouseClickTrigger {
                // Check if an impulsive mechanical click already entered the look-ahead buffer in the last 48 ms.
                var sawRecentTransient = false
                var scanIdx = mouseTransientPos
                for _ in 0..<mouseLookBackFrames {
                    scanIdx -= 1
                    if scanIdx < 0 { scanIdx += lookAheadFrames }
                    if mouseTransientRing[scanIdx] != 0 {
                        sawRecentTransient = true
                        break
                    }
                }
                if sawRecentTransient {
                    currentHoldFrames = max(currentHoldFramesForActiveDuck, lookAheadFrames + mouseTailFrames)
                    armOrExtendDuck()
                    mouseWatchRemaining = 0
                } else {
                    // Also watch the next 48 ms in case the HID click event arrived slightly before the audio block.
                    mouseWatchRemaining = mouseLookBackFrames
                }
            }
        } else if case .idle = duckState {
            mouseWatchRemaining = 0
        } else {
            duckState = .idle
            lastDuckGain = 1.0
            mouseWatchRemaining = 0
        }

        let doLPF = cfg.lowPass8kHz
        let doENF = cfg.enfScrub
        let doGate = cfg.hardNoiseGate
        let invCh = 1.0 / Double(channels)
        let invSR = 1.0 / sampleRate

        let delayChannels = min(channels, 2)
        let delayLen = lookAheadFrames * delayChannels

        for frame in 0..<frameCount {
            let base = frame * channels

            if doDuck {
                let inMono: Float = channels >= 2 ? 0.5 * (samples[base] + samples[base + 1]) : samples[base]
                let d2 = inMono - 2.0 * mousePrev1 + mousePrev2
                mousePrev2 = mousePrev1
                mousePrev1 = inMono
                let d2Sq = d2 * d2
                let isImpulse = d2Sq > max(3.5e-6, mouseHFBaseSq * 14.0)
                if d2Sq < mouseHFBaseSq * 4.0 {
                    mouseHFBaseSq += 0.002 * (d2Sq - mouseHFBaseSq)
                } else {
                    mouseHFBaseSq += 0.0001 * (d2Sq - mouseHFBaseSq)
                }
                mouseHFBaseSq = max(1e-8, mouseHFBaseSq)
                mouseTransientRing[mouseTransientPos] = isImpulse ? 1 : 0
                mouseTransientPos += 1
                if mouseTransientPos >= lookAheadFrames { mouseTransientPos = 0 }

                if cfg.mouseClickDucking, mouseWatchRemaining > 0 {
                    mouseWatchRemaining -= 1
                    if isImpulse {
                        currentHoldFrames = max(currentHoldFramesForActiveDuck, lookAheadFrames + mouseTailFrames)
                        armOrExtendDuck()
                        mouseWatchRemaining = 0
                    }
                }

                for ch in 0..<delayChannels {
                    let idx = delayPos + ch
                    let delayed = delayLine[idx]
                    delayLine[idx] = samples[base + ch]
                    samples[base + ch] = delayed
                }
                delayPos += delayChannels
                if delayPos >= delayLen { delayPos = 0 }
            }

            if doLPF {
                let x0 = Double(samples[base])
                let y0 = lpfState2Ch0.process(lpfState1Ch0.process(x0, coeffs: lpfSection1), coeffs: lpfSection2)
                samples[base] = Float(y0)
                if channels >= 2 {
                    let x1 = Double(samples[base + 1])
                    let y1 = lpfState2Ch1.process(lpfState1Ch1.process(x1, coeffs: lpfSection1), coeffs: lpfSection2)
                    samples[base + 1] = Float(y1)
                }
            }

            if doENF {
                var y0 = hpfState2Ch0.process(hpfState1Ch0.process(Double(samples[base]), coeffs: hpfSection1), coeffs: hpfSection2)
                for i in enfNotchCoeffs.indices {
                    y0 = enfNotchCh0[i].process(y0, coeffs: enfNotchCoeffs[i])
                }
                enfRingCh0[enfWritePos] = Float(y0)

                let t = Double(enfClockSample) * invSR
                enfClockSample &+= 1
                // Slow wandering delay: 48 ± 23 samples (~1.0 ± 0.48 ms), ~0.65 cents peak pitch shift,
                // warps any higher mains harmonics (>240 Hz) by ±130 mHz out of lock with grid frequency databases.
                let wander = 12.5 * sin(2.0 * .pi * 0.083 * t + enfPhases.x)
                    + 6.8 * sin(2.0 * .pi * 0.137 * t + enfPhases.y)
                    + 3.6 * sin(2.0 * .pi * 0.211 * t + enfPhases.z)
                let delay = 48.0 + wander
                let readPos = Double(enfWritePos) - delay
                let rFloor = floor(readPos)
                let frac = Float(readPos - rFloor)
                let i1 = Int(rFloor) & Self.enfRingMask
                let i0 = (i1 - 1) & Self.enfRingMask
                let i2 = (i1 + 1) & Self.enfRingMask
                let i3 = (i1 + 2) & Self.enfRingMask
                samples[base] = Self.cubicInterp(enfRingCh0[i0], enfRingCh0[i1], enfRingCh0[i2], enfRingCh0[i3], frac)

                if channels >= 2 {
                    var y1 = hpfState2Ch1.process(hpfState1Ch1.process(Double(samples[base + 1]), coeffs: hpfSection1), coeffs: hpfSection2)
                    for i in enfNotchCoeffs.indices {
                        y1 = enfNotchCh1[i].process(y1, coeffs: enfNotchCoeffs[i])
                    }
                    enfRingCh1[enfWritePos] = Float(y1)
                    samples[base + 1] = Self.cubicInterp(enfRingCh1[i0], enfRingCh1[i1], enfRingCh1[i2], enfRingCh1[i3], frac)
                }
                enfWritePos = (enfWritePos + 1) & Self.enfRingMask
            }

            var gain: Float = 1.0
            if doGate {
                var sumSq = 0.0
                for ch in 0..<channels {
                    let s = Double(samples[base + ch])
                    sumSq += s * s
                }
                let meanSq = sumSq * invCh
                let alpha = meanSq > rmsEnvelopeSq ? rmsAlphaAttack : rmsAlphaRelease
                rmsEnvelopeSq += alpha * (meanSq - rmsEnvelopeSq)
                if rmsEnvelopeSq < 1e-24 { rmsEnvelopeSq = 0 }

                if rmsEnvelopeSq >= gateThresholdSq {
                    gateHoldRemaining = gateHoldFrames
                    gateGain = min(1.0, gateGain + gateAttackStep)
                } else if gateHoldRemaining > 0 {
                    gateHoldRemaining -= 1
                } else {
                    gateGain = max(0.0, gateGain - gateReleaseStep)
                    if gateGain < 1e-6 { gateGain = 0.0 }
                }
                gain = gateGain
            }

            if doDuck {
                let duckGain = stepDuckEnvelope()
                gain *= duckGain
            }

            if gain == 0.0 {
                for ch in 0..<channels {
                    samples[base + ch] = 0.0
                }
            } else if gain != 1.0 {
                for ch in 0..<channels {
                    samples[base + ch] *= gain
                }
            }
        }
    }

    /// Convenience overload for unit testing on Swift `[Float]` buffers.
    public func process(_ samples: inout [Float], channels: Int = 1) {
        guard channels > 0, !samples.isEmpty else { return }
        let frameCount = samples.count / channels
        samples.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            process(samples: base, frameCount: frameCount, channels: channels)
        }
    }

    @inline(__always)
    private static func cubicInterp(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, _ t: Float) -> Float {
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * t + c2) * t + c1) * t + c0
    }

    private var currentHoldFramesForActiveDuck: Int {
        if case .holding(let rem) = duckState { return rem }
        return 0
    }

    @inline(__always)
    private func armOrExtendDuck() {
        switch duckState {
        case .idle:
            duckState = .fadingDown(progress: 0, startGain: 1.0)
        case .fadingDown:
            break
        case .holding(let remaining):
            duckState = .holding(remaining: max(remaining, currentHoldFrames))
        case .fadingUp:
            duckState = .fadingDown(progress: 0, startGain: lastDuckGain)
        }
    }

    @inline(__always)
    private func stepDuckEnvelope() -> Float {
        switch duckState {
        case .idle:
            lastDuckGain = 1.0
            return 1.0

        case .fadingDown(let progress, let startGain):
            let next = progress + 1
            if next >= duckFadeDownFrames {
                duckState = .holding(remaining: currentHoldFrames)
                lastDuckGain = 0.0
                return 0.0
            }
            let t = Float(next) / Float(duckFadeDownFrames)
            let g = startGain * 0.5 * (1.0 + cos(Float.pi * t))
            duckState = .fadingDown(progress: next, startGain: startGain)
            lastDuckGain = g
            return g

        case .holding(let remaining):
            if remaining <= 1 {
                duckState = .fadingUp(progress: 0)
            } else {
                duckState = .holding(remaining: remaining - 1)
            }
            lastDuckGain = 0.0
            return 0.0

        case .fadingUp(let progress):
            let next = progress + 1
            if next >= duckFadeUpFrames {
                duckState = .idle
                lastDuckGain = 1.0
                return 1.0
            }
            let t = Float(next) / Float(duckFadeUpFrames)
            let g = 0.5 * (1.0 - cos(Float.pi * t))
            duckState = .fadingUp(progress: next)
            lastDuckGain = g
            return g
        }
    }
}

/// Lock-free single-producer single-consumer Float32 ring buffer bridging the physical input
/// AUHAL and the virtual output AUHAL, with a ~21 ms jitter pre-fill buffer so independent
/// hardware and virtual clocks never chop/buzz on buffer boundaries.
public final class AudioRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private var primed = false

    /// `capacity` must be a power of two (defaults to 32768 floats ≈ 341 ms stereo at 48 kHz).
    public init(capacity: Int = 32_768) {
        precondition(capacity > 0 && (capacity & (capacity - 1)) == 0, "Capacity must be a power of two")
        self.capacity = capacity
        self.mask = capacity - 1
        self.storage = .allocate(capacity: capacity)
        self.storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deallocate()
    }

    public func reset() {
        readIndex.store(0, ordering: .relaxed)
        writeIndex.store(0, ordering: .relaxed)
        primed = false
    }

    public func write(_ src: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let r = readIndex.load(ordering: .acquiring)
        let w = writeIndex.load(ordering: .relaxed)
        let free = capacity - (w - r)
        let toWrite = min(count, free) & ~1
        guard toWrite > 0 else { return }

        let start = w & mask
        let firstPart = min(toWrite, capacity - start)
        storage.advanced(by: start).update(from: src, count: firstPart)
        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            storage.update(from: src.advanced(by: firstPart), count: secondPart)
        }
        writeIndex.store(w + toWrite, ordering: .releasing)
    }

    public func read(
        _ dst: UnsafeMutablePointer<Float>,
        count: Int,
        primeSamples: Int = 2_048,
        maxBuffered: Int = 8_192
    ) {
        guard count > 0 else { return }
        let w = writeIndex.load(ordering: .acquiring)
        var r = readIndex.load(ordering: .relaxed)
        var available = w - r

        if !primed {
            let needed = max(count, primeSamples)
            if available < needed {
                dst.initialize(repeating: 0.0, count: count)
                return
            }
            primed = true
        }

        if available > maxBuffered, maxBuffered >= count {
            let targetFill = max(count, primeSamples) & ~1
            r = (w - targetFill) & ~1
            available = w - r
        }

        if available < count {
            primed = false
            dst.initialize(repeating: 0.0, count: count)
            return
        }

        let start = r & mask
        let firstPart = min(count, capacity - start)
        dst.update(from: storage.advanced(by: start), count: firstPart)
        let secondPart = count - firstPart
        if secondPart > 0 {
            dst.advanced(by: firstPart).update(from: storage, count: secondPart)
        }
        readIndex.store(r + count, ordering: .releasing)
    }
}
