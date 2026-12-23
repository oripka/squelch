import XCTest
@testable import SquelchCore

final class PulseReaderTests: XCTestCase {
    /// 20 s of skin colour from a camera that first settles its brightness, with noise, slow light changes and a pulse.
    private func video(bpm: Double, strength: Double, seed: UInt64) -> [PulseReader.Sample] {
        var state = seed
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 33) / Double(UInt32.max >> 1) * 2 - 1
        }
        var light = 0.0
        return (0..<550).map { i in
            let t = Double(i) / 27.3
            light += random() * 0.002
            let pulse = strength * sin(2 * .pi * bpm / 60 * t)
            let skin = SIMD3(161.0, 136, 116) + SIMD3(0.35, 1, 0.6) * pulse
            return .init(time: t, colour: skin * (1 + 0.25 * exp(-t / 1.5) + light) + SIMD3(random(), random(), random()) * 0.25)
        }
    }

    /// Moving once spoils a few seconds, not the whole recording.
    func testAMovementDoesNotHideThePulse() throws {
        var moved = video(bpm: 66, strength: 0.5, seed: 9)
        for i in moved.indices where i > 270 { moved[i].colour -= SIMD3(4, 9, 11) * (1 - exp(-Double(i - 270) / 12)) }
        XCTAssertEqual(try XCTUnwrap(PulseReader.beatsPerMinute(moved)), 66, accuracy: 4)
    }

    func testReadsThePulse() throws {
        for (i, bpm) in [55.0, 64, 72, 88, 110, 135].enumerated() {
            let read = try XCTUnwrap(PulseReader.beatsPerMinute(video(bpm: bpm, strength: 0.5, seed: UInt64(i + 1))), "\(bpm)")
            XCTAssertEqual(read, bpm, accuracy: 4)
        }
    }

    /// The old measurement named 48 to 50 beats whenever only the light changed.
    func testNamesNoPulseWhenThereIsNone() {
        let named = (1...40).filter { PulseReader.beatsPerMinute(video(bpm: 70, strength: 0, seed: UInt64($0 * 77))) != nil }
        XCTAssertLessThanOrEqual(named.count, 2)
    }

    func testTooShortIsNotMeasured() {
        XCTAssertNil(PulseReader.beatsPerMinute(Array(video(bpm: 70, strength: 1, seed: 3).prefix(300))))
        XCTAssertNil(PulseReader.beatsPerMinute([]))
    }

    /// The protected side is judged strictly: a third of the ways is enough, clear or not.
    func testAWeakLeakCounts() {
        XCTAssertTrue(PulseAttack.Findings(clear: [], strongest: [58, 57, 59, 90, 120, 134, 48, 100]).shows(58))
        XCTAssertFalse(PulseAttack.Findings(clear: [], strongest: [58, 134, 128, 90, 120, 134, 48, 100]).shows(58))
        XCTAssertFalse(PulseAttack.Findings().shows(58))
    }

    func testSeveralWaysHaveToAgree() {
        XCTAssertEqual(try XCTUnwrap(PulseAttack.agreed([71, 72, 73, 120])), 72, accuracy: 0.01)
        XCTAssertNil(PulseAttack.agreed([71, 72]))
        XCTAssertNil(PulseAttack.agreed([60, 61, 62, 90, 91, 92]))
        XCTAssertNil(PulseAttack.agreed([]))
    }
}
