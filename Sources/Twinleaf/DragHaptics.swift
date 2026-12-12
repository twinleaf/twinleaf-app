// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation
import SwiftUI

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Plays a drag's haptics: a tick as a panel dragged through the stack takes
/// a new place or a slider's thumb drops into a tick mark's detent, and a
/// firmer tap as the thumb drops into zero's or meets an end of its range
/// (`DragFeedback` decides when).
///
/// On a Mac they play on a Force Touch trackpad, the tick as an alignment
/// tap and the stop as a level change; the system plays nothing while no
/// finger is on the trackpad, and nothing from a mouse. On iPad and iPhone
/// they go to feedback generators on the view the drag is in, at the place
/// the pointer has reached, the tick as a canvas alignment and the stop as
/// a rigid impact, and the system picks what plays them: on an iPad, which
/// has no haptic engine of its own, an Apple Pencil Pro or a trackpad that
/// can. visionOS has no such generators, and plays none. The app has no
/// setting for them: the system's govern.
@MainActor
final class DragHaptics {
    /// Plays an event at a place in the drag's view, in its points.
    typealias Performer = @MainActor (HapticEvent, CGPoint?) -> Void

    private var feedback = DragFeedback()
    private let clock: () -> TimeInterval
    /// What plays an event in place of the system's: a test's record.
    private let performer: Performer?

    #if os(iOS)
    /// The view the generators play for: Apple Pencil Pro and a trackpad
    /// take a tap only from a generator on the view they are over.
    private weak var view: UIView?
    private var tickGenerator: UICanvasFeedbackGenerator?
    private var stopGenerator: UIImpactFeedbackGenerator?
    #endif

    init(
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        performer: Performer? = nil
    ) {
        self.clock = clock
        self.performer = performer
    }

    #if os(iOS)
    /// The view the drag's touches land over, where a tap's location is.
    func attach(to view: UIView) {
        guard view !== self.view else {
            return
        }
        self.view = view
        tickGenerator = nil
        stopGenerator = nil
    }
    #endif

    /// A drag begins with what it moves on `landing` (nil: a slider between
    /// its stops), which takes no tap for being there.
    func dragBegan(on landing: DragLanding?) {
        feedback.dragBegan(on: landing)
        prepare()
    }

    /// The drag has what it moves on `landing` now (nil: on no stop), with
    /// the pointer at `location` in the drag's view.
    func dragged(to landing: DragLanding?, at location: CGPoint?) {
        guard feedback.dragged(to: landing, at: clock()), let landing else {
            return
        }
        play(landing.event, at: location)
    }

    /// Plays `event` at `location` in the drag's view.
    func play(_ event: HapticEvent, at location: CGPoint?) {
        if let performer {
            performer(event, location)
            return
        }
        #if os(macOS)
        let pattern: NSHapticFeedbackManager.FeedbackPattern = switch event {
        case .tick: .alignment
        case .stop: .levelChange
        }
        // Now rather than at the next draw: the tap belongs to the finger's
        // move, and the animation it sets off draws for a while after.
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
        #elseif os(iOS)
        guard let view else {
            return
        }
        let point = location ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        switch event {
        case .tick:
            let generator = canvasGenerator(for: view)
            generator.alignmentOccurred(at: point)
            // Ready for the next, which a drag down the stack brings soon.
            generator.prepare()
        case .stop:
            impactGenerator(for: view).impactOccurred(at: point)
        }
        #endif
    }

    /// Readies the haptic engine as a drag starts, so its first tap isn't late.
    private func prepare() {
        #if os(iOS)
        guard performer == nil, let view else {
            return
        }
        canvasGenerator(for: view).prepare()
        impactGenerator(for: view).prepare()
        #endif
    }

    #if os(iOS)
    private func canvasGenerator(for view: UIView) -> UICanvasFeedbackGenerator {
        if let tickGenerator {
            return tickGenerator
        }
        let made = UICanvasFeedbackGenerator(view: view)
        tickGenerator = made
        return made
    }

    private func impactGenerator(for view: UIView) -> UIImpactFeedbackGenerator {
        if let stopGenerator {
            return stopGenerator
        }
        let made = UIImpactFeedbackGenerator(style: .rigid, view: view)
        stopGenerator = made
        return made
    }
    #endif
}

#if os(iOS)
/// A clear view for a drag's feedback generators to play on. They want a
/// UIKit view and a point in it, and SwiftUI's own views offer neither.
private struct HapticSurface: UIViewRepresentable {
    let haptics: DragHaptics

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        haptics.attach(to: view)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        haptics.attach(to: view)
    }
}
#endif

extension View {
    /// Lays the view `haptics` plays on under this one and to its size, so a
    /// point in this view's coordinates is the same point there. Only iPad
    /// and iPhone give a tap a place; elsewhere this is the view itself.
    func hapticSurface(for haptics: DragHaptics) -> some View {
        #if os(iOS)
        background {
            HapticSurface(haptics: haptics)
                .allowsHitTesting(false)
        }
        #else
        self
        #endif
    }
}
