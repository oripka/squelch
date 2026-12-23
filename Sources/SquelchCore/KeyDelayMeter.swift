import Foundation
import Synchronization

/// Development measurement (`--measure-key-delay`): how far the audio has moved on by the time a key press
/// can silence it. Keeps counts per 5 ms range only: no keys, no key times, no order.
///
/// `eventDelay` is key press to our handler. `audioLead` is what decides whether sound leaks: the capture time
/// of the first audio block that sees the key, minus the time of the key press.
public final class KeyDelayMeter: @unchecked Sendable {
    public static let bucketMs = 5.0
    static let buckets = 100 // the last one is "495 ms or more"

    private let eventDelay = UnsafeMutablePointer<Int>.allocate(capacity: buckets) // key tap thread
    private let audioLead = UnsafeMutablePointer<Int>.allocate(capacity: buckets) // audio thread
    /// Bit pattern of the earliest key time not yet seen by the audio thread; 0 = none.
    private let pending = Atomic<UInt64>(0)
    private let started = Date()
    private let url: URL?
    /// Permission state, saved with the counts: zero counts mean nothing without it.
    public var notes: [String: Bool] = [:]

    public init(url: URL?) {
        self.url = url
        eventDelay.initialize(repeating: 0, count: Self.buckets)
        audioLead.initialize(repeating: 0, count: Self.buckets)
    }

    deinit { eventDelay.deallocate(); audioLead.deallocate() }

    static func bucket(_ seconds: Double) -> Int { min(buckets - 1, max(0, Int(seconds * 1000 / bucketMs))) }

    /// Times are seconds since boot, the clock of `NSEvent.timestamp`. Call before triggering the duck.
    public func keyPressed(at eventTime: Double, now: Double) {
        eventDelay[Self.bucket(now - eventTime)] += 1
        _ = pending.compareExchange(expected: 0, desired: eventTime.bitPattern, ordering: .acquiringAndReleasing)
    }

    /// Audio thread: `blockStart` is when the first sample of the block was captured.
    public func audioBlock(startingAt blockStart: Double) {
        let bits = pending.exchange(0, ordering: .acquiringAndReleasing)
        guard bits != 0 else { return }
        audioLead[Self.bucket(blockStart - Double(bitPattern: bits))] += 1
    }

    public var eventDelayCounts: [Int] { Array(UnsafeBufferPointer(start: eventDelay, count: Self.buckets)) }
    public var audioLeadCounts: [Int] { Array(UnsafeBufferPointer(start: audioLead, count: Self.buckets)) }

    public func save() {
        guard let url else { return }
        let doc: [String: Any] = [
            "minutes": (Date().timeIntervalSince(started) / 60).rounded(),
            "bucketMs": Self.bucketMs,
            "eventDelay": eventDelayCounts,
            "audioLead": audioLeadCounts,
            "notes": notes,
        ]
        try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]).write(to: url, options: .atomic)
    }
}
