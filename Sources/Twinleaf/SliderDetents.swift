// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS)
import GameController
#endif

/// The detents along a slider's track: places that hold the thumb as a drag
/// passes close, so a round value is landed on rather than aimed at. Zero
/// has a deep one, where the range runs either side of it, and each tick
/// mark a shallow one. Holding Option lets the thumb go (`SliderDetentBypass`),
/// for a value between.
///
/// A detent's reach is so many points of the track to each side of it, so it
/// feels the same whatever the range and however wide the slider. Where tick
/// marks crowd, theirs shrink to a quarter of the gap to the nearest, which
/// leaves half the track between any two free. Zero keeps its own, and takes
/// the thumb from a tick mark inside it.
struct SliderDetents {
    /// How deep a detent is.
    enum Depth: Equatable, Sendable {
        /// A tick mark's.
        case tick
        /// Zero's, where the range runs either side of it.
        case zero
    }

    /// Where a drag puts the thumb: the value, and the detent holding it
    /// there, if one is.
    struct Landing: Equatable {
        let value: Double
        let detent: Depth?
    }

    /// Points of track to each side of zero that hold the thumb there.
    static let zeroReach: CGFloat = 8
    /// The same for a tick mark, where its neighbours leave it the room.
    static let tickReach: CGFloat = 2.5

    private struct Detent {
        let value: Double
        let depth: Depth
        /// In the slider's units, to each side.
        let reach: Double
    }

    private let range: ClosedRange<Double>
    private let detents: [Detent]

    /// The detents of a slider over `range` whose track is `trackWidth`
    /// points long, with tick marks at `ticks`.
    init(range: ClosedRange<Double>, trackWidth: CGFloat, ticks: [Double]) {
        self.range = range
        let span = range.upperBound - range.lowerBound
        guard trackWidth > 0, span.isFinite, span > 0 else {
            detents = []
            return
        }
        let unitsPerPoint = span / Double(trackWidth)
        // Marks closer than this are one mark, drawn on the same point.
        let same = unitsPerPoint * 1e-3
        let hasZero = range.lowerBound < 0 && range.upperBound > 0

        // Zero's own detent stands in for the tick mark drawn there.
        let marks = ticks
            .filter { $0.isFinite && range.contains($0) && !(hasZero && abs($0) <= same) }
            .sorted()
            .reduce(into: [Double]()) { marks, mark in
                if let last = marks.last, mark - last <= same { return }
                marks.append(mark)
            }

        var detents: [Detent] = []
        for (index, mark) in marks.enumerated() {
            let before = index > 0 ? mark - marks[index - 1] : .infinity
            let after = index + 1 < marks.count ? marks[index + 1] - mark : .infinity
            detents.append(Detent(
                value: mark,
                depth: .tick,
                reach: min(Double(Self.tickReach) * unitsPerPoint, min(before, after) / 4)
            ))
        }
        if hasZero {
            // No further than halfway to the nearer end, so there is track
            // left on which to stop short of it.
            let room = min(-range.lowerBound, range.upperBound) / 2
            detents.append(Detent(
                value: 0,
                depth: .zero,
                reach: min(Double(Self.zeroReach) * unitsPerPoint, room)
            ))
        }
        self.detents = detents
    }

    /// Where the thumb goes for a pointer at `raw` along the track, in the
    /// slider's units: into the detent that reaches it, zero's before a tick
    /// mark's and otherwise the nearer, or to `raw` itself. A pointer at or
    /// past an end of the range puts the thumb on that end, whatever detent
    /// reaches that far: the end is the limit, and can always be got to.
    func landing(for raw: Double) -> Landing {
        guard raw > range.lowerBound else {
            return Landing(value: range.lowerBound, detent: nil)
        }
        guard raw < range.upperBound else {
            return Landing(value: range.upperBound, detent: nil)
        }
        var held: Detent?
        for detent in detents where abs(raw - detent.value) <= detent.reach {
            guard let current = held else {
                held = detent
                continue
            }
            if current.depth == .zero {
                continue
            }
            if detent.depth == .zero || abs(raw - detent.value) < abs(raw - current.value) {
                held = detent
            }
        }
        guard let held else {
            return Landing(value: raw, detent: nil)
        }
        return Landing(value: held.value, detent: held.depth)
    }

    /// Whether `value` is one a tick mark's detent holds the thumb at.
    func isOnTick(_ value: Double) -> Bool {
        detents.contains { $0.depth == .tick && $0.value == value }
    }
}

/// Whether a drag is free of the detents: holding Option lets the thumb go
/// where the pointer is, as it frees a plot's cursor from the data.
@MainActor
enum SliderDetentBypass {
    /// Read as a drag moves, so the key can be pressed or let go part-way.
    static var isHeld: Bool {
#if os(macOS)
        return NSEvent.modifierFlags.contains(.option)
#elseif os(iOS)
        // A hardware keyboard's Option, on either side. With no keyboard
        // there is no key to hold, and the detents stay.
        let keys = GCKeyboard.coalesced?.keyboardInput
        return keys?.button(forKeyCode: .leftAlt)?.isPressed == true
            || keys?.button(forKeyCode: .rightAlt)?.isPressed == true
#else
        return false
#endif
    }
}
