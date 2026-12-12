// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import Testing

/// A tap under the user's finger as a drag brings what it moves somewhere
/// new: a tick for a panel taking another place in the stack and for a
/// slider's thumb dropping into a tick mark's detent, a firmer tap for a
/// slider coming to zero or meeting an end of its range. One for each
/// arrival, none for staying, and no ticks faster than a steady pace.
@MainActor
struct DragHapticsTests {
    /// Seconds well past both limits, so a test of one rule isn't held up by
    /// the other.
    private let apart = DragFeedback.repeatInterval + 0.1

    /// Holds the feedback so `#expect` can ask it: the macro can't call a
    /// mutating method on a variable.
    private final class Drag {
        var feedback = DragFeedback()

        init(beginningOn landing: DragLanding?) {
            feedback.dragBegan(on: landing)
        }

        func to(_ landing: DragLanding?, at time: TimeInterval) -> Bool {
            feedback.dragged(to: landing, at: time)
        }
    }

    // MARK: - A panel dragged through the stack

    @Test func aPanelTicksAtEachNewPlace() {
        let drag = Drag(beginningOn: .place(1))
        #expect(!drag.to(.place(1), at: 0), "where it began")
        #expect(drag.to(.place(2), at: apart))
        #expect(!drag.to(.place(2), at: 2 * apart), "still there")
        #expect(drag.to(.place(3), at: 3 * apart), "straight on to the next")
        #expect(drag.to(.place(2), at: 4 * apart), "and back")
        #expect(drag.to(.place(1), at: 5 * apart), "to where it began, which is new again")
    }

    @Test func aPanelFlungPastSeveralTicksAtASteadyPace() {
        let drag = Drag(beginningOn: .place(0))
        // A new place every 30 ms.
        let times = (1...10).map { Double($0) * 0.03 }
        let ticked = times.enumerated().filter { index, time in
            drag.to(.place(index + 1), at: time)
        }.map(\.element)
        #expect(ticked.count < times.count && ticked.count > 1)
        for (earlier, later) in zip(ticked, ticked.dropFirst()) {
            #expect(later - earlier >= DragFeedback.minimumInterval)
        }
    }

    @Test func aPointerTremblingWhereTwoPanelsTradeTicksOnceForEachSide() {
        let drag = Drag(beginningOn: .place(1))
        #expect(drag.to(.place(2), at: 0))
        // The two trade back and forth as the pointer trembles on the line.
        #expect(drag.to(.place(1), at: 0.1), "back in its own place, once")
        #expect(!drag.to(.place(2), at: 0.2))
        #expect(!drag.to(.place(1), at: 0.3))
        #expect(!drag.to(.place(2), at: 0.4))
        #expect(drag.to(.place(1), at: 0.1 + apart), "a deliberate return")
    }

    // MARK: - A slider's thumb

    @Test func theStopsOfASliderAreItsEndsAndZeroBetweenThem() {
        #expect(DragLanding.sliderStop(at: 0, in: -1...1) == .zero)
        #expect(DragLanding.sliderStop(at: -0.0, in: -1...1) == .zero)
        #expect(DragLanding.sliderStop(at: 1e-9, in: -1...1) == nil, "beside zero is not on it")
        #expect(DragLanding.sliderStop(at: 0.5, in: -1...1) == nil)
        #expect(DragLanding.sliderStop(at: 1, in: -1...1) == .maximum)
        #expect(DragLanding.sliderStop(at: -1, in: -1...1) == .minimum)
        // Zero at an end is that end: one arrival, the firmer one.
        #expect(DragLanding.sliderStop(at: 0, in: 0...10) == .minimum)
        #expect(DragLanding.sliderStop(at: 0, in: -10...0) == .maximum)
        // A value from outside the range sits at the end it is past.
        #expect(DragLanding.sliderStop(at: 12, in: 0...10) == .maximum)
        #expect(DragLanding.sliderStop(at: 0, in: 2...10) == .minimum)
        #expect(DragLanding.sliderStop(at: 3, in: 3...3) == nil, "no range, no ends")
        #expect(DragLanding.sliderStop(at: .nan, in: -1...1) == nil)

        #expect(DragLanding.place(4).event == .tick)
        #expect(DragLanding.tick(0.5).event == .tick)
        #expect(DragLanding.zero.event == .stop)
        #expect(DragLanding.minimum.event == .stop)
        #expect(DragLanding.maximum.event == .stop)
    }

    @Test func aTickMarkHoldingTheThumbIsAStopOfItsOwn() {
        #expect(DragLanding.sliderStop(at: 0.5, in: -1...1, onTick: true) == .tick(0.5))
        #expect(DragLanding.sliderStop(at: 0.5, in: -1...1, onTick: false) == nil)
        #expect(DragLanding.tick(0.5) != DragLanding.tick(0.25), "each mark is its own arrival")
        // A mark at zero or at an end is zero or the end: the firmer tap.
        #expect(DragLanding.sliderStop(at: 0, in: -1...1, onTick: true) == .zero)
        #expect(DragLanding.sliderStop(at: 1, in: -1...1, onTick: true) == .maximum)
        #expect(DragLanding.sliderStop(at: -1, in: -1...1, onTick: true) == .minimum)
    }

    @Test func aThumbSweptAlongItsTickMarksTicksAtASteadyPace() {
        let drag = Drag(beginningOn: nil)
        // A new mark every 30 ms.
        let times = (1...10).map { Double($0) * 0.03 }
        let ticked = times.enumerated().filter { index, time in
            drag.to(.tick(Double(index)), at: time)
        }.map(\.element)
        #expect(ticked.count < times.count && ticked.count > 1)
        for (earlier, later) in zip(ticked, ticked.dropFirst()) {
            #expect(later - earlier >= DragFeedback.minimumInterval)
        }
    }

    @Test func aPointerTremblingAtTheEdgeOfADetentTicksOnce() {
        let drag = Drag(beginningOn: nil)
        #expect(drag.to(.tick(0.5), at: 0))
        // The thumb drops in and comes out as the pointer trembles there.
        #expect(!drag.to(nil, at: 0.1))
        #expect(!drag.to(.tick(0.5), at: 0.2))
        #expect(!drag.to(nil, at: 0.3))
        #expect(!drag.to(.tick(0.5), at: 0.4))
        #expect(!drag.to(nil, at: 0.5))
        #expect(drag.to(.tick(0.5), at: 0.4 + apart), "a deliberate return")
    }

    @Test func aSliderComingToZeroTaps() {
        let drag = Drag(beginningOn: nil)
        #expect(!drag.to(nil, at: 0), "between its stops")
        #expect(drag.to(.zero, at: apart))
        #expect(!drag.to(.zero, at: 2 * apart), "resting on it")
        #expect(!drag.to(nil, at: 3 * apart), "leaving taps nothing")
        #expect(drag.to(.zero, at: 4 * apart), "back on it")
    }

    @Test func aSliderHeldAgainstItsEndTapsOnce() {
        let drag = Drag(beginningOn: nil)
        #expect(drag.to(.maximum, at: 0))
        // The pointer keeps pushing past the end; the thumb stays on it.
        for step in 1...40 {
            #expect(!drag.to(.maximum, at: Double(step) * 0.1))
        }
        #expect(!drag.to(nil, at: 5))
        #expect(drag.to(.minimum, at: 6), "the other end is the same event")
    }

    @Test func aDragBegunOnAStopTakesNoTapForIt() {
        let atTheEnd = Drag(beginningOn: .maximum)
        #expect(!atTheEnd.to(.maximum, at: 0), "pushed further against the end it was on")
        #expect(!atTheEnd.to(nil, at: apart))
        #expect(atTheEnd.to(.maximum, at: 2 * apart), "brought back to it")

        let onZero = Drag(beginningOn: .zero)
        #expect(!onZero.to(.zero, at: 0))
        #expect(onZero.to(.minimum, at: apart))
    }

    @Test func aPointerTremblingAtTheEndOfASliderTapsOnce() {
        let drag = Drag(beginningOn: nil)
        #expect(drag.to(.maximum, at: 0))
        // The thumb comes off the end and back as the pointer trembles there.
        #expect(!drag.to(nil, at: 0.1))
        #expect(!drag.to(.maximum, at: 0.2))
        #expect(!drag.to(nil, at: 0.3))
        #expect(!drag.to(.maximum, at: 0.4))
        #expect(!drag.to(nil, at: 0.5))
        #expect(drag.to(.maximum, at: 0.4 + apart), "a deliberate return")
    }

    @Test func aThumbThrownAcrossTheTickMarksStillTapsAtZeroAndAtTheEnd() {
        let drag = Drag(beginningOn: nil)
        #expect(drag.to(.tick(1), at: 0))
        #expect(drag.to(.zero, at: 0.01), "zero is not held to the ticks' pace")
        #expect(!drag.to(.tick(-1), at: 0.02), "a tick is")
        #expect(drag.to(.minimum, at: 0.03), "nor is the end")
    }

    // MARK: - Playing them

    private final class Played {
        var events: [HapticEvent] = []
        var locations: [CGPoint?] = []
    }

    private func haptics(played: Played, time: @escaping () -> TimeInterval) -> DragHaptics {
        DragHaptics(clock: time, performer: { event, location in
            played.events.append(event)
            played.locations.append(location)
        })
    }

    @Test func theTapPlaysWhereThePointerIs() {
        let played = Played()
        var now = 0.0
        let panel = haptics(played: played, time: { now })
        panel.dragBegan(on: .place(0))
        panel.dragged(to: .place(0), at: CGPoint(x: 10, y: 10))
        now += apart
        panel.dragged(to: .place(1), at: CGPoint(x: 40, y: 50))
        now += apart
        panel.dragged(to: .place(1), at: CGPoint(x: 41, y: 90))
        #expect(played.events == [.tick])
        #expect(played.locations == [CGPoint(x: 40, y: 50)])
    }

    @Test func aSliderPlaysATickAtItsMarksAndAFirmerTapAtZeroAndItsEnds() {
        let played = Played()
        var now = 0.0
        let slider = haptics(played: played, time: { now })
        let range = -5.0...5.0
        let marks: Set<Double> = [-5, -2.5, 0, 2.5, 5]
        // The thumb's values as a drag takes it from 3 down to the end, on
        // past it, and back up to the other.
        slider.dragBegan(on: DragLanding.sliderStop(at: 3, in: range, onTick: false))
        for value in [2.5, 1, 0, -1, -2.5, -4, -5, -5, -5, -3, 0, 3, 5, 5] {
            now += apart
            slider.dragged(
                to: DragLanding.sliderStop(at: value, in: range, onTick: marks.contains(value)),
                at: nil
            )
        }
        #expect(played.events == [.tick, .stop, .tick, .stop, .stop, .stop])
    }

    @Test func eachDragBeginsAfresh() {
        let played = Played()
        var now = 0.0
        let slider = haptics(played: played, time: { now })
        slider.dragBegan(on: nil)
        now += apart
        slider.dragged(to: .maximum, at: nil)
        // Let go at the end and taken up again there.
        now += apart
        slider.dragBegan(on: .maximum)
        now += apart
        slider.dragged(to: .maximum, at: nil)
        #expect(played.events == [.stop])

        // Let go in the middle; a click at the far end of the track then
        // throws the thumb to it.
        now += apart
        slider.dragged(to: nil, at: nil)
        slider.dragBegan(on: nil)
        now += apart
        slider.dragged(to: .maximum, at: nil)
        #expect(played.events == [.stop, .stop])
    }
}
