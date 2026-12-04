// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import Foundation
import QuartzCore
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

fileprivate enum PlotAxisLayout {
    static let plotFrameEdgeInset: CGFloat = 0.5
    static let sharedVerticalAxisInset: CGFloat = 104
    static let rightTickLabelPadding: CGFloat = 8
    static let rightTickLabelLaneWidth: CGFloat = 72
    static let independentAxisGutterGap: CGFloat = 10
    static let independentAxisSlotWidth: CGFloat = 36
    static let xAxisTitleYOffset: CGFloat = 32
    static let xAxisTitleWithOffsetYOffset: CGFloat = 41
}

struct PlotSidebarMaterialBackground: View {
    let cornerRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let glassTint = colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.white.opacity(0.24)
        let highlightOpacity = colorScheme == .dark ? 0.22 : 0.34

        shape
            .fill(Color.clear)
            // Liquid Glass is not on visionOS; its own glass material stands in.
            #if os(visionOS)
            .glassBackgroundEffect(in: shape)
            #else
            .glassEffect(.regular.tint(glassTint), in: shape)
            #endif
            .overlay {
                shape
                    .fill(Color.white.opacity(colorScheme == .dark ? 0.045 : 0.10))
            }
            .overlay {
                shape
                    .strokeBorder(Color.white.opacity(highlightOpacity), lineWidth: 1)
            }
    }
}

// MARK: - File-private math + formatting helpers
//
// These are pure functions shared by both PlotCanvas (for cursor work) and
// PlotTraceLayer (for grid/axes/labels). Living at file scope means the
// trace layer can render without reaching back into the host view.

@inline(__always)
func plotAxisValue(_ value: Double, useLog: Bool) -> Double {
    useLog ? log10(max(value, .leastNonzeroMagnitude)) : value
}

@inline(__always)
func plotAxisFraction(_ value: Double, in range: ClosedRange<Double>, useLog: Bool) -> Double {
    let lower = plotAxisValue(range.lowerBound, useLog: useLog)
    let upper = plotAxisValue(range.upperBound, useLog: useLog)
    let v = plotAxisValue(value, useLog: useLog)
    return (v - lower) / max(upper - lower, .leastNonzeroMagnitude)
}

@inline(__always)
func plotAxisCoordinate(fraction: Double, in range: ClosedRange<Double>, useLog: Bool) -> Double {
    let lower = plotAxisValue(range.lowerBound, useLog: useLog)
    let upper = plotAxisValue(range.upperBound, useLog: useLog)
    let value = lower + min(max(fraction, 0), 1) * (upper - lower)
    return useLog ? pow(10, value) : value
}

fileprivate func plotNiceTicks(from minValue: Double, to maxValue: Double, targetCount: Int) -> [Double] {
    guard minValue.isFinite, maxValue.isFinite, minValue < maxValue, targetCount > 1 else {
        return []
    }
    let span = maxValue - minValue
    let rawStep = span / Double(targetCount - 1)
    let magnitude = pow(10.0, floor(log10(rawStep)))
    let normalized = rawStep / magnitude
    let niceNormalized: Double
    if normalized <= 1 {
        niceNormalized = 1
    } else if normalized <= 2 {
        niceNormalized = 2
    } else if normalized <= 5 {
        niceNormalized = 5
    } else {
        niceNormalized = 10
    }
    let step = niceNormalized * magnitude
    let first = ceil(minValue / step) * step
    var ticks: [Double] = []
    var tick = first
    while tick <= maxValue + step * 0.5 {
        if tick >= minValue - step * 0.5 {
            ticks.append(tick)
        }
        tick += step
    }
    return ticks
}

func plotLogTicks(from minValue: Double, to maxValue: Double, maxCount: Int = 12) -> [Double] {
    guard minValue.isFinite, maxValue.isFinite, minValue > 0, minValue < maxValue else {
        return []
    }
    let lowerPower = Int(floor(log10(minValue)))
    let upperPower = Int(ceil(log10(maxValue)))

    // Try progressively sparser per-decade multiplier sets so that thinning
    // drops the 2×/5× ticks first and the decades (1×10ⁿ) are always labeled.
    for multipliers in [[1.0, 2.0, 5.0], [1.0, 3.0], [1.0]] {
        var ticks: [Double] = []
        for power in lowerPower...upperPower {
            let decade = pow(10.0, Double(power))
            for multiplier in multipliers {
                let tick = multiplier * decade
                if tick >= minValue && tick <= maxValue {
                    ticks.append(tick)
                }
            }
        }
        if ticks.count <= maxCount {
            return ticks
        }
    }

    // More decades than maxCount: keep every Nth decade, anchored at exponents
    // divisible by the stride so the surviving labels sit at round powers.
    let decadeCount = upperPower - lowerPower + 1
    let stride = max(2, Int(ceil(Double(decadeCount) / Double(max(maxCount, 1)))))
    var ticks: [Double] = []
    for power in lowerPower...upperPower where power.isMultiple(of: stride) {
        let tick = pow(10.0, Double(power))
        if tick >= minValue && tick <= maxValue {
            ticks.append(tick)
        }
    }
    return ticks
}

func plotMinorTicks(in range: ClosedRange<Double>, majorTicks: [Double], useLog: Bool) -> [Double] {
    if useLog {
        return plotLogMinorTicks(from: range.lowerBound, to: range.upperBound, majorTicks: majorTicks)
    }
    return plotLinearMinorTicks(in: range, majorTicks: majorTicks)
}

fileprivate func plotLinearMinorTicks(in range: ClosedRange<Double>, majorTicks: [Double]) -> [Double] {
    let visibleMajorTicks = majorTicks.filter { range.contains($0) }.sorted()
    guard visibleMajorTicks.count >= 2 else { return [] }
    let subdivisions = 5
    var ticks: [Double] = []
    for (lower, upper) in zip(visibleMajorTicks, visibleMajorTicks.dropFirst()) {
        let step = (upper - lower) / Double(subdivisions)
        guard step.isFinite, step > 0 else { continue }
        for index in 1..<subdivisions {
            let tick = lower + Double(index) * step
            guard range.contains(tick) else { continue }
            ticks.append(tick)
        }
    }
    return plotCappedMinorTicks(ticks)
}

fileprivate func plotLogMinorTicks(from minValue: Double, to maxValue: Double, majorTicks: [Double]) -> [Double] {
    guard minValue.isFinite, maxValue.isFinite, minValue > 0, minValue < maxValue else {
        return []
    }
    let lowerPower = Int(floor(log10(minValue)))
    let upperPower = Int(ceil(log10(maxValue)))
    var ticks: [Double] = []
    for power in lowerPower...upperPower {
        let decade = pow(10.0, Double(power))
        for multiplier in 2...9 {
            let tick = Double(multiplier) * decade
            guard tick >= minValue, tick <= maxValue else { continue }
            guard !plotIsMajorTick(tick, in: majorTicks, useLog: true, range: minValue...maxValue) else { continue }
            ticks.append(tick)
        }
    }
    return plotCappedMinorTicks(ticks)
}

fileprivate func plotIsMajorTick(_ value: Double, in majorTicks: [Double], useLog: Bool, range: ClosedRange<Double>) -> Bool {
    let mappedValue = plotAxisValue(value, useLog: useLog)
    let mappedSpan = abs(plotAxisValue(range.upperBound, useLog: useLog) - plotAxisValue(range.lowerBound, useLog: useLog))
    let tolerance = max(mappedSpan * 1e-9, 1e-12)
    return majorTicks.contains { tick in
        abs(plotAxisValue(tick, useLog: useLog) - mappedValue) <= tolerance
    }
}

fileprivate func plotCappedMinorTicks(_ ticks: [Double], maxCount: Int = 90) -> [Double] {
    guard ticks.count > maxCount else { return ticks }
    let stride = Int(ceil(Double(ticks.count) / Double(maxCount)))
    return ticks.enumerated()
        .filter { index, _ in index.isMultiple(of: stride) }
        .map(\.element)
}

fileprivate func plotFormatTick(_ value: Double) -> String {
    let absValue = abs(value)
    if NumericDisplayPolicy.usesScientificNotation(value) {
        return String(format: "%.2e", value)
    }
    if absValue >= 100 {
        return NumericDisplayPolicy.fixed(value, fractionDigits: 0)
    }
    if absValue >= 10 {
        return NumericDisplayPolicy.fixed(value, fractionDigits: 1)
    }
    if absValue >= 1 {
        return NumericDisplayPolicy.fixed(value, fractionDigits: 2)
    }
    if absValue > 0 && absValue < 0.001 {
        return NumericDisplayPolicy.fixed(
            value,
            fractionDigits: NumericDisplayPolicy.scientificDecimalDistance
        )
    }
    return NumericDisplayPolicy.fixed(value, fractionDigits: 3)
}

fileprivate func plotFormatIndependentAxisValue(_ value: Double, units: String) -> String {
    let formatted = plotFormatTick(value)
    guard !units.isEmpty else { return formatted }
    return "\(formatted) \(units)"
}

fileprivate func plotPaddedYRange(minY: Double, maxY: Double, useLogY: Bool) -> ClosedRange<Double> {
    if useLogY, minY > 0, maxY > 0 {
        let lower = log10(minY)
        let upper = log10(maxY)
        let pad = max((upper - lower) * 0.08, 0.05)
        return pow(10, lower - pad)...pow(10, upper + pad)
    }
    let yPad = max((maxY - minY) * 0.08, 1e-12)
    return (minY - yPad)...(maxY + yPad)
}

struct PlotCanvas: View {
    let paneID: Int
    let series: [PlotSeries]
    let mode: PlotMode
    let verticalAxisMode: VerticalAxisMode
    var showsIndependentAxisLabels = false
    let windowSeconds: Double
    let viewportEnd: Double?
    let plotRevision: UInt64
    let recordingStartSeconds: Double?
    let fftLogX: Bool
    let fftLogY: Bool
    /// Log vertical axis in timeseries mode. Kept apart from `fftLogY` so a
    /// pane toggling between modes remembers each axis choice.
    var logY: Bool = false
    let showKey: Bool
    var showsXAxisLabels = true
    var topPlotInset: CGFloat = 0
    var rightAxisReservationCount = 0
    /// The parts of the canvas the host's chrome covers, such as a sidebar the
    /// plot runs under. The legend and the empty-plot message stay clear of them.
    var legendSafeAreaInsets = EdgeInsets()
    var onPlotWidthChange: (Double) -> Void = { _ in }
    var onCursorSelectionChange: (CursorSelection?) -> Void = { _ in }
    var onCopyViewData: () -> Void = {}
    var onTimeseriesPan: (Double) -> Void = { _ in }
    var onTimeseriesZoom: (Double, Double) -> Void = { _, _ in }
    var onPlotColumnsDropped: (PlotColumnDragPayload) -> Void = { _ in }
    /// Columns dropped near the top or bottom edge of the graph rather than on
    /// it. When set, those bands show an insertion bar and the host opens a
    /// new graph there; when nil, the whole graph takes the drop itself.
    var onPlotColumnsDroppedAtEdge: ((PlotColumnDragPayload, VerticalEdge) -> Void)? = nil
    /// Reports which edge band a column drag is hovering, so the host can
    /// mark where the new graph would open; nil once the drag leaves it.
    /// The flag is true when the drag would move a whole graph there rather
    /// than open a new one.
    var onDropEdgeChange: (VerticalEdge?, Bool) -> Void = { _, _ in }
    /// Drag types that only ever land beside the graph, never on it — a whole
    /// graph being reordered. The nearer of the top and bottom edge takes them.
    var edgeOnlyDropTypes: [UTType] = []
    var onEdgeItemsDropped: ([NSItemProvider], VerticalEdge) -> Bool = { _, _ in false }
    /// Lets the host add its own content to the drag of the graph itself,
    /// alongside the PDF other apps receive.
    var registerPlotDragContent: (NSItemProvider) -> Void = { _ in }
    /// Other drag types the host wants to receive over the graph, such as
    /// settings dragged out of the sidebar.
    var otherDropTypes: [UTType] = []
    var onOtherItemsDropped: ([NSItemProvider]) -> Bool = { _ in false }
    /// Where one of those other drags is hovering, as a distance down from the
    /// top of the graph; nil once it leaves.
    var onOtherItemsHover: (CGFloat?) -> Void = { _ in }
    /// Context-menu content for one legend entry. Supplied by the host so the
    /// canvas stays free of bridge and menu-building concerns.
    var legendMenu: (PlotSeries) -> AnyView = { _ in AnyView(EmptyView()) }
    /// True when the canvas is being rendered for paper (File > Print). Draws
    /// on plain white with an opaque legend, and skips the interaction
    /// monitor that only makes sense inside a window.
    var rendersForPrint = false
    /// True while the graph follows live data. A timeseries then scrolls at
    /// the display's refresh rate instead of stepping once per data frame.
    var scrollsSmoothly = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @AppStorage(ViewPreferenceKeys.traceColorPaletteLight) private var traceColorPaletteLightRaw = PlotTracePalette.defaultLightRawValue
    @AppStorage(ViewPreferenceKeys.traceColorPaletteDark) private var traceColorPaletteDarkRaw = PlotTracePalette.defaultDarkRawValue
    @AppStorage(ViewPreferenceKeys.yAxisHysteresis) private var yAxisHysteresis = PlotAxisHysteresis.defaultFraction
    @AppStorage(ViewPreferenceKeys.fftAxisHysteresis) private var fftAxisHysteresis = PlotAxisHysteresis.defaultFraction
    @State private var cursorLocation: CGPoint?
    @ObservedObject private var cursorModifiers = PlotCursorModifiers.shared
    @State private var isPlotDropTargeted = false
#if os(macOS)
    /// Set where the graph sits in a stack it can be rearranged in.
    @Environment(\.panelReorderHandle) private var reorderHandle
    @GestureState private var isBodyDragging = false
    /// Where the drag that has left the stack began. The same gesture keeps
    /// reporting after the system drag takes over; this tells it apart from
    /// the next one.
    @State private var brokenOutDragStart: CGPoint?
#endif
    @State private var plotDropEdge: VerticalEdge?
    @State private var plotDropMovesGraph = false
    @State private var snappedAxisRangeMemory = SnappedAxisRangeMemory()
    @State private var timeseriesAxisRangeMemory = LinearAxisRangeMemory()
    @State private var axisRangeScanCache = PlotAxisRangeScanCache()
    // Class-backed cache held in @State so cursor-driven body re-evals don't
    // rescan every PlotPoint when the underlying data hasn't changed. Mutating
    // properties of the class instance does not trigger SwiftUI invalidation,
    // which is exactly what we want for an internal memoization layer.
    @State private var planCache = PlotPlanCache()
    @State private var scrollClock = PlotScrollClock()
    @State private var scrollLines = PlotScrollingLines()

    private var colors: [Color] {
        if colorScheme == .dark {
            return PlotTracePalette.colors(
                from: traceColorPaletteDarkRaw,
                defaults: PlotTracePalette.defaultDarkHexColors
            )
        }
        return PlotTracePalette.colors(
            from: traceColorPaletteLightRaw,
            defaults: PlotTracePalette.defaultLightHexColors
        )
    }

    private var plotBackgroundColor: Color {
        rendersForPrint ? .white : TwinleafSurfaceColors.canvasBackgroundColor(for: colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                // Compute layout + data plan once per body eval. The trace
                // layer below is Equatable on (revision + layout config), so
                // SwiftUI skips its body — and the heavy Canvas redraw — when
                // only the cursor moved.
                let plan = computePlan()
                let rect = plotRect(size: geometry.size)
                let plotWidth = rect.width
                let scroll = liveScroll(for: plan)
                // The cursor reads the window as it is drawn right now, which
                // while scrolling ends a little before the plan's.
                let cursorPlan = scroll.map { scroll in
                    plan?.endingAt(scroll.displayEnd(at: CACurrentMediaTime()))
                } ?? plan
                let activeCursorSelection = cursorLocation.flatMap {
                    self.cursorSelection(
                        size: geometry.size,
                        location: $0,
                        plan: cursorPlan,
                        snapsToData: !cursorModifiers.freesCursor
                    )
                }
                let activeCursorSignature = cursorSelectionSignature(activeCursorSelection)

                let axisDescriptor = axisDescriptor(for: plan)

                plotLayers(size: geometry.size, rect: rect, plan: plan, axisDescriptor: axisDescriptor, scroll: scroll)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay {
                    if !axisDescriptor.hasData {
                        emptyPlotMessage
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(emptyPlotMessageInsets(size: geometry.size, rect: rect))
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    // Cursor draws in its own light Canvas. Its body re-runs
                    // on hover, but it only renders a few line+circle paths
                    // — it never iterates the trace points.
                    if let activeCursorSelection {
                        PlotCursorOverlay(
                            screenX: activeCursorSelection.screenX,
                            freeScreenY: activeCursorSelection.freeScreenY,
                            marks: activeCursorSelection.values.map {
                                PlotCursorMark(color: $0.color, screenPoint: $0.screenPoint)
                            },
                            plotRect: rect
                        )
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                // The plot's own drag has to be attached below the legend: an
                // .onDrag layered over the legend swallows every drag that
                // starts inside it, including the legend's per-series drags.
#if os(macOS)
                .gesture(bodyDragGesture(size: geometry.size, plan: plan, rect: rect))
                // Fires when the drag is cancelled as well as when it ends.
                .onChange(of: isBodyDragging) { _, isDragging in
                    if !isDragging {
                        reorderHandle?.dragEnded()
                        brokenOutDragStart = nil
                    }
                }
#else
                .onDrag {
                    let provider = plotPDFItemProvider(size: geometry.size, plan: plan, rect: rect)
                    registerPlotDragContent(provider)
                    return provider
                }
#endif
                .overlay(alignment: .topLeading) {
                    if (showKey || activeCursorSelection != nil) && (!series.isEmpty || isPlotDropTargeted) {
                        legend(selection: activeCursorSelection)
                            .padding(.leading, legendSafeAreaInsets.leading + Self.legendSafeAreaMargin)
                            .padding(.top, legendSafeAreaInsets.top + Self.legendTopSafeAreaMargin)
                            // The legend sizes to its contents; this only bounds
                            // how far right it may grow before labels truncate.
                            .frame(maxWidth: legendMaxWidth(rect: rect), alignment: .topLeading)
                    }
                }
                .contextMenu {
                    Button {
                        onCopyViewData()
                    } label: {
                        Label("Copy View Data", systemImage: "doc.on.doc")
                    }
                    .disabled(series.isEmpty)
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        cursorModifiers.refresh()
                        cursorLocation = location
                    case .ended:
                        cursorLocation = nil
                        onCursorSelectionChange(nil)
                    }
                }
                .onAppear {
                    onPlotWidthChange(Double(plotWidth))
                }
                .onChange(of: plotWidth) { _, width in
                    onPlotWidthChange(Double(width))
                }
                .onChange(of: activeCursorSignature) { _, _ in
                    // Notify listeners only when the actual nearest data
                    // point changed — not on every pixel of cursor movement.
                    onCursorSelectionChange(activeCursorSelection)
                }
                .overlay {
                    if !rendersForPrint {
                        PlotInteractionEventMonitor(
                            isEnabled: mode == .timeseries,
                            plotRect: rect,
                            windowSeconds: windowSeconds,
                            onPan: onTimeseriesPan,
                            onZoom: onTimeseriesZoom
                        )
                    }
                }
                // The drop target goes on last, over the interaction layer. On
                // iOS that layer takes touches across the whole graph, and a
                // drop target beneath it is never offered the drag: the drop
                // goes to the plot area instead, which opens a new graph.
                .onChange(of: plotDropEdge) { _, edge in
                    onDropEdgeChange(edge, plotDropMovesGraph)
                }
                .onDrop(
                    of: [PlotColumnDragPayload.contentType] + edgeOnlyDropTypes + otherDropTypes,
                    delegate: PlotCanvasDropDelegate(
                        // The bottom band runs from the lower part of the plot
                        // down through the axis labels to the graph's edge.
                        edgeBands: onPlotColumnsDroppedAtEdge == nil ? nil : (
                            top: rect.minY + min(28, rect.height * 0.2),
                            bottom: rect.maxY - min(28, rect.height * 0.2)
                        ),
                        middleY: rect.midY,
                        edgeOnlyTypes: edgeOnlyDropTypes,
                        otherTypes: otherDropTypes,
                        isTargeted: $isPlotDropTargeted,
                        edge: $plotDropEdge,
                        edgeMovesGraph: $plotDropMovesGraph,
                        onColumnsDropped: { payload, edge in
                            if let edge, let onPlotColumnsDroppedAtEdge {
                                onPlotColumnsDroppedAtEdge(payload, edge)
                            } else {
                                onPlotColumnsDropped(payload)
                            }
                        },
                        onEdgeItemsDropped: onEdgeItemsDropped,
                        onOtherItemsDropped: onOtherItemsDropped,
                        onOtherItemsHover: onOtherItemsHover
                    )
                )
            }
        }
    }

    private func traceLayer(
        size: CGSize,
        rect: CGRect,
        plan: PlotDataPlan?,
        scroll: PlotLiveScroll? = nil
    ) -> PlotTraceLayer {
        PlotTraceLayer(
            revision: plotRevision,
            canvasSize: size,
            plotRect: rect,
            traceColors: colors,
            traceColorSignature: traceColorSignature,
            plan: plan,
            series: series,
            mode: mode,
            effectiveAxisMode: effectiveVerticalAxisMode,
            leadInSeconds: scroll?.maximumLag ?? 0,
            // A scrolling canvas has to land in the same frame as the offset
            // computed for it.
            rendersAsynchronously: scroll == nil
        )
    }

    /// How the trace scrolls between data frames, or nil when it stays put:
    /// anything but a live timeseries that has data.
    private func liveScroll(for plan: PlotDataPlan?) -> PlotLiveScroll? {
        guard scrollsSmoothly, !rendersForPrint, mode == .timeseries,
              let plan, plan.hasData else {
            return nil
        }
        let window = max(windowSeconds, 1e-6)
        let maximumLag = PlotScrollClock.maximumLag(windowSeconds: window)
        guard let playout = scrollClock.noteFrame(
            revision: plotRevision,
            dataEnd: plan.xRange.upperBound,
            at: CACurrentMediaTime(),
            maximumLag: maximumLag
        ) else {
            return nil
        }
        return PlotLiveScroll(windowSeconds: window, maximumLag: maximumLag, playout: playout)
    }

    /// The trace, slid right by however far the drawn window currently ends
    /// before the newest data, or left by how far it ends after it.
    ///
    /// A trace with few enough points is drawn in layers that Core Animation
    /// slides on its own, which keeps the motion even while the main thread
    /// is busy. A denser one is drawn once per data frame in a canvas, and
    /// the canvas is moved from here on every display refresh.
    @ViewBuilder
    private func scrollingTraceLayer(
        size: CGSize,
        rect: CGRect,
        plan: PlotDataPlan?,
        scroll: PlotLiveScroll?
    ) -> some View {
        if let scroll, let plan {
            let lines = scrollLines.lines(
                for: PlotScrollingLines.Key(
                    revision: plotRevision,
                    plotRect: rect,
                    effectiveAxisMode: effectiveVerticalAxisMode,
                    leadInSeconds: scroll.maximumLag
                )
            ) {
                plotTracePolylines(
                    plan: plan,
                    series: series,
                    // In the scrolling layers x runs from the plot's left edge.
                    rect: CGRect(x: 0, y: rect.minY, width: rect.width, height: rect.height),
                    effectiveAxisMode: effectiveVerticalAxisMode,
                    leadInSeconds: scroll.maximumLag
                ).map { plotSimplifiedPolyline($0) }
            }
            if scrollLines.slidesInLayers {
                PlotScrollingTrace(
                    revision: plotRevision,
                    canvasSize: size,
                    plotRect: rect,
                    traceColors: colors,
                    traceColorSignature: traceColorSignature,
                    lines: lines,
                    effectiveAxisMode: effectiveVerticalAxisMode,
                    scroll: scroll
                )
                .allowsHitTesting(false)
            } else {
                let scale = max(displayScale, 1)
                TimelineView(.animation) { timeline in
                    let lag = scroll.lag(at: CACurrentMediaTime() + timeline.date.timeIntervalSinceNow)
                    let points = lag / scroll.windowSeconds * Double(rect.width)
                    traceLayer(size: size, rect: rect, plan: plan, scroll: scroll)
                        .equatable()
                        // Whole device pixels, so the lines stay as sharp as drawn.
                        .offset(x: (CGFloat(points) * scale).rounded() / scale)
                }
                .clipShape(PlotHorizontalClip(minX: rect.minX, maxX: rect.maxX))
            }
        } else {
            traceLayer(size: size, rect: rect, plan: plan)
                .equatable()
                .clipShape(PlotHorizontalClip(minX: rect.minX, maxX: rect.maxX))
        }
    }

    private func plotLayers(
        size: CGSize,
        rect: CGRect,
        plan: PlotDataPlan?,
        axisDescriptor: PlotAxisDescriptor,
        scroll: PlotLiveScroll?
    ) -> some View {
        ZStack {
            PlotAxesLayer(
                canvasSize: size,
                plotRect: rect,
                descriptor: axisDescriptor,
                traceColors: colors,
                traceColorSignature: traceColorSignature
            )
            .equatable()

            scrollingTraceLayer(size: size, rect: rect, plan: plan, scroll: scroll)

            PlotRecordingOffsetLayer(
                canvasSize: size,
                plotRect: rect,
                offsetText: recordingOffsetText(for: plan)
            )
            .equatable()
        }
        .background(plotBackgroundColor)
    }

    private var traceColorSignature: String {
        if colorScheme == .dark {
            return "dark:\(traceColorPaletteDarkRaw)"
        }
        return "light:\(traceColorPaletteLightRaw)"
    }

    private func axisDescriptor(for plan: PlotDataPlan?) -> PlotAxisDescriptor {
        guard let plan, plan.hasData else {
            return PlotAxisDescriptor(
                hasData: false,
                mode: mode,
                xRange: 0...1,
                yRange: 0...1,
                useLogX: plan?.useLogX ?? false,
                useLogY: false,
                xTicks: [],
                yTicks: [],
                xSubticks: [],
                ySubticks: [],
                independentAxes: [],
                verticalAxisTitle: verticalAxisTitle,
                showsXAxisLabels: showsXAxisLabels,
                reservesRecordingOffset: reservesRecordingOffset
            )
        }

        let axisYRange = axisYRange(for: plan)
        let xRange = axisDisplayXRange(for: plan.xRange)
        let xTicks = axisXTicks(for: xRange, useLogX: plan.useLogX)
        let yTicks = plan.useLogY
            ? plotLogTicks(from: axisYRange.lowerBound, to: axisYRange.upperBound)
            : plotNiceTicks(from: axisYRange.lowerBound, to: axisYRange.upperBound, targetCount: 6)

        return PlotAxisDescriptor(
            hasData: true,
            mode: mode,
            xRange: xRange,
            yRange: axisYRange,
            useLogX: plan.useLogX,
            useLogY: plan.useLogY,
            xTicks: xTicks,
            yTicks: yTicks,
            xSubticks: plotMinorTicks(in: xRange, majorTicks: xTicks, useLog: plan.useLogX),
            ySubticks: plotMinorTicks(in: axisYRange, majorTicks: yTicks, useLog: plan.useLogY),
            independentAxes: independentAxisDescriptors(for: plan),
            verticalAxisTitle: verticalAxisTitle,
            showsXAxisLabels: showsXAxisLabels,
            reservesRecordingOffset: reservesRecordingOffset
        )
    }

    private func axisYRange(for plan: PlotDataPlan) -> ClosedRange<Double> {
        effectiveVerticalAxisMode == .independent
            ? series.compactMap { plan.seriesYRanges[$0.id] }.first ?? plan.sharedYRange
            : plan.sharedYRange
    }

    private func axisDisplayXRange(for dataXRange: ClosedRange<Double>) -> ClosedRange<Double> {
        guard mode == .timeseries else { return dataXRange }
        let window = max(windowSeconds, 1e-6)
        return (-window)...0
    }

    private func axisXTicks(for xRange: ClosedRange<Double>, useLogX: Bool) -> [Double] {
        if mode == .timeseries {
            return plotNiceTicks(from: xRange.lowerBound, to: xRange.upperBound, targetCount: 6)
        }
        if useLogX {
            return plotLogTicks(from: xRange.lowerBound, to: xRange.upperBound)
        }
        return plotNiceTicks(from: xRange.lowerBound, to: xRange.upperBound, targetCount: 6)
    }

    private func independentAxisDescriptors(for plan: PlotDataPlan) -> [PlotIndependentAxisDescriptor] {
        guard showsIndependentAxisLabels, effectiveVerticalAxisMode == .independent, series.count > 1 else {
            return []
        }

        return series.enumerated().compactMap { index, item in
            guard let range = plan.seriesYRanges[item.id] else { return nil }
            return PlotIndependentAxisDescriptor(
                id: item.id,
                index: index,
                label: item.label,
                units: item.units,
                range: range
            )
        }
    }

    private var verticalAxisTitle: String {
        let units = Set(series.map(\.units).filter { !$0.isEmpty })
        let unit = units.count == 1 ? units.first : nil
        let independentAxes = effectiveVerticalAxisMode == .independent && series.count > 1
        let streamName = verticalAxisStreamName

        switch mode {
        case .timeseries:
            if let streamName {
                guard let unit else { return streamName }
                return "\(streamName) (\(unit))"
            }
            if let unit {
                return independentAxes ? "value (\(unit), independent axes)" : "value (\(unit))"
            }
            if units.isEmpty {
                return independentAxes ? "value (independent axes)" : "value"
            }
            return independentAxes ? "value (mixed units, independent axes)" : "value (mixed units)"
        case .fft:
            if let streamName {
                guard let unit else { return "\(streamName) ASD" }
                return "\(streamName) ASD (\(unit)/sqrt(Hz))"
            }
            if let unit {
                let title = "\(unit)/sqrt(Hz)"
                return independentAxes ? "\(title) (independent axes)" : title
            }
            if units.isEmpty {
                return independentAxes ? "ASD (independent axes)" : "ASD"
            }
            return independentAxes ? "ASD (mixed units, independent axes)" : "ASD (mixed units)"
        }
    }

    private var verticalAxisStreamName: String? {
        guard series.count == 1,
              let name = series.first?.label.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }
        return name
    }

    private var reservesRecordingOffset: Bool {
        showsXAxisLabels
            && mode == .timeseries
            && recordingStartSeconds?.isFinite == true
    }

    private func recordingOffsetText(for plan: PlotDataPlan?) -> String? {
        guard reservesRecordingOffset,
              let time = plan?.xRange.upperBound,
              let offset = recordingOffset(at: time) else {
            return nil
        }
        return "+ \(NumericDisplayPolicy.fixed(offset, fractionDigits: 2)) s"
    }

    private func recordingOffset(at time: Double) -> Double? {
        guard let recordingStartSeconds,
              recordingStartSeconds.isFinite,
              time.isFinite else {
            return nil
        }
        return max(0, time - recordingStartSeconds)
    }

#if os(macOS)
    /// Dragging the graph moves it through the stack it is in. Once the
    /// pointer leaves the stack, or when there is no stack to rearrange, the
    /// drag becomes a real one carrying the graph as a PDF.
    private func bodyDragGesture(size: CGSize, plan: PlotDataPlan?, rect: CGRect) -> some Gesture {
        // Measured against the window: the graph moves with the drag, so its
        // own coordinates would chase the pointer.
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($isBodyDragging) { _, isDragging, _ in
                isDragging = true
            }
            .onChanged { value in
                guard brokenOutDragStart != value.startLocation else { return }
                if let reorderHandle, reorderHandle.containsDrag(value.location) {
                    reorderHandle.dragChanged(value.translation.height)
                } else {
                    brokenOutDragStart = value.startLocation
                    reorderHandle?.dragEnded()
                    PlotSystemDrag.begin(
                        pdfData: plotPDFData(size: size, plan: plan, rect: rect),
                        fileName: plotPDFSuggestedName
                    )
                }
            }
    }
#endif

    private func plotPDFItemProvider(size: CGSize, plan: PlotDataPlan?, rect: CGRect) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = plotPDFSuggestedName

        guard let pdfData = plotPDFData(size: size, plan: plan, rect: rect), !pdfData.isEmpty else {
            return provider
        }

        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            visibility: .all
        ) { completion in
            completion(pdfData, nil)
            return nil
        }
        return provider
    }

    private func plotPDFData(size: CGSize, plan: PlotDataPlan?, rect: CGRect) -> Data? {
        guard size.width.isFinite,
              size.height.isFinite,
              size.width > 1,
              size.height > 1 else {
            return nil
        }

        let exportView = traceLayer(size: size, rect: rect, plan: plan)
            .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: exportView)
        renderer.proposedSize = ProposedViewSize(width: size.width, height: size.height)

        let data = NSMutableData()
        renderer.render { renderedSize, renderInContext in
            var mediaBox = CGRect(origin: .zero, size: renderedSize)
            guard let consumer = CGDataConsumer(data: data as CFMutableData),
                  let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
                return
            }

            context.beginPDFPage(nil)
            renderInContext(context)
            context.endPDFPage()
            context.closePDF()
        }

        return data as Data
    }

    private var plotPDFSuggestedName: String {
        let baseName = series.first?.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = baseName?.isEmpty == false ? baseName! : "Twinleaf Plot \(paneID + 1)"
        return "\(Self.sanitizedFilenameStem(title)) \(mode.title).pdf"
    }

    private static func sanitizedFilenameStem(_ value: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "/\\?%*|\"<>:")
            .union(.newlines)
            .union(.controlCharacters)
        let parts = value.components(separatedBy: invalidCharacters)
        let sanitized = parts
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? "Twinleaf Plot" : sanitized
    }

    private func legend(selection: CursorSelection?) -> some View {
        let valuesByID = Dictionary(uniqueKeysWithValues: selection?.values.map { ($0.id, $0) } ?? [])
        let showsNoiseFloors = selection == nil && mode == .fft
        let showsValues = selection != nil || (showsNoiseFloors && series.contains { $0.noiseFloor != nil })

        return PlotLegendBox(rendersForPrint: rendersForPrint) {
            legendRows(
                valuesByID: valuesByID,
                showsNoiseFloors: showsNoiseFloors,
                showsValues: showsValues
            )

            if let selection {
                PlotLegendCursorRow(
                    xText: selection.xText,
                    accessibilityLabel: "Cursor time \(selection.xText)"
                )
            }
        }
        .overlay {
            if isPlotDropTargeted {
                RoundedRectangle(cornerRadius: Self.legendCornerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: isPlotDropTargeted)
    }

    private static let legendSafeAreaMargin: CGFloat = 8
    private static let legendTopSafeAreaMargin: CGFloat = 3
    private static let legendCornerRadius = PlotLegendBox<EmptyView>.cornerRadius
    private static let legendMinimumContentWidth: CGFloat = 120

    private func noiseFloorText(_ value: Double, units: String) -> String {
        let formatted = String(format: "%.3g", value)
        guard !units.isEmpty else { return "Floor \(formatted) ASD" }
        return "Floor \(formatted) \(units)/√Hz"
    }

    @ViewBuilder
    private func legendRows(
        valuesByID: [ColumnKey: CursorValue],
        showsNoiseFloors: Bool,
        showsValues: Bool
    ) -> some View {
        if series.isEmpty {
            Image(systemName: "plus")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
        } else {
            // A Grid keeps the value column aligned across rows while every
            // row stays only as wide as its own contents need. The gap between
            // the two columns is padding inside the value cell rather than grid
            // spacing, so the cell's drag hit area reaches the label beside it.
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 6) {
                ForEach(Array(series.enumerated()), id: \.element.id) { index, item in
                    GridRow {
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(colors[index % colors.count])
                                .frame(width: 18, height: 4)
                                .opacity(item.isDimmedInLegend ? 0.35 : 1)
                            Text(item.label)
                                .font(.body)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(item.isDimmedInLegend ? .secondary : .primary)
                            if item.isOutsideTimeWindow {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.yellow)
                                    .help("This stream's time reference doesn't match the graph's first stream, so it can't be shown on the same time axis.")
                            } else if item.isWarmingUp {
                                // Nothing is wrong: a derived channel needs a
                                // full source window before its first estimate.
                                Text("warming up")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .help("Collecting enough data for the first estimate.")
                            }
                        }
                        .contentShape(Rectangle())
                        .onDrag {
                            PlotColumnDragPayload(keys: [item.key], sourcePaneID: paneID).itemProvider
                        }
                        .contextMenu { legendMenu(item) }

                        if showsValues {
                            legendValue(
                                for: item,
                                hoverValue: valuesByID[item.id],
                                showsNoiseFloors: showsNoiseFloors
                            )
                            .padding(.leading, 12)
                            .gridColumnAlignment(.trailing)
                            .contentShape(Rectangle())
                            .onDrag {
                                PlotColumnDragPayload(keys: [item.key], sourcePaneID: paneID).itemProvider
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func legendValue(
        for item: PlotSeries,
        hoverValue: CursorValue?,
        showsNoiseFloors: Bool
    ) -> some View {
        if let hoverValue {
            Text(hoverValue.yText)
                .font(.body.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
        } else if showsNoiseFloors, let floor = item.noiseFloor {
            Text(noiseFloorText(floor, units: item.units))
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            Color.clear.frame(width: 0, height: 0)
        }
    }

    private var emptyPlotMessage: some View {
        Text("Select one or more streams")
            .font(.title3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    // Centers the empty-plot message in the part of the plot frame left in
    // view. A host that runs the plot under a sidebar reports the sidebar in
    // `legendSafeAreaInsets`, so the message centers beside it, not behind it.
    private func emptyPlotMessageInsets(size: CGSize, rect: CGRect) -> EdgeInsets {
        EdgeInsets(
            top: max(0, rect.minY),
            leading: max(0, rect.minX, legendSafeAreaInsets.leading),
            bottom: max(0, size.height - rect.maxY),
            trailing: max(0, size.width - rect.maxX, legendSafeAreaInsets.trailing)
        )
    }

    // The legend hangs off the plot frame's leading edge, so it may run right
    // up to the frame's trailing edge before its labels have to truncate.
    private func legendMaxWidth(rect: CGRect) -> CGFloat {
        let leading = legendSafeAreaInsets.leading + Self.legendSafeAreaMargin
        return max(leading + Self.legendMinimumContentWidth, rect.maxX)
    }

    private var totalPointCount: Int {
        series.reduce(0) { $0 + $1.points.count }
    }

    private func cursorSelectionSignature(_ selection: CursorSelection?) -> CursorSelectionSignature? {
        selection.map(CursorSelectionSignature.init)
    }

    private var effectiveVerticalAxisMode: VerticalAxisMode {
        verticalAxisMode
    }

    private func plotRect(size: CGSize) -> CGRect {
        let leftInset = PlotAxisLayout.plotFrameEdgeInset
        let rightInset = rightPlotInset(for: size)
        let topInset = max(0, topPlotInset)
        let bottomInset = bottomPlotInset
        return CGRect(
            x: leftInset,
            y: topInset,
            width: max(20, size.width - leftInset - rightInset),
            height: max(20, size.height - topInset - bottomInset)
        )
    }

    private var bottomPlotInset: CGFloat {
        Self.bottomAxisInset(
            showsXAxisLabels: showsXAxisLabels,
            mode: mode,
            recordingStartSeconds: recordingStartSeconds
        )
    }

    static func bottomAxisInset(
        showsXAxisLabels: Bool,
        mode: PlotMode,
        recordingStartSeconds: Double?
    ) -> CGFloat {
        guard showsXAxisLabels else { return 0 }
        let hasOffset = mode == .timeseries && recordingStartSeconds?.isFinite == true
        return hasOffset ? 62 : 50
    }

    private func rightPlotInset(for size: CGSize) -> CGFloat {
        Self.rightAxisInset(
            size: size,
            verticalAxisMode: effectiveVerticalAxisMode,
            seriesCount: series.count,
            rightAxisReservationCount: rightAxisReservationCount,
            showsIndependentAxisLabels: showsIndependentAxisLabels
        )
    }

    static func rightAxisInset(
        size: CGSize,
        verticalAxisMode: VerticalAxisMode,
        seriesCount: Int,
        rightAxisReservationCount: Int,
        showsIndependentAxisLabels: Bool
    ) -> CGFloat {
        let baseInset = PlotAxisLayout.sharedVerticalAxisInset
        let ownAxisCount = showsIndependentAxisLabels && verticalAxisMode == .independent && seriesCount > 1
            ? seriesCount
            : 0
        let axisCount = max(rightAxisReservationCount, ownAxisCount)
        guard axisCount > 1 else {
            return baseInset
        }

        let desiredInset = PlotAxisLayout.rightTickLabelLaneWidth
            + PlotAxisLayout.independentAxisGutterGap
            + CGFloat(axisCount) * PlotAxisLayout.independentAxisSlotWidth
        let maximumInset = max(PlotAxisLayout.sharedVerticalAxisInset, size.width * 0.28)
        return min(max(desiredInset, PlotAxisLayout.sharedVerticalAxisInset), maximumInset)
    }

    private func map(
        _ point: PlotPoint,
        rect: CGRect,
        xRange: ClosedRange<Double>,
        yRange: ClosedRange<Double>,
        useLogX: Bool,
        useLogY: Bool
    ) -> CGPoint {
        let xFraction = plotAxisFraction(point.x, in: xRange, useLog: useLogX)
        let yFraction = plotAxisFraction(point.y, in: yRange, useLog: useLogY)
        return CGPoint(
            x: rect.minX + rect.width * CGFloat(xFraction),
            y: rect.maxY - rect.height * CGFloat(yFraction)
        )
    }

    /// What the cursor reads at `location`. Snapped, each series reports its
    /// sample nearest the pointer's x; free (Option held), each reports the
    /// value its own y axis has at the pointer, wherever the data is.
    private func cursorSelection(
        size: CGSize,
        location: CGPoint,
        plan: PlotDataPlan?,
        snapsToData: Bool
    ) -> CursorSelection? {
        let profileStart = PlotProfiler.start()
        var checkedPoints = 0
        defer {
            PlotProfiler.finish(
                "plot.cursor",
                start: profileStart,
                details: "mode=\(mode.rawValue) series=\(series.count) points=\(totalPointCount) checked=\(checkedPoints)"
            )
        }

        let rect = plotRect(size: size)
        guard rect.contains(location), let plan, plan.hasData else { return nil }

        let useLogX = plan.useLogX
        let useLogY = plan.useLogY
        let xRange = plan.xRange
        let sharedYRange = plan.sharedYRange
        let seriesYRanges = plan.seriesYRanges

        let xFraction = Double((location.x - rect.minX) / max(rect.width, 1))
        let cursorX = plotAxisCoordinate(fraction: xFraction, in: xRange, useLog: useLogX)
        let screenX = rect.minX + rect.width * CGFloat(plotAxisFraction(cursorX, in: xRange, useLog: useLogX))
        let relativeX = mode == .timeseries ? cursorX - xRange.upperBound : cursorX

        var values: [CursorValue] = []
        let cursorXMapped = plotAxisValue(cursorX, useLog: useLogX)

        for (index, item) in series.enumerated() {
            let yRange = effectiveVerticalAxisMode == .independent
                ? seriesYRanges[item.id] ?? sharedYRange
                : sharedYRange

            guard snapsToData else {
                let yFraction = Double((rect.maxY - location.y) / max(rect.height, 1))
                let cursorY = plotAxisCoordinate(fraction: yFraction, in: yRange, useLog: useLogY)
                values.append(
                    CursorValue(
                        id: item.id,
                        label: item.label,
                        color: colors[index % colors.count],
                        screenPoint: CGPoint(x: screenX, y: location.y),
                        yText: formatCursorY(cursorY, units: item.units)
                    )
                )
                continue
            }

            var nearestPoint: PlotPoint?
            var nearestDistance = Double.infinity
            for pointIndex in plotCursorCandidateRange(in: item.points, near: cursorX) {
                checkedPoints += 1
                let point = item.points[pointIndex]
                if !point.x.isFinite || !point.y.isFinite { continue }
                if useLogX && point.x <= 0 { continue }
                if useLogY && point.y <= 0 { continue }
                if point.x < xRange.lowerBound || point.x > xRange.upperBound { continue }

                let distance = abs(plotAxisValue(point.x, useLog: useLogX) - cursorXMapped)
                guard distance < nearestDistance else { continue }

                nearestDistance = distance
                nearestPoint = point
            }

            guard let point = nearestPoint else { continue }
            values.append(
                CursorValue(
                    id: item.id,
                    label: item.label,
                    color: colors[index % colors.count],
                    screenPoint: map(
                        point,
                        rect: rect,
                        xRange: xRange,
                        yRange: yRange,
                        useLogX: useLogX,
                        useLogY: useLogY
                    ),
                    yText: formatCursorY(point.y, units: item.units)
                )
            )
        }

        guard !values.isEmpty else { return nil }
        return CursorSelection(
            screenX: screenX,
            freeScreenY: snapsToData ? nil : location.y,
            xText: formatCursorX(relativeX),
            values: values
        )
    }

    // MARK: - Plan computation (single combined pass over all points)

    private func computePlan() -> PlotDataPlan? {
        let useLogX = mode == .fft && fftLogX
        let useLogY = mode == .fft ? fftLogY : logY
        let key = PlotPlanKey(
            plotRevision: plotRevision,
            mode: mode,
            axisMode: effectiveVerticalAxisMode,
            windowSeconds: windowSeconds,
            viewportEnd: viewportEnd,
            useLogX: useLogX,
            useLogY: useLogY,
            seriesCount: series.count
        )
        if let cached = planCache.lookup(for: key) {
            return cached
        }
        let plan = makePlan(useLogX: useLogX, useLogY: useLogY)
        planCache.store(key: key, plan: plan)
        return plan
    }

    private func makePlan(useLogX: Bool, useLogY: Bool) -> PlotDataPlan? {
        guard !series.isEmpty else { return nil }

        // Resolve x range. In timeseries mode we know the window from
        // configuration, so we only scan all points for x bounds when we
        // truly need to (FFT, or timeseries with no upstream viewport hint).
        var xMin = Double.infinity
        var xMax = -Double.infinity
        let needsXScan = mode == .fft || viewportEnd == nil
        if needsXScan {
            for item in series {
                for point in item.points {
                    if !point.x.isFinite || !point.y.isFinite { continue }
                    if useLogX && point.x <= 0 { continue }
                    if useLogY && point.y <= 0 { continue }
                    if point.x < xMin { xMin = point.x }
                    if point.x > xMax { xMax = point.x }
                }
            }
            guard xMin.isFinite, xMax.isFinite, xMin < xMax else { return nil }
        }

        let xRange: ClosedRange<Double>
        switch mode {
        case .timeseries:
            let window = max(windowSeconds, 1e-6)
            let end: Double
            if let v = viewportEnd, v.isFinite {
                end = v
            } else if xMax.isFinite {
                end = xMax
            } else {
                return nil
            }
            xRange = (end - window)...end
        case .fft:
            xRange = snappedAxisRange(axis: .x, rawLower: xMin, rawUpper: xMax, useLog: useLogX)
        }

        let ySnapshot = yAxisRangeSnapshot(
            xRange: xRange,
            useLogX: useLogX,
            useLogY: useLogY
        )
        return PlotDataPlan(
            xRange: xRange,
            sharedYRange: ySnapshot.sharedYRange,
            seriesYRanges: ySnapshot.seriesYRanges,
            useLogX: useLogX,
            useLogY: useLogY,
            hasData: ySnapshot.hasData
        )
    }

    private func yAxisRangeSnapshot(
        xRange: ClosedRange<Double>,
        useLogX: Bool,
        useLogY: Bool
    ) -> PlotAxisRangeSnapshot {
        let key = PlotAxisRangeScanKey(
            mode: mode,
            axisMode: effectiveVerticalAxisMode,
            windowSeconds: mode == .timeseries ? windowSeconds : nil,
            useLogX: useLogX,
            useLogY: useLogY,
            seriesIDs: series.map(\.id)
        )
        let minimumInterval = mode == .timeseries
            ? PlotAxisRangeUpdateCadence.timeseriesMinimumInterval
            : 0

        return axisRangeScanCache.snapshot(
            for: key,
            now: ProcessInfo.processInfo.systemUptime,
            minimumInterval: minimumInterval
        ) {
            scanYRanges(xRange: xRange, useLogX: useLogX, useLogY: useLogY)
        }
    }

    private func scanYRanges(
        xRange: ClosedRange<Double>,
        useLogX: Bool,
        useLogY: Bool
    ) -> PlotAxisRangeSnapshot {
        // Single Y pass: compute shared min/max and per-series min/max in
        // one walk, gated by the resolved xRange.
        let needsIndependent = effectiveVerticalAxisMode == .independent && series.count > 1
        var sharedYMin = Double.infinity
        var sharedYMax = -Double.infinity
        var perSeries: [ColumnKey: ClosedRange<Double>] = [:]
        if needsIndependent {
            perSeries.reserveCapacity(series.count)
        }

        for item in series {
            var yMin = Double.infinity
            var yMax = -Double.infinity
            for point in item.points {
                if !point.x.isFinite || !point.y.isFinite { continue }
                if useLogX && point.x <= 0 { continue }
                if useLogY && point.y <= 0 { continue }
                if point.x < xRange.lowerBound || point.x > xRange.upperBound { continue }
                if point.y < yMin { yMin = point.y }
                if point.y > yMax { yMax = point.y }
            }
            guard yMin.isFinite, yMax.isFinite else { continue }
            if yMin < sharedYMin { sharedYMin = yMin }
            if yMax > sharedYMax { sharedYMax = yMax }
            if needsIndependent {
                perSeries[item.id] = resolvedYRange(
                    minY: yMin,
                    maxY: yMax,
                    useLogY: useLogY,
                    seriesID: item.id
                )
            }
        }

        guard sharedYMin.isFinite, sharedYMax.isFinite else {
            return PlotAxisRangeSnapshot(
                sharedYRange: 0...1,
                seriesYRanges: [:],
                hasData: false
            )
        }

        let sharedYRange = resolvedYRange(minY: sharedYMin, maxY: sharedYMax, useLogY: useLogY)
        return PlotAxisRangeSnapshot(
            sharedYRange: sharedYRange,
            seriesYRanges: perSeries,
            hasData: true
        )
    }

    private func resolvedYRange(
        minY: Double,
        maxY: Double,
        useLogY: Bool,
        seriesID: ColumnKey? = nil
    ) -> ClosedRange<Double> {
        // A linear axis keeps its linear-span hysteresis; a log axis — in
        // either mode — snaps to decades and measures hysteresis in orders of
        // magnitude, because a linear margin over a range spanning decades is
        // set entirely by the topmost one.
        guard mode == .fft || useLogY else {
            let ideal = plotPaddedYRange(minY: minY, maxY: maxY, useLogY: useLogY)
            return timeseriesAxisRangeMemory.hystereticRange(
                mode: mode,
                axis: .y,
                seriesID: seriesID,
                ideal: ideal,
                rawLower: minY,
                rawUpper: maxY,
                hysteresisFraction: PlotAxisHysteresis.clamped(yAxisHysteresis)
            )
        }
        return snappedAxisRange(
            axis: .y,
            seriesID: seriesID,
            rawLower: minY,
            rawUpper: maxY,
            useLog: useLogY
        )
    }

    private func snappedAxisRange(
        axis: PlotAxisKind,
        seriesID: ColumnKey? = nil,
        rawLower: Double,
        rawUpper: Double,
        useLog: Bool
    ) -> ClosedRange<Double> {
        snappedAxisRangeMemory.snappedRange(
            mode: mode,
            axis: axis,
            seriesID: seriesID,
            scale: useLog ? .log : .linear,
            rawLower: rawLower,
            rawUpper: rawUpper,
            hysteresisFraction: PlotAxisHysteresis.clamped(fftAxisHysteresis)
        )
    }

    private func formatCursorX(_ value: Double) -> String {
        switch mode {
        case .timeseries:
            return "\(String(format: "%.3f", value)) s"
        case .fft:
            return "\(plotFormatTick(value)) Hz"
        }
    }

    private func formatCursorY(_ value: Double, units: String) -> String {
        plotFormatCursorValue(value, units: units)
    }
}

/// Routes drags over a graph: columns dropped on its body join it, columns
/// dropped in its top or bottom band ask the host for a new graph there, and
/// any other accepted type is handed straight to the host.
#if os(macOS)
/// Starts an AppKit drag of a graph's PDF from inside a gesture that is
/// already under way, which SwiftUI's own `.onDrag` cannot do.
@MainActor
private enum PlotSystemDrag {
    private static let source = Source()
    private static let promiseDelegate = PromiseDelegate()

    static func begin(pdfData: Data?, fileName: String) {
        guard let pdfData, !pdfData.isEmpty,
              let event = NSApp.currentEvent,
              event.type == .leftMouseDragged || event.type == .leftMouseDown,
              let view = event.window?.contentView else {
            return
        }

        let provider = PDFPromiseProvider(fileType: UTType.pdf.identifier, delegate: promiseDelegate)
        provider.pdfData = pdfData
        provider.fileName = fileName

        let item = NSDraggingItem(pasteboardWriter: provider)
        let image = NSImage(data: pdfData)
        let imageSize = image?.size ?? CGSize(width: 240, height: 150)
        let scale = min(1, 260 / max(imageSize.width, 1))
        let dragSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        let location = view.convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            CGRect(
                x: location.x - dragSize.width / 2,
                y: location.y - dragSize.height / 2,
                width: dragSize.width,
                height: dragSize.height
            ),
            contents: image
        )
        view.beginDraggingSession(with: [item], event: event, source: source)
    }

    private final class Source: NSObject, NSDraggingSource {
        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            .copy
        }
    }

    /// Offers the PDF both as a file to be written where it is dropped and as
    /// PDF data for apps that paste it in place.
    private final class PDFPromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
        var pdfData = Data()
        var fileName = "Twinleaf Plot.pdf"

        override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
            super.writableTypes(for: pasteboard) + [.pdf]
        }

        override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
            type == .pdf ? pdfData : super.pasteboardPropertyList(forType: type)
        }
    }

    private final class PromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            fileNameForType fileType: String
        ) -> String {
            (filePromiseProvider as? PDFPromiseProvider)?.fileName ?? "Twinleaf Plot.pdf"
        }

        nonisolated func filePromiseProvider(
            _ filePromiseProvider: NSFilePromiseProvider,
            writePromiseTo url: URL,
            completionHandler: @escaping (Error?) -> Void
        ) {
            do {
                try (filePromiseProvider as? PDFPromiseProvider)?.pdfData.write(to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
#endif

private struct PlotCanvasDropDelegate: DropDelegate {
    /// Y positions bounding the body of the graph; nil disables edge drops
    /// for columns.
    let edgeBands: (top: CGFloat, bottom: CGFloat)?
    let middleY: CGFloat
    let edgeOnlyTypes: [UTType]
    let otherTypes: [UTType]
    @Binding var isTargeted: Bool
    @Binding var edge: VerticalEdge?
    @Binding var edgeMovesGraph: Bool
    let onColumnsDropped: (PlotColumnDragPayload, VerticalEdge?) -> Void
    let onEdgeItemsDropped: ([NSItemProvider], VerticalEdge) -> Bool
    let onOtherItemsDropped: ([NSItemProvider]) -> Bool
    let onOtherItemsHover: (CGFloat?) -> Void

    private static let columnTypes = [PlotColumnDragPayload.contentType]

    private enum Content {
        case columns
        case edgeOnly
        case other
    }

    private func content(of info: DropInfo) -> Content {
        if info.hasItemsConforming(to: Self.columnTypes) { return .columns }
        if !edgeOnlyTypes.isEmpty, info.hasItemsConforming(to: edgeOnlyTypes) { return .edgeOnly }
        return .other
    }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: Self.columnTypes + edgeOnlyTypes + otherTypes)
    }

    func dropEntered(info: DropInfo) {
        updateTarget(info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        updateTarget(info)
        return DropProposal(operation: content(of: info) == .edgeOnly ? .move : .copy)
    }

    func dropExited(info: DropInfo) {
        clearTarget()
        if content(of: info) == .other { onOtherItemsHover(nil) }
    }

    func performDrop(info: DropInfo) -> Bool {
        let dropEdge = targetEdge(info)
        clearTarget()
        switch content(of: info) {
        case .columns:
            let onColumnsDropped = onColumnsDropped
            return PlotColumnDragPayload.loadFirst(from: info.itemProviders(for: Self.columnTypes)) { payload in
                guard let payload else { return }
                onColumnsDropped(payload, dropEdge)
            }
        case .edgeOnly:
            guard let dropEdge else { return false }
            return onEdgeItemsDropped(info.itemProviders(for: edgeOnlyTypes), dropEdge)
        case .other:
            return onOtherItemsDropped(info.itemProviders(for: otherTypes))
        }
    }

    private func targetEdge(_ info: DropInfo) -> VerticalEdge? {
        switch content(of: info) {
        case .columns:
            guard let edgeBands else { return nil }
            if info.location.y < edgeBands.top { return .top }
            if info.location.y > edgeBands.bottom { return .bottom }
            return nil
        case .edgeOnly:
            return info.location.y < middleY ? .top : .bottom
        case .other:
            return nil
        }
    }

    private func updateTarget(_ info: DropInfo) {
        let content = content(of: info)
        guard content != .other else {
            onOtherItemsHover(info.location.y)
            return
        }
        let newEdge = targetEdge(info)
        // Set before the edge, whose change is what the host is told about.
        let movesGraph = content == .edgeOnly
        if edgeMovesGraph != movesGraph { edgeMovesGraph = movesGraph }
        if edge != newEdge { edge = newEdge }
        let targetsBody = content == .columns && newEdge == nil
        if isTargeted != targetsBody { isTargeted = targetsBody }
    }

    private func clearTarget() {
        if isTargeted { isTargeted = false }
        if edge != nil { edge = nil }
    }
}

private struct PlotAxesLayer: View, Equatable {
    let canvasSize: CGSize
    let plotRect: CGRect
    let descriptor: PlotAxisDescriptor
    let traceColors: [Color]
    let traceColorSignature: String

    nonisolated static func == (lhs: PlotAxesLayer, rhs: PlotAxesLayer) -> Bool {
        lhs.canvasSize == rhs.canvasSize
            && lhs.plotRect == rhs.plotRect
            && lhs.descriptor == rhs.descriptor
            && lhs.traceColorSignature == rhs.traceColorSignature
    }

    var body: some View {
        Canvas { context, size in
            let profileStart = PlotProfiler.start()
            drawAll(context: &context, size: size)
            PlotProfiler.finish(
                "plot.axes.draw",
                start: profileStart,
                details: "mode=\(descriptor.mode.rawValue) hasData=\(descriptor.hasData) size=\(Int(size.width))x\(Int(size.height))"
            )
        }
    }

    private func drawAll(context: inout GraphicsContext, size: CGSize) {
        drawGrid(context: &context)

        // With no data, PlotCanvas overlays its empty-plot message.
        guard descriptor.hasData else { return }

        drawAxisLabels(context: &context, size: size)
        drawIndependentAxes(context: &context, size: size)
    }

    private func drawGrid(context: inout GraphicsContext) {
        let rect = plotRect
        let xRange = descriptor.xRange
        let yRange = descriptor.yRange
        let useLogX = descriptor.useLogX
        let useLogY = descriptor.useLogY

        var minorGrid = Path()
        for tick in descriptor.xSubticks {
            let xFraction = plotAxisFraction(tick, in: xRange, useLog: useLogX)
            let x = rect.minX + rect.width * CGFloat(xFraction)
            minorGrid.move(to: CGPoint(x: x, y: rect.minY))
            minorGrid.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        for tick in descriptor.ySubticks {
            let yFraction = plotAxisFraction(tick, in: yRange, useLog: useLogY)
            let y = rect.maxY - rect.height * CGFloat(yFraction)
            minorGrid.move(to: CGPoint(x: rect.minX, y: y))
            minorGrid.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.stroke(minorGrid, with: .color(.secondary.opacity(0.08)), lineWidth: 0.7)

        var grid = Path()
        for tick in descriptor.xTicks {
            let xFraction = plotAxisFraction(tick, in: xRange, useLog: useLogX)
            let x = rect.minX + rect.width * CGFloat(xFraction)
            grid.move(to: CGPoint(x: x, y: rect.minY))
            grid.addLine(to: CGPoint(x: x, y: rect.maxY))
        }
        for tick in descriptor.yTicks {
            let yFraction = plotAxisFraction(tick, in: yRange, useLog: useLogY)
            let y = rect.maxY - rect.height * CGFloat(yFraction)
            grid.move(to: CGPoint(x: rect.minX, y: y))
            grid.addLine(to: CGPoint(x: rect.maxX, y: y))
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.22)), lineWidth: 1)

        var frame = Path()
        frame.addRect(rect)
        context.stroke(frame, with: .color(.secondary.opacity(0.45)), lineWidth: 1)
    }

    private func drawAxisLabels(context: inout GraphicsContext, size: CGSize) {
        let rect = plotRect
        let xRange = descriptor.xRange
        let yRange = descriptor.yRange
        let useLogX = descriptor.useLogX
        let useLogY = descriptor.useLogY

        for tick in descriptor.xTicks where descriptor.showsXAxisLabels {
            let xFraction = plotAxisFraction(tick, in: xRange, useLog: useLogX)
            let x = rect.minX + rect.width * CGFloat(xFraction)
            let label = Text(plotFormatTick(tick))
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            let clampedX = min(max(x, rect.minX + 3), rect.maxX - 3)
            let anchor: UnitPoint = if x <= rect.minX + 3 {
                .leading
            } else if x >= rect.maxX - 3 {
                .trailing
            } else {
                .center
            }
            context.draw(label, at: CGPoint(x: clampedX, y: rect.maxY + 14), anchor: anchor)
        }

        let usesIndependentAxisGutter = !descriptor.independentAxes.isEmpty
        let yLabelX = rect.maxX + PlotAxisLayout.rightTickLabelPadding
        let hasRightLabelLane = yLabelX < size.width - 8
        let yLabelAnchor: UnitPoint = hasRightLabelLane ? .leading : .trailing
        let yLabelDrawX = hasRightLabelLane ? yLabelX : size.width - 4

        for tick in descriptor.yTicks {
            let yFraction = plotAxisFraction(tick, in: yRange, useLog: useLogY)
            let y = rect.maxY - rect.height * CGFloat(yFraction)
            let label = Text(plotFormatTick(tick))
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            context.draw(label, at: CGPoint(x: yLabelDrawX, y: y), anchor: yLabelAnchor)
        }

        if descriptor.showsXAxisLabels {
            let xTitle = Text(descriptor.mode == .fft ? "frequency (Hz)" : "Time (s)")
                .font(.body)
                .foregroundStyle(.secondary)
            let titleY = rect.maxY + (descriptor.reservesRecordingOffset
                ? PlotAxisLayout.xAxisTitleWithOffsetYOffset
                : PlotAxisLayout.xAxisTitleYOffset)
            context.draw(xTitle, at: CGPoint(x: rect.midX, y: titleY), anchor: .center)
        }

        var labelContext = context
        let titleOffset = usesIndependentAxisGutter
            ? PlotAxisLayout.rightTickLabelLaneWidth - 8
            : 70
        labelContext.translateBy(x: min(rect.maxX + titleOffset, size.width - 12), y: rect.midY)
        labelContext.rotate(by: .degrees(90))
        let yTitle = Text(descriptor.verticalAxisTitle)
            .font(.body)
            .foregroundStyle(.secondary)
        labelContext.draw(yTitle, at: .zero, anchor: .center)
    }

    private func drawIndependentAxes(context: inout GraphicsContext, size: CGSize) {
        let axisItems = descriptor.independentAxes
        guard axisItems.count > 1 else { return }

        let rect = plotRect
        let gutterWidth = max(0, size.width - rect.maxX)
        let firstX = rect.maxX
            + PlotAxisLayout.rightTickLabelLaneWidth
            + PlotAxisLayout.independentAxisGutterGap
        guard gutterWidth >= PlotAxisLayout.rightTickLabelLaneWidth + 34 else { return }

        let availableWidth = max(
            1,
            gutterWidth
                - PlotAxisLayout.rightTickLabelLaneWidth
                - PlotAxisLayout.independentAxisGutterGap
                - 16
        )
        let axisSpacing = axisItems.count > 1
            ? min(34, max(18, availableWidth / CGFloat(axisItems.count - 1)))
            : 0

        for (axisIndex, axisItem) in axisItems.enumerated() {
            let x = min(firstX + CGFloat(axisIndex) * axisSpacing, size.width - 36)
            let color = traceColors[axisItem.index % traceColors.count]

            var axis = Path()
            axis.move(to: CGPoint(x: x, y: rect.minY))
            axis.addLine(to: CGPoint(x: x, y: rect.maxY))
            axis.move(to: CGPoint(x: x - 4, y: rect.minY))
            axis.addLine(to: CGPoint(x: x + 4, y: rect.minY))
            axis.move(to: CGPoint(x: x - 4, y: rect.maxY))
            axis.addLine(to: CGPoint(x: x + 4, y: rect.maxY))
            axis.move(to: CGPoint(x: x - 3, y: rect.midY))
            axis.addLine(to: CGPoint(x: x + 3, y: rect.midY))
            context.stroke(axis, with: .color(color.opacity(0.86)), lineWidth: 1.2)

            let laneOffset = CGFloat(axisIndex % 3) * 10
            let centerLaneOffset = CGFloat((axisIndex % 3) - 1) * 9
            let labelX = x + 4
            let upperLabel = Text(plotFormatIndependentAxisValue(axisItem.range.upperBound, units: axisItem.units))
                .font(.body.monospacedDigit())
                .foregroundStyle(color)
            let centerValue = axisItem.range.lowerBound
                + (axisItem.range.upperBound - axisItem.range.lowerBound) * 0.5
            let centerLabel = Text(plotFormatIndependentAxisValue(centerValue, units: axisItem.units))
                .font(.body.monospacedDigit())
                .foregroundStyle(color.opacity(0.9))
            let lowerLabel = Text(plotFormatIndependentAxisValue(axisItem.range.lowerBound, units: axisItem.units))
                .font(.body.monospacedDigit())
                .foregroundStyle(color)
            context.draw(
                upperLabel,
                at: CGPoint(x: labelX, y: rect.minY + 8 + laneOffset),
                anchor: .leading
            )
            context.draw(
                centerLabel,
                at: CGPoint(x: labelX, y: rect.midY + centerLaneOffset),
                anchor: .leading
            )
            context.draw(
                lowerLabel,
                at: CGPoint(x: labelX, y: rect.maxY - 8 - laneOffset),
                anchor: .leading
            )
        }
    }
}

private struct PlotRecordingOffsetLayer: View, Equatable {
    let canvasSize: CGSize
    let plotRect: CGRect
    let offsetText: String?

    nonisolated static func == (lhs: PlotRecordingOffsetLayer, rhs: PlotRecordingOffsetLayer) -> Bool {
        lhs.canvasSize == rhs.canvasSize
            && lhs.plotRect == rhs.plotRect
            && lhs.offsetText == rhs.offsetText
    }

    var body: some View {
        Canvas { context, _ in
            guard let offsetText else { return }
            let label = Text(offsetText)
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
            context.draw(
                label,
                at: CGPoint(
                    x: plotRect.maxX,
                    y: plotRect.maxY + PlotAxisLayout.xAxisTitleWithOffsetYOffset
                ),
                anchor: .trailing
            )
        }
    }
}

// MARK: - PlotTraceLayer
//
// The trace layer renders only dynamic series paths. Axes and labels live in
// a separate Equatable layer keyed on the effective axis descriptor, so plot
// frames can update traces without rebuilding text and grid display lists.
private struct PlotTraceLayer: View, Equatable {
    let revision: UInt64
    let canvasSize: CGSize
    let plotRect: CGRect
    let traceColors: [Color]
    let traceColorSignature: String
    let plan: PlotDataPlan?
    let series: [PlotSeries]
    let mode: PlotMode
    let effectiveAxisMode: VerticalAxisMode
    /// How far before the x range points are still drawn. A scrolling trace
    /// is slid right by up to this much, bringing them into view.
    var leadInSeconds: Double = 0
    var rendersAsynchronously = true

    // `nonisolated` so the conformance can be referenced off the main actor.
    // SwiftUI's View protocol pulls types onto the main actor, but the
    // Equatable protocol witness is nonisolated; without this annotation
    // the compiler flags it as a strict-concurrency violation.
    nonisolated static func == (lhs: PlotTraceLayer, rhs: PlotTraceLayer) -> Bool {
        // Skip series/plan: revision gates real data changes.
        lhs.revision == rhs.revision
            && lhs.canvasSize == rhs.canvasSize
            && lhs.plotRect == rhs.plotRect
            && lhs.traceColorSignature == rhs.traceColorSignature
            && lhs.mode == rhs.mode
            && lhs.effectiveAxisMode == rhs.effectiveAxisMode
            && lhs.leadInSeconds == rhs.leadInSeconds
            && lhs.rendersAsynchronously == rhs.rendersAsynchronously
    }

    var body: some View {
        Canvas(rendersAsynchronously: rendersAsynchronously) { context, size in
            let profileStart = PlotProfiler.start()
            drawAll(context: &context, size: size)
            PlotProfiler.finish(
                "plot.trace.draw",
                start: profileStart,
                details: "mode=\(mode.rawValue) axis=\(effectiveAxisMode.rawValue) series=\(series.count) size=\(Int(size.width))x\(Int(size.height))"
            )
        }
    }

    private func drawAll(context: inout GraphicsContext, size: CGSize) {
        guard let plan, plan.hasData else { return }

        let polylines = plotTracePolylines(
            plan: plan,
            series: series,
            rect: plotRect,
            effectiveAxisMode: effectiveAxisMode,
            leadInSeconds: leadInSeconds
        )
        for (index, points) in polylines.enumerated() where points.count >= 2 {
            var path = Path()
            path.addLines(points)
            context.stroke(
                path,
                with: .color(traceColors[index % traceColors.count]),
                lineWidth: plotTraceLineWidth
            )
        }
    }
}

private let plotTraceLineWidth: CGFloat = 1.6

/// Each series as a run of points in `rect`, without the points that cannot
/// be drawn. Points up to `leadInSeconds` before the x range are kept: a
/// scrolling trace is slid right by up to that much, bringing them into view.
private func plotTracePolylines(
    plan: PlotDataPlan,
    series: [PlotSeries],
    rect: CGRect,
    effectiveAxisMode: VerticalAxisMode,
    leadInSeconds: Double = 0
) -> [[CGPoint]] {
    let useLogX = plan.useLogX
    let useLogY = plan.useLogY
    let xRange = plan.xRange

    // Precompute axis transforms once per axis. The inner loop then
    // does at most one log10 per point instead of six.
    let xMap = AxisMapping(range: xRange, useLog: useLogX)
    let xLower = xRange.lowerBound - leadInSeconds
    let xUpper = xRange.upperBound

    return series.map { item in
        let yRange = effectiveAxisMode == .independent
            ? plan.seriesYRanges[item.id] ?? plan.sharedYRange
            : plan.sharedYRange
        let yMap = AxisMapping(range: yRange, useLog: useLogY)

        var points: [CGPoint] = []
        points.reserveCapacity(item.points.count)
        for point in item.points {
            if !point.x.isFinite || !point.y.isFinite { continue }
            if useLogX && point.x <= 0 { continue }
            if useLogY && point.y <= 0 { continue }
            if point.x < xLower || point.x > xUpper { continue }
            let xFrac = xMap.fraction(point.x)
            let yFrac = yMap.fraction(point.y)
            points.append(CGPoint(
                x: rect.minX + rect.width * CGFloat(xFrac),
                y: rect.maxY - rect.height * CGFloat(yFrac)
            ))
        }
        return points
    }
}

/// `points` without the ones that lie on a straight run between their
/// neighbours, to within `tolerance`. The points must run left to right, as
/// a timeseries does. A signal that holds or ramps keeps only its corners.
private func plotSimplifiedPolyline(_ points: [CGPoint], tolerance: CGFloat = 0.25) -> [CGPoint] {
    guard points.count > 2 else { return points }
    var kept: [CGPoint] = [points[0]]
    kept.reserveCapacity(points.count)

    var anchor = points[0]
    // The slopes of a line from the anchor that passes within the tolerance,
    // measured in y, of every point skipped since it.
    var lowest = -CGFloat.infinity
    var highest = CGFloat.infinity
    var candidate = points[1]

    for point in points.dropFirst(2) {
        var skips = false
        let run = candidate.x - anchor.x
        if run > 0 {
            lowest = max(lowest, (candidate.y - tolerance - anchor.y) / run)
            highest = min(highest, (candidate.y + tolerance - anchor.y) / run)
            if point.x > candidate.x {
                let slope = (point.y - anchor.y) / (point.x - anchor.x)
                skips = slope >= lowest && slope <= highest
            }
        }
        if !skips {
            kept.append(candidate)
            anchor = candidate
            lowest = -.infinity
            highest = .infinity
        }
        candidate = point
    }
    kept.append(candidate)
    return kept
}

/// A scrolling trace's lines for the data frame last asked about, and whether
/// they are few enough for Core Animation to slide.
///
/// The render server draws a layer's lines again on every display refresh
/// that moves them, and that takes it longer the more points they have: on an
/// M5 about 1.5 µs a point, measured with `CARenderer`. Past the limit the
/// trace goes to a canvas, which draws once per data frame.
private final class PlotScrollingLines {
    struct Key: Equatable {
        let revision: UInt64
        let plotRect: CGRect
        let effectiveAxisMode: VerticalAxisMode
        let leadInSeconds: Double
    }

    private static let layerPointLimit = 600
    /// Lower than the limit, so a trace near it does not flip back and forth.
    private static let layerPointReturn = 450

    private var key: Key?
    private var lines: [[CGPoint]] = []
    private(set) var slidesInLayers = true

    func lines(for key: Key, make: () -> [[CGPoint]]) -> [[CGPoint]] {
        guard key != self.key else { return lines }
        self.key = key
        lines = make()
        let count = lines.reduce(0) { $0 + $1.count }
        slidesInLayers = count <= (slidesInLayers ? Self.layerPointLimit : Self.layerPointReturn)
        return lines
    }
}

/// The points worth checking for the one nearest `x`: a window around where a
/// binary search lands when the points run in x order, else all of them.
func plotCursorCandidateRange(in points: [PlotPoint], near x: Double) -> Range<Int> {
    let radius = 12
    guard points.count > radius * 2 + 1,
          let first = points.first,
          let last = points.last,
          first.x <= last.x else {
        return points.startIndex..<points.endIndex
    }

    var low = points.startIndex
    var high = points.endIndex
    while low < high {
        let mid = low + (high - low) / 2
        if points[mid].x < x {
            low = mid + 1
        } else {
            high = mid
        }
    }

    return max(points.startIndex, low - radius)..<min(points.endIndex, low + radius + 1)
}

/// A cursor read-out: enough digits to tell neighbouring samples apart.
func plotFormatCursorValue(_ value: Double, units: String) -> String {
    let formatted: String
    let absValue = abs(value)
    if NumericDisplayPolicy.usesScientificNotation(value) {
        formatted = String(format: "%.4e", value)
    } else if absValue > 0 && absValue < 0.001 {
        formatted = NumericDisplayPolicy.fixed(
            value,
            fractionDigits: NumericDisplayPolicy.scientificDecimalDistance
        )
    } else {
        formatted = NumericDisplayPolicy.significant(value, maximumDigits: 6)
    }

    guard !units.isEmpty else { return formatted }
    return "\(formatted) \(units)"
}

// MARK: - PlotCursorOverlay
//
// Lightweight cursor renderer. Re-renders on every hover tick (since the
// marks change), but does only a handful of line + ellipse strokes — never
// iterates the trace point arrays. Shared by the stream and capture plots.
/// Marks where a new graph opens when columns are dropped between graphs.
struct NewGraphDropIndicator: View {
    var title = "New Graph"

    var body: some View {
        ZStack {
            Capsule()
                .fill(Color.accentColor)
                .frame(height: 3)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.accentColor))
        }
        .padding(.horizontal, 8)
    }
}

struct PlotCursorMark {
    let color: Color
    let screenPoint: CGPoint
}

struct PlotCursorOverlay: View {
    let screenX: CGFloat
    /// The pointer's y when the cursor is free of the data (Option held):
    /// one neutral rule there replaces the per-trace rules and markers.
    let freeScreenY: CGFloat?
    let marks: [PlotCursorMark]
    let plotRect: CGRect

    var body: some View {
        Canvas { context, _ in
            drawCursor(context: &context)
        }
    }

    private func drawCursor(context: inout GraphicsContext) {
        var vertical = Path()
        vertical.move(to: CGPoint(x: screenX, y: plotRect.minY))
        vertical.addLine(to: CGPoint(x: screenX, y: plotRect.maxY))
        context.stroke(
            vertical,
            with: .color(.secondary.opacity(0.72)),
            style: StrokeStyle(lineWidth: 1, dash: [5, 5])
        )

        if let freeScreenY {
            var horizontal = Path()
            horizontal.move(to: CGPoint(x: plotRect.minX, y: freeScreenY))
            horizontal.addLine(to: CGPoint(x: plotRect.maxX, y: freeScreenY))
            context.stroke(
                horizontal,
                with: .color(.secondary.opacity(0.72)),
                style: StrokeStyle(lineWidth: 1, dash: [5, 5])
            )
            return
        }

        for value in marks {
            var horizontal = Path()
            horizontal.move(to: CGPoint(x: plotRect.minX, y: value.screenPoint.y))
            horizontal.addLine(to: CGPoint(x: plotRect.maxX, y: value.screenPoint.y))
            context.stroke(
                horizontal,
                with: .color(value.color.opacity(0.58)),
                style: StrokeStyle(lineWidth: 1, dash: [5, 5])
            )

            let markerRect = CGRect(
                x: value.screenPoint.x - 4.5,
                y: value.screenPoint.y - 4.5,
                width: 9,
                height: 9
            )
            let marker = Path(ellipseIn: markerRect)
            context.fill(marker, with: .color(value.color))
            context.stroke(marker, with: .color(.white.opacity(0.92)), lineWidth: 2)
        }
    }
}

// Materialized per-frame plan derived from the series + view configuration.
// Trace and cursor rendering derive from one instance of this struct; the
// y-axis ranges inside it may be reused for a short cadence while traces keep
// scrolling against the current x range.
private struct PlotDataPlan {
    let xRange: ClosedRange<Double>
    let sharedYRange: ClosedRange<Double>
    let seriesYRanges: [ColumnKey: ClosedRange<Double>]
    let useLogX: Bool
    let useLogY: Bool
    let hasData: Bool

    /// The same plan with its x range moved to end at `end`.
    func endingAt(_ end: Double) -> PlotDataPlan {
        PlotDataPlan(
            xRange: (end - (xRange.upperBound - xRange.lowerBound))...end,
            sharedYRange: sharedYRange,
            seriesYRanges: seriesYRanges,
            useLogX: useLogX,
            useLogY: useLogY,
            hasData: hasData
        )
    }
}

/// What a live timeseries needs to scroll between data frames.
private struct PlotLiveScroll: Equatable {
    let windowSeconds: Double
    /// The most the drawn window may end before the newest data.
    let maximumLag: Double
    let playout: PlotScrollPlayout

    /// How long before the newest data the drawn window ends at `mediaTime`.
    /// Negative while it ends after it, between a slow stream's samples.
    func lag(at mediaTime: Double) -> Double {
        min(maximumLag, playout.lag(at: mediaTime))
    }

    /// The time at the right edge of the drawn window at `mediaTime`.
    func displayEnd(at mediaTime: Double) -> Double {
        playout.dataEnd - lag(at: mediaTime)
    }
}

/// Clips to a band of x, at any height.
private struct PlotHorizontalClip: Shape {
    let minX: CGFloat
    let maxX: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: minX, y: rect.minY, width: max(0, maxX - minX), height: rect.height))
    }
}

/// Where a live timeseries window ends from one data frame to the next. It
/// ends `lag` seconds before the frame's newest data at `time` and moves on
/// at `rate`, stopping `lead` seconds past that data.
struct PlotScrollPlayout: Equatable {
    /// The newest time in the frame, where its x range ends.
    var dataEnd: Double
    /// How long before `dataEnd` the window ended at `time`. Negative once
    /// the window is past it.
    var lag: Double
    /// The media time (`CACurrentMediaTime`) `lag` was true at.
    var time: Double
    /// Seconds of data the window takes in per second.
    var rate: Double
    /// How far past `dataEnd` the window goes before it stops. Nothing for a
    /// stream that has new data in every frame. A slower stream's window
    /// keeps moving between its samples, so this is long enough to reach the
    /// next one.
    var lead = 0.0

    func lag(at mediaTime: Double) -> Double {
        max(-lead, lag - rate * (mediaTime - time))
    }

    func displayEnd(at mediaTime: Double) -> Double {
        dataEnd - lag(at: mediaTime)
    }
}

/// Paces a live timeseries window so the trace can scroll at the display's
/// rate while data arrives in frames.
///
/// The window runs a little behind the newest data, and each frame extends
/// what lies ahead of it. A frame never moves the window: the window carries
/// on from wherever it had got to, so the trace neither jumps nor backs up.
/// How far behind it runs follows the longest recent wait between frames, so
/// that a frame held up by a busy main thread still lands before the window
/// reaches the end of the data. The window steers toward that distance by
/// running a few percent slow or a little fast, which is too little to see.
///
/// A stream slower than a few samples a second cannot be covered that way
/// without showing each sample late. Its window keeps time between samples
/// instead: it moves on past the newest one, and the next arrives at the
/// right edge. The trace then ends short of that edge until it does.
final class PlotScrollClock {
    /// The most the drawn window may end before the newest data. Frames carry
    /// this much history ahead of the window; it must not exceed
    /// `live_scroll_lead_in_seconds` in the Rust core.
    static func maximumLag(windowSeconds: Double) -> Double {
        min(longestLag, windowSeconds * 0.25)
    }

    private static let longestLag = 0.25
    /// How often the core sends a frame, with new data in it or not.
    private static let frameSeconds = 1.0 / 30.0
    /// A wait this long for new data, or a step this large in the data's
    /// time, starts the window over instead of scrolling across it. A sparse
    /// stream is allowed the waits it has been keeping to.
    private static let restartSeconds = 0.5
    /// Kept in hand beyond the longest recent wait: about a display refresh,
    /// for the time a frame takes to reach the screen.
    private static let slackSeconds = 0.012
    /// How far from real time the window may run to get to its target. It
    /// slows readily, since running out of data freezes the trace, and gains
    /// only slowly, since being further behind than it needs costs nothing.
    private static let slowestRate = 0.95
    private static let fastestRate = 1.01
    /// The same for a sparse stream, whose window has only to meet each
    /// sample as it arrives and can follow a sensor clock that is a little
    /// off either way.
    private static let sparseRates = 0.9...1.1
    /// How long the window takes to make up a difference from its target.
    private static let correctionSeconds = 1.0
    /// The longest usual wait the lag can cover. A wait comes out up to a
    /// frame longer than usual, and a sample up to a frame early or late.
    private static let longestCoveredGap = longestLag - 2 * frameSeconds - slackSeconds
    /// A stream turns sparse when its usual wait is longer than that. One
    /// that has shown three such waits stops being sparse only well below
    /// it, further than waits vary by, so that it does not go back and forth.
    private static let sparseReturn = 0.65
    /// How many of its usual waits a sparse stream's window keeps moving for
    /// after a sample: enough to ride out one that goes missing.
    private static let sparseLeadWaits = 2.5

    private(set) var playout: PlotScrollPlayout?
    private var lastRevision: UInt64?
    /// When the newest data last moved on.
    private var lastAdvance: Double?
    /// The waits between the last three times it did, newest last.
    private var recentGaps: [Double] = []
    private var isSparse = false
    /// Smoothed time between frames with new data.
    private var meanGap = frameSeconds
    /// The longest recent time between them, easing back toward the mean.
    private var peakGap = frameSeconds

    /// The wait the stream is keeping to: the middle of the last three, so
    /// that one stall or one early sample does not pass for it.
    private var usualGap: Double {
        guard !recentGaps.isEmpty else { return Self.frameSeconds }
        return recentGaps.sorted()[(recentGaps.count - 1) / 2]
    }

    /// Takes in the frame `revision`, whose newest data is at `dataEnd` and
    /// which arrived at `mediaTime`, and returns how the window moves from
    /// here. A revision already taken in changes nothing.
    @discardableResult
    func noteFrame(
        revision: UInt64,
        dataEnd: Double,
        at mediaTime: Double,
        maximumLag: Double
    ) -> PlotScrollPlayout? {
        guard revision != lastRevision, dataEnd.isFinite else { return playout }
        lastRevision = revision

        // A frame with nothing newer leaves the window going as it was.
        if let playout, dataEnd == playout.dataEnd { return playout }

        let gap = lastAdvance.map { mediaTime - $0 }
        lastAdvance = mediaTime
        let restingLag = min(maximumLag, Self.frameSeconds + Self.slackSeconds)

        // Start over after a pause, a stall or a jump in the data's time.
        guard let previous = playout, let gap, dataEnd > previous.dataEnd,
              max(gap, dataEnd - previous.dataEnd) < max(Self.restartSeconds, previous.lead) else {
            // The wait may be how often this stream has a sample. If it is
            // not, the next one says so.
            if let gap, let playout, dataEnd > playout.dataEnd {
                recentGaps = [gap]
            } else {
                recentGaps = []
            }
            isSparse = usualGap > Self.longestCoveredGap
            meanGap = Self.frameSeconds
            peakGap = meanGap
            let start = PlotScrollPlayout(
                dataEnd: dataEnd,
                lag: restingLag,
                time: mediaTime,
                rate: 1,
                lead: isSparse ? usualGap * Self.sparseLeadWaits : 0
            )
            playout = start
            return start
        }

        recentGaps = Array((recentGaps + [gap]).suffix(3))
        let usual = usualGap
        let isSettled = isSparse && recentGaps.count == 3
        isSparse = usual > Self.longestCoveredGap * (isSettled ? Self.sparseReturn : 1)

        // The window stays where it is; only what lies ahead of it grows.
        // Past the lead-in the frame carries there is nothing to draw, so a
        // burst larger than that does move it.
        let lag = min(maximumLag, dataEnd - previous.displayEnd(at: mediaTime))
        let rate: Double
        let lead: Double
        if isSparse {
            meanGap = Self.frameSeconds
            peakGap = meanGap
            // Each sample comes in just past the right edge.
            let correction = max(Self.correctionSeconds, usual)
            rate = min(max(1 + (lag - restingLag) / correction, Self.sparseRates.lowerBound), Self.sparseRates.upperBound)
            lead = usual * Self.sparseLeadWaits
        } else {
            meanGap += (gap - meanGap) * 0.1
            peakGap = max(gap, peakGap - (peakGap - meanGap) * 0.01)
            let target = min(maximumLag, peakGap + Self.slackSeconds)
            rate = max(Self.slowestRate, min(Self.fastestRate, 1 + (lag - target) / Self.correctionSeconds))
            lead = 0
        }
        // A window already past the data waits there; it never backs up.
        let next = PlotScrollPlayout(dataEnd: dataEnd, lag: lag, time: mediaTime, rate: rate, lead: max(lead, -lag))
        playout = next
        return next
    }
}

/// A scrolling trace, drawn in shape layers that Core Animation slides.
///
/// A data frame redraws the layers and sets them moving in one transaction,
/// so what is drawn and where it sits cannot come apart. From there the
/// render server carries the motion at the display's own rate, which keeps
/// it even while the main thread is busy with the rest of the window.
private struct PlotScrollingTrace {
    let revision: UInt64
    let canvasSize: CGSize
    let plotRect: CGRect
    let traceColors: [Color]
    let traceColorSignature: String
    /// One run of points per series, with x from the plot's left edge.
    let lines: [[CGPoint]]
    let effectiveAxisMode: VerticalAxisMode
    let scroll: PlotLiveScroll

    @MainActor
    fileprivate func update(_ view: PlotScrollingTraceView, environment: EnvironmentValues) {
        let content = PlotScrollingTraceView.Content(
            revision: revision,
            canvasSize: canvasSize,
            plotRect: plotRect,
            traceColorSignature: traceColorSignature,
            effectiveAxisMode: effectiveAxisMode,
            leadInSeconds: scroll.maximumLag,
            displayScale: environment.displayScale
        )
        view.show(content, scroll: scroll) {
            lines.enumerated().map { index, points in
                PlotScrollingTraceView.Trace(
                    points: points,
                    color: traceColors[index % traceColors.count].resolve(in: environment).cgColor
                )
            }
        }
    }
}

#if os(macOS)
extension PlotScrollingTrace: NSViewRepresentable {
    func makeNSView(context: Context) -> PlotScrollingTraceView {
        PlotScrollingTraceView()
    }

    func updateNSView(_ view: PlotScrollingTraceView, context: Context) {
        update(view, environment: context.environment)
    }
}

private typealias PlotPlatformView = NSView
#else
extension PlotScrollingTrace: UIViewRepresentable {
    func makeUIView(context: Context) -> PlotScrollingTraceView {
        PlotScrollingTraceView()
    }

    func updateUIView(_ view: PlotScrollingTraceView, context: Context) {
        update(view, environment: context.environment)
    }
}

private typealias PlotPlatformView = UIView
#endif

private final class PlotScrollingTraceView: PlotPlatformView {
    /// Everything the drawn paths depend on.
    struct Content: Equatable {
        let revision: UInt64
        let canvasSize: CGSize
        let plotRect: CGRect
        let traceColorSignature: String
        let effectiveAxisMode: VerticalAxisMode
        let leadInSeconds: Double
        let displayScale: CGFloat
    }

    struct Trace {
        let points: [CGPoint]
        let color: CGColor
    }

    private static let motionKey = "scroll"

    /// Cuts the traces off at the plot's left and right edges.
    private let clipLayer = CALayer()
    /// Holds the traces and slides right by the scroll's lag, or left when
    /// the window is past the newest data.
    private let scrollLayer = CALayer()
    private var traceLayers: [CAShapeLayer] = []
    private var content: Content?
    private var scroll: PlotLiveScroll?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        clipLayer.masksToBounds = true
        scrollLayer.anchorPoint = .zero
        clipLayer.addSublayer(scrollLayer)
#if os(macOS)
        wantsLayer = true
        layer?.addSublayer(clipLayer)
#else
        isUserInteractionEnabled = false
        layer.addSublayer(clipLayer)
#endif
    }

#if os(macOS)
    // Top-left origin, as the points are worked out.
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
#endif

    /// Draws `content` if it is not what is already drawn, and sets the
    /// layers moving as `scroll` says. `traces` is only asked for a redraw.
    func show(_ content: Content, scroll: PlotLiveScroll, traces: () -> [Trace]) {
        let redraws = content != self.content
        guard redraws || scroll != self.scroll else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if redraws {
            self.content = content
            draw(traces(), for: content)
        }
        self.scroll = scroll
        startScrolling(scroll, plotWidth: content.plotRect.width)
    }

    private func draw(_ traces: [Trace], for content: Content) {
        clipLayer.frame = CGRect(
            x: content.plotRect.minX,
            y: 0,
            width: content.plotRect.width,
            height: content.canvasSize.height
        )
        scrollLayer.bounds = clipLayer.bounds

        while traceLayers.count > traces.count {
            traceLayers.removeLast().removeFromSuperlayer()
        }
        while traceLayers.count < traces.count {
            let layer = CAShapeLayer()
            layer.anchorPoint = .zero
            layer.fillColor = nil
            layer.lineWidth = plotTraceLineWidth
            scrollLayer.addSublayer(layer)
            traceLayers.append(layer)
        }

        for (layer, trace) in zip(traceLayers, traces) {
            layer.bounds = scrollLayer.bounds
            layer.contentsScale = content.displayScale
            layer.strokeColor = trace.color
            if trace.points.count >= 2 {
                let path = CGMutablePath()
                path.addLines(between: trace.points)
                layer.path = path
            } else {
                layer.path = nil
            }
        }
    }

    /// Puts the layers where the window is now and lets Core Animation run
    /// them on to where the window stops, which is where they rest: at the
    /// newest data, or past it for a stream with waits between its samples.
    private func startScrolling(_ scroll: PlotLiveScroll, plotWidth: CGFloat) {
        let now = CACurrentMediaTime()
        let lag = scroll.lag(at: now)
        let restingLag = -scroll.playout.lead
        let rate = scroll.playout.rate
        let offset = { (lag: Double) in CGFloat(lag / scroll.windowSeconds) * plotWidth }

        scrollLayer.removeAnimation(forKey: Self.motionKey)
        scrollLayer.position = CGPoint(x: offset(restingLag), y: 0)
        guard lag > restingLag, rate > 0, plotWidth > 0 else { return }

        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = offset(lag)
        animation.toValue = offset(restingLag)
        animation.duration = (lag - restingLag) / rate
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        // Timed from when the lag was read, not from when the transaction
        // reaches the render server, which on a busy main thread is later.
        animation.beginTime = scrollLayer.convertTime(now, from: nil)
        scrollLayer.add(animation, forKey: Self.motionKey)
    }
}

private enum PlotAxisRangeUpdateCadence {
    static let timeseriesMinimumInterval = 0.2
}

private struct PlotAxisRangeSnapshot {
    let sharedYRange: ClosedRange<Double>
    let seriesYRanges: [ColumnKey: ClosedRange<Double>]
    let hasData: Bool
}

private struct PlotAxisRangeScanKey: Equatable {
    let mode: PlotMode
    let axisMode: VerticalAxisMode
    let windowSeconds: Double?
    let useLogX: Bool
    let useLogY: Bool
    let seriesIDs: [ColumnKey]
}

private final class PlotAxisRangeScanCache {
    private var key: PlotAxisRangeScanKey?
    private var snapshot: PlotAxisRangeSnapshot?
    private var lastUpdateTime: TimeInterval = -.infinity

    func snapshot(
        for key: PlotAxisRangeScanKey,
        now: TimeInterval,
        minimumInterval: TimeInterval,
        scan: () -> PlotAxisRangeSnapshot
    ) -> PlotAxisRangeSnapshot {
        if let storedKey = self.key,
           storedKey == key,
           let snapshot,
           minimumInterval > 0,
           now - lastUpdateTime < minimumInterval {
            return snapshot
        }

        let next = scan()
        self.key = key
        self.snapshot = next
        lastUpdateTime = now
        return next
    }
}

private struct PlotIndependentAxisDescriptor: Equatable, Identifiable {
    let id: ColumnKey
    let index: Int
    let label: String
    let units: String
    let range: ClosedRange<Double>
}

private struct PlotAxisDescriptor: Equatable {
    let hasData: Bool
    let mode: PlotMode
    let xRange: ClosedRange<Double>
    let yRange: ClosedRange<Double>
    let useLogX: Bool
    let useLogY: Bool
    let xTicks: [Double]
    let yTicks: [Double]
    let xSubticks: [Double]
    let ySubticks: [Double]
    let independentAxes: [PlotIndependentAxisDescriptor]
    let verticalAxisTitle: String
    let showsXAxisLabels: Bool
    let reservesRecordingOffset: Bool
}

private struct PlotPlanKey: Equatable {
    let plotRevision: UInt64
    let mode: PlotMode
    let axisMode: VerticalAxisMode
    let windowSeconds: Double
    let viewportEnd: Double?
    let useLogX: Bool
    let useLogY: Bool
    let seriesCount: Int
}

private final class PlotPlanCache {
    private var key: PlotPlanKey?
    private var plan: PlotDataPlan?

    func lookup(for key: PlotPlanKey) -> PlotDataPlan? {
        guard let stored = self.key, stored == key else { return nil }
        return plan
    }

    func store(key: PlotPlanKey, plan: PlotDataPlan?) {
        self.key = key
        self.plan = plan
    }
}

// Precomputed axis transform: avoids per-point log10 + division in the hot
// trace loop. fraction(value) maps a data value to [0, 1] in screen space.
private struct AxisMapping {
    let lower: Double
    let invSpan: Double
    let useLog: Bool

    init(range: ClosedRange<Double>, useLog: Bool) {
        self.useLog = useLog
        if useLog {
            let lo = log10(max(range.lowerBound, .leastNonzeroMagnitude))
            let hi = log10(max(range.upperBound, .leastNonzeroMagnitude))
            lower = lo
            invSpan = 1 / max(hi - lo, .leastNonzeroMagnitude)
        } else {
            lower = range.lowerBound
            invSpan = 1 / max(range.upperBound - range.lowerBound, .leastNonzeroMagnitude)
        }
    }

    @inline(__always)
    func fraction(_ value: Double) -> Double {
        let v = useLog ? log10(max(value, .leastNonzeroMagnitude)) : value
        return (v - lower) * invSpan
    }
}

private enum PlotAxisKind: Hashable {
    case x
    case y
}

private enum PlotAxisScale: Hashable {
    case linear
    case log
}

private struct SnappedAxisRangeKey: Hashable {
    /// Included so a pane switching between modes does not inherit the other
    /// mode's remembered range — a frequency axis and a time axis share
    /// nothing but their orientation.
    let mode: PlotMode
    let axis: PlotAxisKind
    let seriesID: ColumnKey?
    let scale: PlotAxisScale
}

private final class SnappedAxisRangeMemory {
    private var ranges: [SnappedAxisRangeKey: ClosedRange<Double>] = [:]

    func snappedRange(
        mode: PlotMode,
        axis: PlotAxisKind,
        seriesID: ColumnKey? = nil,
        scale: PlotAxisScale,
        rawLower: Double,
        rawUpper: Double,
        hysteresisFraction: Double
    ) -> ClosedRange<Double> {
        let key = SnappedAxisRangeKey(mode: mode, axis: axis, seriesID: seriesID, scale: scale)
        let ideal = idealRange(scale: scale, rawLower: rawLower, rawUpper: rawUpper)
        let hysteresis = PlotAxisHysteresis.clamped(hysteresisFraction)

        guard let current = ranges[key],
              current.lowerBound.isFinite,
              current.upperBound.isFinite,
              current.lowerBound < current.upperBound else {
            ranges[key] = ideal
            return ideal
        }

        var lower = current.lowerBound
        var upper = current.upperBound

        if ideal.upperBound > current.upperBound {
            upper = ideal.upperBound
        } else if ideal.upperBound < current.upperBound,
                  shouldContractUpper(
                    scale: scale,
                    rawUpper: rawUpper,
                    idealUpper: ideal.upperBound,
                    hysteresisFraction: hysteresis
                  ) {
            upper = ideal.upperBound
        }

        if ideal.lowerBound < current.lowerBound {
            lower = ideal.lowerBound
        } else if ideal.lowerBound > current.lowerBound,
                  shouldContractLower(
                    scale: scale,
                    rawLower: rawLower,
                    idealLower: ideal.lowerBound,
                    hysteresisFraction: hysteresis
                  ) {
            lower = ideal.lowerBound
        }

        guard lower.isFinite, upper.isFinite, lower < upper else {
            ranges[key] = ideal
            return ideal
        }

        let resolved = lower...upper
        ranges[key] = resolved
        return resolved
    }

    private func idealRange(
        scale: PlotAxisScale,
        rawLower: Double,
        rawUpper: Double
    ) -> ClosedRange<Double> {
        let lower = min(rawLower, rawUpper)
        let upper = max(rawLower, rawUpper)

        switch scale {
        case .log:
            let positiveLower = max(lower, .leastNonzeroMagnitude)
            let positiveUpper = max(upper, positiveLower)
            let snappedLower = powerOfTenFloor(positiveLower)
            var snappedUpper = powerOfTenCeiling(positiveUpper)

            if snappedLower >= snappedUpper {
                snappedUpper = powerOfTenCeiling(positiveUpper * 10)
            }
            return snappedLower...snappedUpper

        case .linear:
            return linearlyPaddedRange(lower: lower, upper: upper)
        }
    }

    private func linearlyPaddedRange(lower: Double, upper: Double) -> ClosedRange<Double> {
        let magnitude = max(abs(lower), abs(upper), 1e-12)
        let pad = max((upper - lower) * 0.08, magnitude * 1e-12)

        if lower >= 0 {
            return 0...max(upper + pad, magnitude * 1e-12)
        }
        if upper <= 0 {
            return min(lower - pad, -magnitude * 1e-12)...0
        }

        return (lower - pad)...(upper + pad)
    }

    private func shouldContractUpper(
        scale: PlotAxisScale,
        rawUpper: Double,
        idealUpper: Double,
        hysteresisFraction: Double
    ) -> Bool {
        guard rawUpper.isFinite else { return false }

        switch scale {
        case .log:
            let multiplier = logarithmicHysteresisMultiplier(hysteresisFraction)
            return rawUpper <= idealUpper / multiplier
        case .linear:
            let contractionFactor = linearContractionFactor(hysteresisFraction)
            if idealUpper > 0 {
                return rawUpper <= idealUpper * contractionFactor
            }
            return rawUpper <= idealUpper / contractionFactor
        }
    }

    private func shouldContractLower(
        scale: PlotAxisScale,
        rawLower: Double,
        idealLower: Double,
        hysteresisFraction: Double
    ) -> Bool {
        guard rawLower.isFinite else { return false }

        switch scale {
        case .log:
            let multiplier = logarithmicHysteresisMultiplier(hysteresisFraction)
            return rawLower >= idealLower * multiplier
        case .linear:
            let contractionFactor = linearContractionFactor(hysteresisFraction)
            if idealLower < 0 {
                return rawLower >= idealLower * contractionFactor
            }
            return rawLower >= idealLower
        }
    }

    private func linearContractionFactor(_ hysteresisFraction: Double) -> Double {
        max(0.05, 1 - PlotAxisHysteresis.clamped(hysteresisFraction))
    }

    private func logarithmicHysteresisMultiplier(_ hysteresisFraction: Double) -> Double {
        pow(10, PlotAxisHysteresis.clamped(hysteresisFraction))
    }

    private func powerOfTenFloor(_ value: Double) -> Double {
        pow(10, floor(log10(max(value, .leastNonzeroMagnitude))))
    }

    private func powerOfTenCeiling(_ value: Double) -> Double {
        pow(10, ceil(log10(max(value, .leastNonzeroMagnitude))))
    }
}

private struct LinearAxisRangeKey: Hashable {
    let mode: PlotMode
    let axis: PlotAxisKind
    let seriesID: ColumnKey?
}

private final class LinearAxisRangeMemory {
    private var ranges: [LinearAxisRangeKey: ClosedRange<Double>] = [:]

    func hystereticRange(
        mode: PlotMode,
        axis: PlotAxisKind,
        seriesID: ColumnKey? = nil,
        ideal: ClosedRange<Double>,
        rawLower: Double,
        rawUpper: Double,
        hysteresisFraction: Double
    ) -> ClosedRange<Double> {
        let key = LinearAxisRangeKey(mode: mode, axis: axis, seriesID: seriesID)
        let hysteresis = PlotAxisHysteresis.clamped(hysteresisFraction)

        guard ideal.lowerBound.isFinite,
              ideal.upperBound.isFinite,
              ideal.lowerBound < ideal.upperBound else {
            return ideal
        }

        guard let current = ranges[key],
              current.lowerBound.isFinite,
              current.upperBound.isFinite,
              current.lowerBound < current.upperBound else {
            ranges[key] = ideal
            return ideal
        }

        let span = max(current.upperBound - current.lowerBound, .leastNonzeroMagnitude)
        let margin = max(span * hysteresis, span * 1e-9)
        var lower = current.lowerBound
        var upper = current.upperBound

        if ideal.upperBound > current.upperBound {
            upper = ideal.upperBound
        } else if ideal.upperBound < current.upperBound,
                  rawUpper.isFinite,
                  rawUpper <= current.upperBound - margin {
            upper = ideal.upperBound
        }

        if ideal.lowerBound < current.lowerBound {
            lower = ideal.lowerBound
        } else if ideal.lowerBound > current.lowerBound,
                  rawLower.isFinite,
                  rawLower >= current.lowerBound + margin {
            lower = ideal.lowerBound
        }

        guard lower.isFinite, upper.isFinite, lower < upper else {
            ranges[key] = ideal
            return ideal
        }

        let resolved = lower...upper
        ranges[key] = resolved
        return resolved
    }
}

private struct PlotInteractionEventMonitor: View {
    var isEnabled: Bool
    var plotRect: CGRect
    var windowSeconds: Double
    var onPan: (Double) -> Void
    var onZoom: (Double, Double) -> Void

    var body: some View {
#if os(macOS)
        PlotMacInteractionEventMonitor(
            isEnabled: isEnabled,
            plotRect: plotRect,
            windowSeconds: windowSeconds,
            onPan: onPan,
            onZoom: onZoom
        )
#else
        PlotTouchInteractionView(
            isEnabled: isEnabled,
            plotRect: plotRect,
            windowSeconds: windowSeconds,
            onPan: onPan,
            onZoom: onZoom
        )
#endif
    }
}

#if os(macOS)
private struct PlotMacInteractionEventMonitor: NSViewRepresentable {
    var isEnabled: Bool
    var plotRect: CGRect
    var windowSeconds: Double
    var onPan: (Double) -> Void
    var onZoom: (Double, Double) -> Void

    func makeNSView(context: Context) -> PlotInteractionEventView {
        let view = PlotInteractionEventView()
        view.update(
            isEnabled: isEnabled,
            plotRect: plotRect,
            windowSeconds: windowSeconds,
            onPan: onPan,
            onZoom: onZoom
        )
        return view
    }

    func updateNSView(_ view: PlotInteractionEventView, context: Context) {
        view.update(
            isEnabled: isEnabled,
            plotRect: plotRect,
            windowSeconds: windowSeconds,
            onPan: onPan,
            onZoom: onZoom
        )
    }
}
#else
private struct PlotTouchInteractionView: View {
    var isEnabled: Bool
    var plotRect: CGRect
    var windowSeconds: Double
    var onPan: (Double) -> Void
    var onZoom: (Double, Double) -> Void

    @State private var previousDragTranslation: CGFloat = 0
    @State private var previousMagnification = 1.0

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        guard isEnabled, plotRect.width > 1 else { return }
                        let delta = value.translation.width - previousDragTranslation
                        previousDragTranslation = value.translation.width
                        guard abs(delta) >= 0.1 else { return }
                        onPan(Double(-2 * delta / plotRect.width) * windowSeconds)
                    }
                    .onEnded { _ in
                        previousDragTranslation = 0
                    }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard isEnabled, plotRect.width > 1 else { return }
                        let magnification = max(0.05, value.magnification)
                        let scale = max(0.05, magnification / max(previousMagnification, 0.05))
                        previousMagnification = magnification
                        guard abs(scale - 1) >= 0.001 else { return }
                        onZoom(scale, 0.5)
                    }
                    .onEnded { _ in
                        previousMagnification = 1
                    }
            )
    }
}
#endif

#if os(macOS)
private final class PlotInteractionEventView: NSView {
    private var isInteractionEnabled = false
    private var plotRect: CGRect = .zero
    private var windowSeconds = 10.0
    private var onPan: (Double) -> Void = { _ in }
    private var onZoom: (Double, Double) -> Void = { _, _ in }
    private var eventMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installEventMonitorIfNeeded()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installEventMonitorIfNeeded()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            removeEventMonitor()
        } else {
            installEventMonitorIfNeeded()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(
        isEnabled: Bool,
        plotRect: CGRect,
        windowSeconds: Double,
        onPan: @escaping (Double) -> Void,
        onZoom: @escaping (Double, Double) -> Void
    ) {
        isInteractionEnabled = isEnabled
        self.plotRect = plotRect
        self.windowSeconds = windowSeconds
        self.onPan = onPan
        self.onZoom = onZoom
    }

    private func installEventMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isInteractionEnabled,
              let window,
              event.window === window else {
            return event
        }

        let location = convert(event.locationInWindow, from: nil)
        guard plotRect.contains(location) else {
            return event
        }

        switch event.type {
        case .scrollWheel:
            let horizontalDelta = event.hasPreciseScrollingDeltas
                ? event.scrollingDeltaX
                : event.scrollingDeltaX * 16
            guard abs(horizontalDelta) > abs(event.scrollingDeltaY),
                  abs(horizontalDelta) >= 0.1,
                  plotRect.width > 1 else {
                return event
            }
            onPan(Double(-2 * horizontalDelta / plotRect.width) * windowSeconds)
            return nil
        case .magnify:
            let scale = max(0.05, 1 + event.magnification)
            guard abs(scale - 1) >= 0.001,
                  plotRect.width > 1 else {
                return nil
            }
            let anchor = Double((location.x - plotRect.minX) / plotRect.width)
            onZoom(Double(scale), min(max(anchor, 0), 1))
            return nil
        default:
            return event
        }
    }
}
#endif

struct CursorSelection {
    let screenX: CGFloat
    /// The pointer's y when Option frees the cursor from the data; nil when
    /// each value sits on its nearest sample.
    var freeScreenY: CGFloat? = nil
    let xText: String
    let values: [CursorValue]
}

/// Whether the plot cursor is free of the data. It normally snaps to the
/// sample nearest the pointer; holding Option frees it, so it reads the axes
/// at the pointer itself — for a level between samples or off the trace.
@MainActor
final class PlotCursorModifiers: ObservableObject {
    static let shared = PlotCursorModifiers()

    @Published private(set) var freesCursor = false

    private init() {
#if os(macOS)
        // Catches the key going down or up while the pointer rests on a plot.
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.update(event.modifierFlags)
            return event
        }
#endif
    }

    /// Re-reads the keyboard. A plot calls this as the pointer moves, which
    /// covers a key that changed while another app had the keyboard.
    func refresh() {
#if os(macOS)
        update(NSEvent.modifierFlags)
#endif
    }

#if os(macOS)
    private func update(_ flags: NSEvent.ModifierFlags) {
        let freesCursor = flags.contains(.option)
        if self.freesCursor != freesCursor {
            self.freesCursor = freesCursor
        }
    }
#endif
}

/// The legend's frame: glass over the plot, or opaque white on paper.
struct PlotLegendBox<Content: View>: View {
    let rendersForPrint: Bool
    @ViewBuilder var content: () -> Content

    static var cornerRadius: CGFloat { 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .padding(8)
        .background {
            if rendersForPrint {
                // Glass needs something behind it to blur; on paper it would
                // print as nothing and leave the labels sitting on the traces.
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .fill(Color.white.opacity(0.92))
                    .overlay {
                        RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                            .strokeBorder(Color.secondary.opacity(0.35), lineWidth: 1)
                    }
            } else {
                PlotSidebarMaterialBackground(cornerRadius: Self.cornerRadius)
                    .allowsHitTesting(false)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
    }
}

/// The legend's last row while the cursor is on the plot: where it is in x.
struct PlotLegendCursorRow: View {
    let xText: String
    let accessibilityLabel: String

    var body: some View {
        HStack(spacing: 6) {
            CursorTimeIndicatorIcon()
                .frame(width: 18, height: 18)
            Text(xText)
                .font(.body.monospacedDigit().weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }
}

struct CursorValue: Identifiable {
    let id: ColumnKey
    let label: String
    let color: Color
    let screenPoint: CGPoint
    let yText: String
}

// Signature for change detection on the published cursor selection.
//
// Deliberately excludes screenX and xText — those track pixel-level cursor
// motion and would force parent views to re-render on every hover tick.
// Including only the per-series (id, screenPoint, yText) means the change
// fires when the nearest *data point* changes, not on sub-point sweeps.
// PlotCanvas's local activeCursorSelection still has live screenX/xText
// for the cursor overlay and legend; this only gates outbound notifications.
private struct CursorSelectionSignature: Equatable {
    let values: [CursorValueSignature]

    init(selection: CursorSelection) {
        values = selection.values.map(CursorValueSignature.init)
    }
}

private struct CursorValueSignature: Equatable {
    let id: ColumnKey
    let screenPoint: CGPoint
    let yText: String

    init(value: CursorValue) {
        id = value.id
        screenPoint = value.screenPoint
        yText = value.yText
    }
}

extension PlotTracePalette {
    // Cache one slot keyed on the raw @AppStorage string so per-frame body
    // evaluations don't re-split, re-validate, and rebuild SwiftUI colors
    // when the user hasn't changed the palette.
    private struct PaletteCache {
        var rawValue: String
        var defaults: [String]
        var colors: [Color]
    }
    nonisolated(unsafe) private static var paletteCache: PaletteCache?
    private static let paletteCacheLock = NSLock()

    static func colors(from rawValue: String, defaults: [String] = PlotTracePalette.defaultHexColors) -> [Color] {
        paletteCacheLock.lock()
        defer { paletteCacheLock.unlock() }
        if let cache = paletteCache,
           cache.rawValue == rawValue,
           cache.defaults == defaults {
            return cache.colors
        }
        let resolved = hexColors(from: rawValue, defaults: defaults).map { Color(plotTraceHex: $0) }
        paletteCache = PaletteCache(rawValue: rawValue, defaults: defaults, colors: resolved)
        return resolved
    }

    static func hexString(from color: Color, in environment: EnvironmentValues) -> String {
        let resolved = color.resolve(in: environment)
        let red = Int((Double(resolved.red) * 255).rounded())
        let green = Int((Double(resolved.green) * 255).rounded())
        let blue = Int((Double(resolved.blue) * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

private extension Color {
    init(plotTraceHex hex: String) {
        let normalized = PlotTracePalette.normalizedHex(hex) ?? PlotTracePalette.defaultHexColors[0]
        let value = String(normalized.dropFirst())
        let red = Double(Int(value.prefix(2), radix: 16) ?? 0) / 255
        let green = Double(Int(value.dropFirst(2).prefix(2), radix: 16) ?? 0) / 255
        let blue = Double(Int(value.dropFirst(4).prefix(2), radix: 16) ?? 0) / 255
        self.init(red: red, green: green, blue: blue)
    }
}

struct CursorTimeIndicatorIcon: View {
    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
            let top = CGPoint(x: center.x, y: size.height * 0.18)
            let bottom = CGPoint(x: center.x, y: size.height * 0.82)
            var bar = Path()
            bar.move(to: top)
            bar.addLine(to: bottom)

            context.stroke(
                bar,
                with: .color(.secondary),
                style: StrokeStyle(lineWidth: 1.6, lineCap: .round)
            )
            context.fill(
                Path(ellipseIn: CGRect(
                    x: center.x - 3,
                    y: center.y - 3,
                    width: 6,
                    height: 6
                )),
                with: .color(.secondary)
            )
        }
        .accessibilityHidden(true)
    }
}

private enum PlotProfiler {
    private static let logIntervalNanos: UInt64 = 500_000_000
    private static let slowThresholdMs: Double = 4
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastLogByName: [String: UInt64] = [:]

    static let enabled: Bool = {
        let value = ProcessInfo.processInfo.environment["TWINLEAF_PLOT_PROFILE"]?.lowercased()
        return value == "1"
            || value == "true"
            || value == "yes"
            || UserDefaults.standard.bool(forKey: "PlotProfilingEnabled")
    }()

    static func start() -> UInt64 {
        guard enabled else { return 0 }
        return DispatchTime.now().uptimeNanoseconds
    }

    static func finish(_ name: String, start: UInt64, details: @autoclosure () -> String) {
        guard enabled, start > 0 else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        let elapsedMs = Double(now - start) / 1_000_000

        lock.lock()
        let lastLog = lastLogByName[name] ?? 0
        let shouldLog = elapsedMs >= slowThresholdMs || now - lastLog >= logIntervalNanos
        if shouldLog {
            lastLogByName[name] = now
        }
        lock.unlock()

        guard shouldLog else { return }
        fputs(
            "[Twinleaf] profile \(name): \(String(format: "%.2f", elapsedMs)) ms \(details())\n",
            stderr
        )
    }
}
