// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Testing

/// A slider's detents hold the thumb as a drag passes close: zero from
/// further off, each tick mark from nearer, and nothing between them. The
/// ends of the range can always be reached.
struct SliderDetentsTests {
    private typealias Landing = SliderDetents.Landing

    /// A track of 400 points over -10...10: twenty points to the unit, so
    /// zero reaches 0.4 to each side and a tick mark 0.125.
    private let detents = SliderDetents(range: -10...10, trackWidth: 400, ticks: [-10, -5, 0, 5, 10])

    @Test func zeroHoldsTheThumbFromFurtherOffThanATickMarkDoes() {
        #expect(detents.landing(for: 0.39) == Landing(value: 0, detent: .zero))
        #expect(detents.landing(for: -0.39) == Landing(value: 0, detent: .zero))
        #expect(detents.landing(for: 0.41) == Landing(value: 0.41, detent: nil))

        #expect(detents.landing(for: 5.12) == Landing(value: 5, detent: .tick))
        #expect(detents.landing(for: 4.88) == Landing(value: 5, detent: .tick))
        #expect(detents.landing(for: 5.2) == Landing(value: 5.2, detent: nil), "zero would have held it")
    }

    @Test func betweenDetentsTheThumbGoesWhereThePointerIs() {
        #expect(detents.landing(for: 2.3) == Landing(value: 2.3, detent: nil))
        #expect(detents.landing(for: -7.77) == Landing(value: -7.77, detent: nil))
    }

    @Test func aReachIsSoManyPointsHoweverWideTheRange() {
        // The same track over a range a thousand times as wide.
        let wide = SliderDetents(range: -10_000...10_000, trackWidth: 400, ticks: [-10_000, -5_000, 0, 5_000, 10_000])
        #expect(wide.landing(for: 390) == Landing(value: 0, detent: .zero))
        #expect(wide.landing(for: 410) == Landing(value: 410, detent: nil))
        #expect(wide.landing(for: 5_120) == Landing(value: 5_000, detent: .tick))
    }

    @Test func zeroTakesTheThumbFromATickMarkInsideItsReach() {
        // Marks five points to either side of zero, inside its eight.
        let close = SliderDetents(range: -10...10, trackWidth: 400, ticks: [-0.25, 0, 0.25])
        #expect(close.landing(for: 0.25) == Landing(value: 0, detent: .zero))
        #expect(close.landing(for: -0.3) == Landing(value: 0, detent: .zero))
        // Past zero's reach the mark is out of its own too: only Option
        // puts the thumb on it.
        #expect(close.landing(for: 0.41) == Landing(value: 0.41, detent: nil))
    }

    @Test func aTickMarkDrawnAtZeroIsZerosDetent() {
        #expect(detents.landing(for: 0.3) == Landing(value: 0, detent: .zero))
        #expect(!detents.isOnTick(0))
        #expect(detents.isOnTick(5))
        #expect(!detents.isOnTick(4.9))
    }

    @Test func crowdedTickMarksLeaveHalfTheTrackBetweenThemFree() {
        // Marks five points apart: each reaches a quarter of that gap.
        let crowded = SliderDetents(range: -10...10, trackWidth: 400, ticks: [2, 2.25, 2.5, 2.75, 3])
        #expect(crowded.landing(for: 2.31) == Landing(value: 2.25, detent: .tick))
        #expect(crowded.landing(for: 2.32) == Landing(value: 2.32, detent: nil))
        #expect(crowded.landing(for: 2.375) == Landing(value: 2.375, detent: nil), "midway")
        #expect(crowded.landing(for: 2.44) == Landing(value: 2.5, detent: .tick))
    }

    @Test func aRangeThatStopsAtZeroHasNoDeepDetentThere() {
        // Forty points to the unit: zero's reach would be 0.2.
        let positive = SliderDetents(range: 0...10, trackWidth: 400, ticks: [0, 5, 10])
        #expect(positive.landing(for: 0.19) == Landing(value: 0.19, detent: nil))
        // The end has its tick mark's, like any other.
        #expect(positive.landing(for: 0.05) == Landing(value: 0, detent: .tick))
    }

    @Test func theEndsCanAlwaysBeReached() {
        // Zero eight points from the lower end: its reach stops halfway.
        let lopsided = SliderDetents(range: -0.2...10, trackWidth: 408, ticks: [-0.2, 0, 5, 10])
        #expect(lopsided.landing(for: -0.2) == Landing(value: -0.2, detent: nil))
        #expect(lopsided.landing(for: -5) == Landing(value: -0.2, detent: nil), "past the end is the end")
        #expect(lopsided.landing(for: -0.12) == Landing(value: -0.12, detent: nil), "track to stop short on")
        #expect(lopsided.landing(for: -0.09) == Landing(value: 0, detent: .zero))
        #expect(lopsided.landing(for: 10) == Landing(value: 10, detent: nil))
        #expect(lopsided.landing(for: 11) == Landing(value: 10, detent: nil))
    }

    @Test func aTrackWithNoLengthHasNoDetents() {
        let flat = SliderDetents(range: -1...1, trackWidth: 0, ticks: [-1, 0, 1])
        #expect(flat.landing(for: 0.01) == Landing(value: 0.01, detent: nil))
        #expect(!flat.isOnTick(1))

        let point = SliderDetents(range: 3...3, trackWidth: 400, ticks: [3])
        #expect(point.landing(for: 3) == Landing(value: 3, detent: nil))
    }
}
