// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Where a drag has brought what it moves, for telling one arrival from the
/// next: a place in the order of the plot area's stack, for a graph, capture
/// or slider dragged through it, or a stop along a slider's range, for its
/// thumb.
enum DragLanding: Hashable {
    /// A place in the stack's order, counted from the top.
    case place(Int)
    /// A tick mark on a slider, by its value, whose detent holds the thumb.
    case tick(Double)
    /// Zero, on a slider whose range runs either side of it.
    case zero
    /// The ends of a slider's range.
    case minimum
    case maximum

    /// The stop a slider at `value` is on, if any; `onTick` says a tick
    /// mark's detent holds the thumb there (`SliderDetents`). Zero at an end
    /// of the range is that end, so arriving there is one event and not two,
    /// and an end or zero with a tick mark on it is the end or zero.
    static func sliderStop(
        at value: Double,
        in range: ClosedRange<Double>,
        onTick: Bool = false
    ) -> DragLanding? {
        guard range.lowerBound < range.upperBound else { return nil }
        if value >= range.upperBound { return .maximum }
        if value <= range.lowerBound { return .minimum }
        if value == 0 { return .zero }
        return onTick ? .tick(value) : nil
    }

    /// What arriving here plays.
    var event: HapticEvent {
        switch self {
        case .place, .tick: .tick
        case .zero, .minimum, .maximum: .stop
        }
    }
}

/// The haptics a drag plays.
enum HapticEvent: Equatable, Sendable {
    /// A panel took a new place in the stack, or a slider's thumb dropped
    /// into the detent at a tick mark.
    case tick
    /// A slider's thumb dropped into the deep detent at zero, or met an end
    /// of its range: a firmer tap.
    case stop
}

/// When a drag earns a tap: each time it brings what it moves somewhere new,
/// a panel to another place in the stack or a slider's thumb onto a stop. A
/// tap marks the arrival, not being there: a drag begun on a stop takes none
/// for it, and a slider held against the end of its range takes one however
/// long it is pushed.
///
/// Two limits keep a drag from buzzing: no tick comes sooner than
/// `minimumInterval` after the last tap, so a panel flung past several
/// others, or a thumb swept along its tick marks, ticks at a steady pace
/// rather than once for each; and a landing takes no tap again for
/// `repeatInterval` after its own, so a pointer trembling on the line where
/// two panels trade places, at the edge of a detent or at the very end of a
/// slider, taps for each side of it once. Zero and the ends of a range are
/// not held to the pace: they are where a drag stops, and a thumb thrown
/// across the tick marks still lands on them.
struct DragFeedback {
    static let minimumInterval: TimeInterval = 0.07
    static let repeatInterval: TimeInterval = 0.5

    /// Where the drag has what it moves, whether or not that took a tap.
    private(set) var current: DragLanding?
    private var lastTap: TimeInterval?
    /// When each landing last took a tap.
    private var taps: [DragLanding: TimeInterval] = [:]

    /// A drag begins with what it moves on `landing` (nil: a slider between
    /// its stops). Being there already is no arrival.
    mutating func dragBegan(on landing: DragLanding?) {
        current = landing
    }

    /// The drag has what it moves on `landing` now (nil: on no stop), at
    /// `time` in seconds. True when that is an arrival to tap for.
    mutating func dragged(to landing: DragLanding?, at time: TimeInterval) -> Bool {
        defer { current = landing }
        guard let landing, landing != current else {
            return false
        }
        if landing.event == .tick, let lastTap, time - lastTap < Self.minimumInterval {
            return false
        }
        if let earlier = taps[landing], time - earlier < Self.repeatInterval {
            return false
        }
        // Only the recent ones matter, and a slider has many tick marks.
        taps = taps.filter { time - $0.value < Self.repeatInterval }
        lastTap = time
        taps[landing] = time
        return true
    }
}
