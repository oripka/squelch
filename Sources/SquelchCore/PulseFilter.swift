import CoreVideo
import Foundation
import simd

/// Takes the pulse out of the faces in webcam frames, then covers what is left with a random mask.
///
/// A mask alone does not hold: a pulse is one steady tone that stands out of any mask weak enough to stay
/// invisible. So the colour change of the skin is measured from frame to frame and subtracted from the
/// same frame, without delay, in a grid that follows the face.
///
/// Both stay on the face. A mask that also lies on a warm wall can be read there and subtracted from the face.
/// For the same reason it is not the same everywhere on the face: part of it runs across, part of it down.
///
/// One instance per video stream. Not thread-safe: call it from the queue that delivers the frames.
public final class PulseFilter {
    static let columns = 6, rows = 6
    /// Largest correction in 8-bit steps, only a safety stop. A pulse is about 0.3 to 1.
    static let maxCorrection: Float = 18
    /// How fast a measured change is forgotten. Slower takes out more of the pulse, but keeps more of a change
    /// of light. So large changes, from this many steps on, are forgotten ever faster. A hard limit instead
    /// would let the pulse through for as long as it is reached, and moving shadows reach it all the time.
    static let forgetHz = 0.035
    static let largeChange: Float = 9
    /// Larger differences between two frames are movement (8-bit steps).
    static let stillLimit: Int32 = 32
    /// Colours this far from the middle of the face (Cb and Cr steps added up) are still fully skin, and no longer.
    static let sameSkin = 34, otherColour = 46
    /// The parts of the mask that run across and down the face, against the part that is the same everywhere.
    static let slope: Float = 0.6

    private struct Face {
        var target: CGRect
        var box: CGRect
        var change = [SIMD3<Float>](repeating: .zero, count: columns * rows)
        /// Mean Cb and Cr in the middle of the face.
        var tone: SIMD2<Double>?
        let even: PulseScrubber, across: PulseScrubber, down: PulseScrubber
    }

    private let mask: PulseScrubber?
    private let finder: FaceFinder
    private var states: [Face] = []
    private var previous: UnsafeMutablePointer<UInt8>?
    private var size = (width: 0, height: 0, stride: 0)
    private var lastTime: CFAbsoluteTime?

    /// `mask`: a known mask for tests. Otherwise every face gets its own, drawn at random.
    public init(mask: PulseScrubber? = nil, finder: FaceFinder = FaceFinder()) { self.mask = mask; self.finder = finder }
    deinit { previous?.deallocate() }

    /// Changes a `kCVPixelFormatType_32BGRA` frame in place. `faces`: where they are, if already known.
    public func process(_ pixelBuffer: CVPixelBuffer, at time: CFAbsoluteTime, mode: PulseScrubber.Mode, faces known: [CGRect]? = nil) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        guard w >= 32, h >= 32 else { return }
        // When a face turns away briefly, FaceFinder holds its last box; when no face is present at all,
        // leave the room untouched rather than modulating warm walls.
        follow(known ?? finder.faces(in: pixelBuffer, at: time) ?? [], elapsed: lastTime.map { time - $0 } ?? 0)

        guard !states.isEmpty else {
            lastTime = time
            return
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let base = address.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let elapsed = lastTime.map { time - $0 } ?? 0
        lastTime = time
        let fresh = size != (w, h, stride) || elapsed <= 0 || elapsed > 0.5
        if size != (w, h, stride) {
            previous?.deallocate()
            previous = .allocate(capacity: h * stride)
            size = (w, h, stride)
        }
        guard let previous else { return }

        let areas = states.map { Area($0.box, w, h, whole: false) }
        for i in states.indices {
            if fresh { states[i].change = states[i].change.map { _ in .zero } } else {
                measure(&states[i], areas[i], base, previous, stride, elapsed)
            }
        }
        memcpy(previous, base, h * stride)
        for i in states.indices { apply(states[i], areas[i], base, stride, time, mode) }
    }

    /// Each face keeps its grid while it moves. New ones start at zero, lost ones are dropped.
    private func follow(_ faces: [CGRect], elapsed: Double) {
        var left = states
        states = faces.map { face in
            if let i = left.firstIndex(where: { abs($0.target.midX - face.midX) < face.width / 2 && abs($0.target.midY - face.midY) < face.height / 2 && $0.target.width < face.width * 2 && face.width < $0.target.width * 2 }) {
                var state = left.remove(at: i)
                state.target = face
                let t = 1 - exp(-max(0, min(1, elapsed)) / 0.2)
                func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { abs(a - b) < 1e-5 ? b : a + (b - a) * t }
                state.box = CGRect(x: mix(state.box.minX, face.minX), y: mix(state.box.minY, face.minY), width: mix(state.box.width, face.width), height: mix(state.box.height, face.height))
                return state
            }
            return Face(target: face, box: face, even: mask ?? PulseScrubber(), across: PulseScrubber(), down: PulseScrubber())
        }
    }

    /// The part of the picture that belongs to one face: from the hair to below the chin, with a soft round edge.
    private struct Area {
        let x: Range<Int>, y: Range<Int>
        let left: Float, top: Float, width: Float, height: Float
        let inner: (x: Range<Int>, y: Range<Int>)
        let whole: Bool

        init(_ face: CGRect, _ w: Int, _ h: Int, whole: Bool) {
            self.whole = whole
            let box = whole ? face : CGRect(x: face.minX - face.width * 0.14, y: face.minY - face.height * 0.28, width: face.width * 1.28, height: face.height * 1.7)
            left = Float(box.minX) * Float(w); top = Float(box.minY) * Float(h)
            width = max(8, Float(box.width) * Float(w)); height = max(8, Float(box.height) * Float(h))
            func clip(_ a: Float, _ b: Float, _ n: Int) -> Range<Int> { let lo = max(0, min(n, Int(a))); return lo..<max(lo, min(n, Int(b))) }
            x = clip(left, left + width, w); y = clip(top, top + height, h)
            let f = face.insetBy(dx: face.width * 0.22, dy: face.height * 0.2)
            inner = (clip(Float(f.minX) * Float(w), Float(f.maxX) * Float(w), w), clip(Float(f.minY) * Float(h), Float(f.maxY) * Float(h), h))
        }

        /// 0 to 16 for a place given as fractions of the area: 16 inside, falling at the edge.
        @inline(__always) static func edge(_ u4: Float, _ v4: Float) -> Int { max(0, min(16, Int((1 - u4 - v4) * 64))) }
        func across(_ x: Int) -> Float { let u = (Float(x) + 0.5 - left) / width * 2 - 1; return whole ? 0 : u * u * u * u }
        func down(_ y: Int) -> Float { let v = (Float(y) + 0.5 - top) / height * 2 - 1; return whole ? 0 : v * v * v * v }
    }

    /// Skin, and of the colour of this face: 0 to 16. A beige wall or a brown coat is skin-coloured too.
    @inline(__always)
    private static func weight(_ r: Int, _ g: Int, _ b: Int, _ cb0: Int, _ cr0: Int, _ own: Bool) -> Int {
        let skin = PulseScrubber.skinWeight16(r: r, g: g, b: b)
        if skin == 0 || !own { return skin }
        let cb = 128 + ((-43 * r - 85 * g + 128 * b) >> 8), cr = 128 + ((128 * r - 107 * g - 21 * b) >> 8)
        let far = abs(cb - cb0) + abs(cr - cr0)
        if far <= sameSkin { return skin }
        if far >= otherColour { return 0 }
        return skin * (otherColour - far) / (otherColour - sameSkin)
    }

    /// Adds this frame's change to every part of the grid.
    private func measure(_ face: inout Face, _ area: Area, _ base: UnsafeMutablePointer<UInt8>, _ old: UnsafeMutablePointer<UInt8>, _ stride: Int, _ elapsed: Double) {
        if !area.whole { updateTone(&face, area, base, stride) }
        let own = face.tone != nil && !area.whole
        let cb0 = Int((face.tone?.x ?? 0).rounded()), cr0 = Int((face.tone?.y ?? 0).rounded())
        // About 60,000 samples a face are plenty, whatever its size.
        let step = max(1, Int((Double(area.x.count * area.y.count) / 60_000).squareRoot().rounded(.up)))
        var sums = [SIMD4<Int32>](repeating: .zero, count: Self.columns * Self.rows)
        let across = Swift.stride(from: area.x.lowerBound, to: area.x.upperBound, by: step).map { x in
            (x: x, far: area.across(x), column: min(Self.columns - 1, max(0, Int((Float(x) - area.left) / area.width * Float(Self.columns)))))
        }
        for y in Swift.stride(from: area.y.lowerBound, to: area.y.upperBound, by: step) {
            let row = base + y * stride, before = old + y * stride, far = area.down(y)
            let tileRow = min(Self.rows - 1, max(0, Int((Float(y) - area.top) / area.height * Float(Self.rows)))) * Self.columns
            for s in across where Area.edge(s.far, far) > 0 {
                let p = row + s.x * 4, o = before + s.x * 4
                let b = Int32(p[0]), g = Int32(p[1]), r = Int32(p[2])
                let db = b - Int32(o[0]), dg = g - Int32(o[1]), dr = r - Int32(o[2])
                if abs(db) <= Self.stillLimit, abs(dg) <= Self.stillLimit, abs(dr) <= Self.stillLimit,
                   Self.weight(Int(r), Int(g), Int(b), cb0, cr0, own) > 0 {
                    sums[tileRow + s.column] &+= SIMD4(dr, dg, db, 1)
                }
            }
        }
        let all = sums.reduce(SIMD4<Int32>.zero, &+)
        guard all.w > 50 else {
            face.change = face.change.map { $0 * 0.9 }
            return
        }
        // The face as a whole, for parts with little skin: they lean on it.
        let whole = SIMD3<Float>(Float(all.x), Float(all.y), Float(all.z)) / Float(all.w)
        let limit = SIMD3<Float>(repeating: Self.maxCorrection), lean: Float = 30
        let leak = Float(2 * .pi * Self.forgetHz * elapsed)
        for i in sums.indices {
            let s = sums[i]
            let change = (SIMD3<Float>(Float(s.x), Float(s.y), Float(s.z)) + whole * lean) / (Float(s.w) + lean)
            let size = simd_length(face.change[i]) / Self.largeChange
            face.change[i] = simd_clamp(face.change[i] * exp(-leak * (1 + size * size * size * size)) + change, -limit, limit)
        }
    }

    private func updateTone(_ face: inout Face, _ area: Area, _ base: UnsafeMutablePointer<UInt8>, _ stride: Int) {
        let step = max(1, Int((Double(area.inner.x.count * area.inner.y.count) / 2_000).squareRoot()))
        var sum = SIMD2<Double>.zero, n = 0.0
        for y in Swift.stride(from: area.inner.y.lowerBound, to: area.inner.y.upperBound, by: step) {
            for x in Swift.stride(from: area.inner.x.lowerBound, to: area.inner.x.upperBound, by: step) {
                let p = base + y * stride + x * 4, b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                guard PulseScrubber.skinWeight16(r: r, g: g, b: b) == 16 else { continue }
                sum += SIMD2(Double(128 + ((-43 * r - 85 * g + 128 * b) >> 8)), Double(128 + ((128 * r - 107 * g - 21 * b) >> 8))); n += 1
            }
        }
        guard n > 100 else { return }
        face.tone = face.tone.map { $0 * 0.97 + sum / n * 0.03 } ?? sum / n
    }

    /// Takes the measured change off the skin of one face and puts the mask on. This touches every pixel there.
    private func apply(_ face: Face, _ area: Area, _ base: UnsafeMutablePointer<UInt8>, _ stride: Int, _ time: CFAbsoluteTime, _ mode: PulseScrubber.Mode) {
        guard !area.x.isEmpty, !area.y.isEmpty else { return }
        let columns = Self.columns, rows = Self.rows
        let even = face.even.sampleDelta(at: time, mode: mode) * 255
        // A known mask is for tests that take it off again: it has no slopes.
        let across = mask == nil ? face.across.sampleDelta(at: time, mode: .broadbandMask) * 255 * Self.slope : .zero
        let down = mask == nil ? face.down.sampleDelta(at: time, mode: .broadbandMask) * 255 * Self.slope : .zero
        let delta = (0..<columns * rows).map { i -> SIMD3<Float> in
            let u = (Float(i % columns) + 0.5) / Float(columns) * 2 - 1, v = (Float(i / columns) + 0.5) / Float(rows) * 2 - 1
            return even + across * u + down * v - face.change[i]
        }
        let own = face.tone != nil && !area.whole
        let cb0 = Int((face.tone?.x ?? 0).rounded()), cr0 = Int((face.tone?.y ?? 0).rounded())
        // For every column: its distance from the middle, and between which two parts of the grid it lies.
        let places = area.x.map { x -> (far: Float, tile: Int, part: Float) in
            let f = max(0, min(Float(columns - 1), (Float(x) + 0.5 - area.left) / area.width * Float(columns) - 0.5)), i = min(columns - 2, Int(f))
            return (area.across(x), i, f - Float(i))
        }
        let frame = UnsafeSendable(base)
        let bands = 4, count = area.y.count
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            Self.dither.withUnsafeBufferPointer { dither in places.withUnsafeBufferPointer { places in
                var line = [SIMD3<Float>](repeating: .zero, count: columns)
                for y in (area.y.lowerBound + band * count / bands)..<(area.y.lowerBound + (band + 1) * count / bands) {
                    let f = max(0, min(Float(rows - 1), (Float(y) + 0.5 - area.top) / area.height * Float(rows) - 0.5)), j = min(rows - 2, Int(f)), v = f - Float(j)
                    for i in 0..<columns { line[i] = (delta[j * columns + i] * (1 - v) + delta[(j + 1) * columns + i] * v) * 64 }
                    let row = frame.value + y * stride, dots = dither.baseAddress! + (y & 7) * 8, far = area.down(y)
                    for k in 0..<places.count {
                        let place = places[k], edge = Area.edge(place.far, far)
                        if edge == 0 { continue }
                        let x = area.x.lowerBound + k, p = row + x * 4
                        let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                        let weight = Self.weight(r, g, b, cb0, cr0, own) * edge
                        if weight == 0 { continue }
                        let d = line[place.tile] + (line[place.tile + 1] - line[place.tile]) * place.part, dot = dots[x & 7]
                        p[0] = UInt8(truncatingIfNeeded: max(0, min(255, b + ((Int(d.z) * weight + dot) >> 14))))
                        p[1] = UInt8(truncatingIfNeeded: max(0, min(255, g + ((Int(d.y) * weight + dot) >> 14))))
                        p[2] = UInt8(truncatingIfNeeded: max(0, min(255, r + ((Int(d.x) * weight + dot) >> 14))))
                    }
                }
            } }
        }
    }

    private struct UnsafeSendable: @unchecked Sendable {
        let value: UnsafeMutablePointer<UInt8>
        init(_ value: UnsafeMutablePointer<UInt8>) { self.value = value }
    }

    /// 8×8 ordered dither, so that changes far below one 8-bit step survive in the average.
    private static let dither: [Int] = (0..<64).map { i in
        let x = i & 7, y = i >> 3
        var v = 0
        for bit in 0..<3 {
            let a = (x >> bit) & 1, b = (y >> bit) & 1
            v |= ((a ^ b) << 1 | b) << (2 * (2 - bit))
        }
        return v * 256 + 128
    }
}
