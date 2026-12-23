import CoreVideo
import Foundation
import Vision

/// Finds the faces in a video stream, a few times a second and away from the frame queue, so that the
/// picture is never held up. Positions run from 0 to 1, measured from the top left.
public final class FaceFinder: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "tech.ripka.squelch.faces", qos: .userInitiated)
    private var busy = false
    private var lastStart = -Double.infinity
    private var found: (faces: [CGRect], time: Double)?
    private var small: CVPixelBuffer?
    private let waits: Bool

    /// `waits`: look in the same call, for recordings that are worked through faster than they were made.
    public init(waits: Bool = false) { self.waits = waits }

    /// The faces seen last. Nil when none was seen within `patience` seconds, or none ever.
    public func faces(in frame: CVPixelBuffer, at time: Double, patience: Double = 8) -> [CGRect]? {
        lock.lock()
        let firstCheck = lastStart == -.infinity
        let due = !busy && (firstCheck || time - lastStart >= 0.12 || time < lastStart)
        if due { busy = true; lastStart = time }
        lock.unlock()
        if due {
            // A small copy: the caller changes the frame while the search runs.
            if let copy = shrink(frame) {
                let work = { [self] in
                    let request = VNDetectFaceRectanglesRequest()
                    try? VNImageRequestHandler(cvPixelBuffer: copy).perform([request])
                    let boxes = (request.results ?? []).map(\.boundingBox).sorted { $0.width > $1.width }.prefix(4)
                        .map { CGRect(x: $0.minX, y: 1 - $0.maxY, width: $0.width, height: $0.height) }
                    lock.lock()
                    if !boxes.isEmpty { found = (Array(boxes), time) }
                    busy = false
                    lock.unlock()
                }
                // Check synchronously on the very first frame so frame 0 never misses a visible face.
                if waits || firstCheck { work() } else { queue.async(execute: work) }
            } else {
                lock.lock(); busy = false; lock.unlock()
            }
        }
        lock.lock(); defer { lock.unlock() }
        guard let found, abs(time - found.time) <= patience else { return nil }
        return found.faces
    }

    private func shrink(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
        let step = max(1, w / 640), sw = w / step, sh = h / step
        if small == nil || CVPixelBufferGetWidth(small!) != sw || CVPixelBufferGetHeight(small!) != sh {
            small = nil
            CVPixelBufferCreate(nil, sw, sh, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &small)
        }
        guard let small, CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard CVPixelBufferLockBaseAddress(small, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(small, []) }
        guard let from = CVPixelBufferGetBaseAddress(frame), let to = CVPixelBufferGetBaseAddress(small) else { return nil }
        let fromRow = CVPixelBufferGetBytesPerRow(frame), toRow = CVPixelBufferGetBytesPerRow(small)
        for y in 0..<sh {
            let a = (from + y * step * fromRow).assumingMemoryBound(to: UInt32.self), b = (to + y * toRow).assumingMemoryBound(to: UInt32.self)
            for x in 0..<sw { b[x] = a[x * step] }
        }
        return small
    }
}
