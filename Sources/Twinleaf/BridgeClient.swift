// SPDX-License-Identifier: Apache-2.0

import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

/// A signal graph for a document's sessions: a spec that computes new
/// streams from the sensors', which then appear as one more device.
struct SignalGraph: Equatable, Sendable {
    /// The name of the file it was opened from.
    let name: String
    let text: String
}

private protocol BridgeRuntime: AnyObject {
    func setDiscovery(active: Bool, includeAll: Bool)
    func connect(url: String, route: String, logPath: String?, spec: String?)
    func setLogging(enabled: Bool, logPath: String?)
    func openLog(path: String)
    func exportLog(requestId: String, sourcePath: String, outputPath: String, format: ExportFormat)
    func disconnect()
    func connectRemote(label: String, logPath: String?)
    func remoteIngest(_ packets: Data)
    func setPublishing(_ sink: (@Sendable (Data) -> Void)?)
    func setPlayback(position: Double)
    func copyViewData(requestId: String, paneID: Int, viewportEnd: Double?)
    func setPlotPanes(_ panes: [PlotPaneSelection])
    func setDerivedChannels(_ channels: [DerivedChannelSpec])
    func setView(_ view: ViewConfig)
    func callRpc(requestId: String, route: String, name: String, argument: Any?)
    func callRawRpc(requestId: String, route: String, name: String, argumentHex: String?)
    func transferSpec(requestId: String, route: String, text: String?)
    func resetHealthCounters()
    func checkUpgrade()
    func performUpgrade(route: String)
}

#if os(macOS) || TWINLEAF_STATIC_RUST
extension RustRuntime: BridgeRuntime {}
#else
private final class UnavailableBridgeRuntime: BridgeRuntime {
    func setDiscovery(active: Bool, includeAll: Bool) {}
    func connect(url: String, route: String, logPath: String?, spec: String?) {}
    func setLogging(enabled: Bool, logPath: String?) {}
    func openLog(path: String) {}
    func exportLog(requestId: String, sourcePath: String, outputPath: String, format: ExportFormat) {}
    func disconnect() {}
    func connectRemote(label: String, logPath: String?) {}
    func remoteIngest(_ packets: Data) {}
    func setPublishing(_ sink: (@Sendable (Data) -> Void)?) {}
    func setPlayback(position: Double) {}
    func copyViewData(requestId: String, paneID: Int, viewportEnd: Double?) {}
    func setPlotPanes(_ panes: [PlotPaneSelection]) {}
    func setDerivedChannels(_ channels: [DerivedChannelSpec]) {}
    func setView(_ view: ViewConfig) {}
    func callRpc(requestId: String, route: String, name: String, argument: Any?) {}
    func callRawRpc(requestId: String, route: String, name: String, argumentHex: String?) {}
    func transferSpec(requestId: String, route: String, text: String?) {}
    func resetHealthCounters() {}
    func checkUpgrade() {}
    func performUpgrade(route: String) {}
}
#endif

private struct RPCValueUpdate {
    let route: String
    let name: String
    let value: JSONValue
}

private struct StreamDisplayValue {
    var value: Double
    var updatedAt: Date
}

private func logDeviceDiscovery(_ message: String) {
    TwinleafConsole.debug("[Twinleaf][DeviceDiscovery] \(message)")
}

/// The live values shown beside the stream columns in the sidebar.
///
/// They change several times a second. Kept here instead of in
/// `BridgeClient`, a new set redraws the numbers that show them and nothing
/// else.
@MainActor
@Observable
final class StreamValueStore {
    private var values: [ColumnKey: Double] = [:]

    func value(for key: ColumnKey) -> Double? {
        values[key]
    }

    /// Returns whether anything changed.
    @discardableResult
    func replace(with newValues: [ColumnKey: Double]) -> Bool {
        guard newValues != values else { return false }
        values = newValues
        return true
    }
}

/// How much has been logged and how much time it covers. Both change about
/// once a second while logging, and only the status readouts and the size
/// warning show them, so they too are kept out of `BridgeClient`.
@MainActor
@Observable
final class LogProgressStore {
    private(set) var bytes: UInt64 = 0
    private(set) var elapsedSeconds: Double?

    func setBytes(_ bytes: UInt64) {
        if bytes != self.bytes { self.bytes = bytes }
    }

    func setElapsedSeconds(_ seconds: Double?) {
        if seconds != elapsedSeconds { elapsedSeconds = seconds }
    }
}

/// Per-stream timing and the incoming link's traffic, as `tio health` shows
/// them. They arrive twice a second and only the health popover reads them,
/// so they are kept out of `BridgeClient` for the same reason as the values.
@MainActor
@Observable
final class DeviceHealthStore {
    private(set) var streams: [StreamHealthInfo] = []
    /// Rolling averages of the incoming TIO packet traffic across every device.
    private(set) var incomingLinkStats: IncomingLinkStats?

    func update(streams: [StreamHealthInfo], incomingLinkStats: IncomingLinkStats?) {
        if streams != self.streams { self.streams = streams }
        if incomingLinkStats != self.incomingLinkStats { self.incomingLinkStats = incomingLinkStats }
    }
}

/// The frames the graphs draw, one holder per graph.
///
/// Frames arrive about thirty times a second for each graph. A graph's
/// canvas reads its own holder, so a new frame redraws that graph and no
/// other. What the window lays the graphs out by — a graph's mode and the
/// names of its traces — is kept apart in `layouts` and set only when it
/// changes, so the window is not redrawn for frames.
@MainActor
@Observable
final class PlotFrameStore {
    struct FrameState {
        var series: [PlotSeries] = []
        var mode: PlotMode = .timeseries
        var viewportEnd: Double?
        var revision: UInt64 = 0
    }

    /// One graph's latest frame, observed apart from the other graphs'.
    @MainActor
    @Observable
    final class PaneFrame {
        fileprivate(set) var state: FrameState

        fileprivate init(_ state: FrameState) {
            self.state = state
        }
    }

    /// What of a graph's frame its surroundings are laid out by.
    struct PaneLayout: Equatable {
        var mode: PlotMode
        var seriesLabels: [String]
    }

    /// Changes only as graphs come and go; a frame is set on its holder.
    private var paneFrames: [Int: PaneFrame] = [:]
    private var layouts: [Int: PaneLayout] = [:]
    private(set) var latestViewportEnd: Double?

    func apply(
        paneID: Int,
        mode: PlotMode,
        viewportEnd: Double?,
        series: [PlotSeries],
        revision: UInt64
    ) {
        if latestViewportEnd != viewportEnd { latestViewportEnd = viewportEnd }
        let state = FrameState(
            series: series,
            mode: mode,
            viewportEnd: viewportEnd,
            revision: revision
        )
        if let frame = paneFrames[paneID] {
            frame.state = state
        } else {
            paneFrames[paneID] = PaneFrame(state)
        }
        let layout = PaneLayout(mode: mode, seriesLabels: series.map(\.label))
        if layouts[paneID] != layout { layouts[paneID] = layout }
    }

    func removePane(id: Int) {
        guard paneFrames[id] != nil else { return }
        paneFrames[id] = nil
        layouts[id] = nil
    }

    func clear() {
        guard !paneFrames.isEmpty else { return }
        paneFrames.removeAll()
        layouts.removeAll()
    }

    func resetViewportEnd() {
        guard latestViewportEnd != nil else { return }
        latestViewportEnd = nil
    }

    func setViewportEnd(_ viewportEnd: Double?) {
        guard latestViewportEnd != viewportEnd else { return }
        latestViewportEnd = viewportEnd
    }

    func series(for pane: PlotPaneSelection, maxCount: Int) -> [PlotSeries] {
        Array((paneFrames[pane.id]?.state.series ?? []).prefix(maxCount))
    }

    func mode(for pane: PlotPaneSelection) -> PlotMode {
        paneFrames[pane.id]?.state.mode ?? pane.viewConfig.mode
    }

    func viewportEnd(for pane: PlotPaneSelection) -> Double? {
        paneFrames[pane.id]?.state.viewportEnd ?? latestViewportEnd
    }

    func viewportEnd(forPaneID paneID: Int) -> Double? {
        paneFrames[paneID]?.state.viewportEnd ?? latestViewportEnd
    }

    func revision(for pane: PlotPaneSelection) -> UInt64 {
        paneFrames[pane.id]?.state.revision ?? 0
    }

    // What the window reads. None of these follows a graph's frames.

    func layoutMode(for pane: PlotPaneSelection) -> PlotMode {
        layouts[pane.id]?.mode ?? pane.viewConfig.mode
    }

    func seriesLabels(for pane: PlotPaneSelection, maxCount: Int) -> [String] {
        Array((layouts[pane.id]?.seriesLabels ?? []).prefix(maxCount))
    }
}

@MainActor
@Observable
final class BridgeClient {
    static let maxPlotPaneCount = 5
    static let maxPlotLineCount = PlotTracePalette.colorCount

    var availableDevices: [AvailableDevice] = []
    private(set) var rememberedDeviceURLs: [String] = []
    var devices: [DeviceInfo] = [] {
        didSet {
            // `devices` is set again with every live readout; only connecting
            // and disconnecting matter here.
            if devices.isEmpty != oldValue.isEmpty {
                refreshLoggingLiveness()
            }
        }
    }
    /// True while this window has asked the core to record. Whether packets
    /// are actually arriving also depends on being connected.
    private var isLoggingRequested = false
    /// True when at least two connected sensors share a device type. Tracked
    /// apart from `devices`, which is set again with every live readout, so
    /// this changes only when the set of sensors does.
    private(set) var hasUnifiableSensors = false
    private(set) var activeColumns: Set<ColumnKey> = []
    /// Channels computed from a source column rather than received from a
    /// device, keyed by their derived `ColumnKey`. A channel lives here until
    /// the user removes it — not until it leaves the last pane — so that
    /// un-plotting and re-plotting one does not discard its accumulated
    /// history.
    private(set) var derivedChannels: [ColumnKey: DerivedChannelSpec] = [:]
    private(set) var plotPanes: [PlotPaneSelection] = [
        PlotPaneSelection(id: 0, columns: [])
    ]
    let plotFrames = PlotFrameStore()
    var viewConfig = ViewConfig()
    var isPlotPaused = false
    var status = "Idle"
    var statusState = "idle"
    var errors: [String] = []
    /// Devices with a newer published firmware available (from the lazy check).
    private(set) var availableUpgrades: [FirmwareUpgrade] = []
    /// Live progress of an in-flight firmware flash, or nil when none is running.
    private(set) var upgradeProgress: FirmwareUpgradeProgress?
    /// Per-stream timing/rate diagnostics (mirrors `tio health`), refreshed
    /// continuously while connected.
    let health = DeviceHealthStore()
    /// Whether there are any stream diagnostics to show. Kept here because
    /// the toolbar offers the health popover only when there are.
    private(set) var hasStreamHealth = false
    /// The sidebar's live column values, refreshed several times a second.
    let streamValues = StreamValueStore()
    private(set) var logMessages: [LogMessage] = []
    /// Called while live data is arriving, at most twice a second. Not
    /// observed state: a window acts on it without being redrawn for it.
    @ObservationIgnored var onLogActivity: (() -> Void)?
    private(set) var isInspectionMode = false
    private(set) var playbackStart: Double = 0
    private(set) var playbackEnd: Double = 0
    var playbackPosition: Double = 0
    /// The log's size and the time it covers, refreshed about once a second.
    let logProgress = LogProgressStore()
    private(set) var logStartSeconds: Double?
    private(set) var logTimeReferenceStartSeconds: Double?
    private(set) var livePlotStartSeconds: Double?
    private var logPackets: UInt64 = 0
    @ObservationIgnored private var logSerializeErrors: UInt64 = 0
    private(set) var rpcCacheNeedsReload = false
    private(set) var rpcValueChangeToken: UInt64 = 0
    private(set) var rpcReplyChangeToken: UInt64 = 0
    private(set) var deviceDiscoverySummary = ""
    private(set) var connectionProgress = ConnectionProgress()
    /// The signal graph this document's sessions run, if any.
    private(set) var signalGraph: SignalGraph?
    /// The signal graph text last written in the editor, running or not.
    /// The editor begins from it when no graph is running, so that a text
    /// outlives the editor's window and a graph that was removed. Not
    /// observed: only the editor reads it, and only as it opens.
    @ObservationIgnored var signalGraphDraft: String?
    /// When the connection that is to start the signal graph began.
    private var signalGraphConnectedAt: Date?
    /// Something to tell the user about the signal graph, once.
    private(set) var signalGraphNotice: String?
    /// The device and log file of the session in progress, kept so that it
    /// can be started over with a signal graph or without one.
    private var sessionDevice: AvailableDevice?
    private var sessionLogURL: URL?
    private var rpcValueRevisions: [String: UInt64] = [:]
    private var rpcReplyRevisions: [String: UInt64] = [:]

    private var runtime: (any BridgeRuntime)?
    /// Bridges that hold a runtime. The app's proxy stops with the last runtime.
    private static var liveRuntimeCount = 0
    private var discoveredDevices: [AvailableDevice] = []
    #if os(iOS)
    private var mdnsDevices: [AvailableDevice] = []
    @ObservationIgnored private lazy var bonjourBrowser: BonjourDeviceBrowser = {
        let browser = BonjourDeviceBrowser()
        browser.onChange = { [weak self] devices in
            guard let self else { return }
            self.mdnsDevices = devices
            self.refreshAvailableDevices()
        }
        return browser
    }()
    #endif
    @ObservationIgnored private var pendingPlotSnapshots: [Int: PlotSnapshot] = [:]
    /// Frames waiting out the redraw limit `PlotRefreshGovernor` sets.
    @ObservationIgnored private var heldPlotSnapshots: [Int: PlotSnapshot] = [:]
    @ObservationIgnored private var lastLivePlotApplyAt: [Int: TimeInterval] = [:]
    @ObservationIgnored private var heldPlotFlushTask: Task<Void, Never>?
    @ObservationIgnored private var lastLogRevisionMark = Date.distantPast
    @ObservationIgnored private var nextPlotPaneID = 1
    @ObservationIgnored private var nextPlotRevision: UInt64 = 1
    @ObservationIgnored private var latestWriteRequestIDByRPCID: [String: String] = [:]
    @ObservationIgnored private var writeRPCIDByRequestID: [String: String] = [:]
    /// Requests handed to the runtime whose `rpcResult` has not come back.
    private var pendingRPCRequestIDs: Set<String> = []
    @ObservationIgnored private var lastRPCReadbackAtByRPCID: [String: Date] = [:]
    @ObservationIgnored private var pendingRPCReadbackWorkItems: [String: DispatchWorkItem] = [:]
    @ObservationIgnored private var pendingRPCReadbackGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var nextRPCReadbackGeneration: UInt64 = 1
    @ObservationIgnored private var pendingRPCPreviewValues: [String: RPCValueUpdate] = [:]
    @ObservationIgnored private var isRPCPreviewFlushScheduled = false
    @ObservationIgnored private var streamDisplayValues: [ColumnKey: StreamDisplayValue] = [:]
    @ObservationIgnored private var lastStreamDisplayPublishAt = Date.distantPast
    @ObservationIgnored private var pendingStreamDisplayFlush: DispatchWorkItem?
    @ObservationIgnored private var nextConnectionAttemptID: UInt64 = 1
    private var connectionRPCReadbackRequestIDs: Set<String> = []
    private var reloadRPCRequestIDs: Set<String> = []
    /// Sessions other Macs share on the local network, as picker rows, and
    /// the Labcast peer behind each row's URL.
    private var sharedSessionDevices: [AvailableDevice] = []
    @ObservationIgnored private var sharedSessionPeers: [String: LabcastPeer] = [:]
    @ObservationIgnored private var sharedSessionBrowseTask: Task<Void, Never>?
    /// The shared session this window is viewing, if its source is one.
    private var remoteSource: RemoteSessionSource?
    @ObservationIgnored private var remoteSessionTask: Task<Void, Never>?
    #if os(macOS)
    /// Shares this window's live device session while sharing is switched on.
    @ObservationIgnored private var sessionPublisher: SharedSessionPublisher?
    private var isDeviceSession = false
    @ObservationIgnored private var lastPublishedSessionInfo: SharedSessionInfo?
    @ObservationIgnored private var sharingSettingsTask: Task<Void, Never>?
    #endif
    /// Raw RPC calls awaiting their `rawRpcResult`, keyed by request id.
    @ObservationIgnored private var pendingRawRpcContinuations: [String: CheckedContinuation<Data, Error>] = [:]
    /// Writes whose issuing control wants the device's answer (the settings
    /// fields' success/failure flash), keyed by request id.
    @ObservationIgnored private var rpcWriteOutcomeHandlers: [String: (RPCWriteOutcome) -> Void] = [:]
    /// The RPC terminal's transcript, history, and target. Owned here rather
    /// than by the pane so they survive the pane being hidden and shown.
    @ObservationIgnored lazy var terminal = RpcTerminal(bridge: self)
    private let decoder = JSONDecoder()
    private static let rememberedURLsDefaultsKey = "rememberedDeviceURLs"
    private static let rpcReadbackInterval: TimeInterval = 2
    /// Safety net only: a device answers a write — or refuses it — long before
    /// this fires.
    private static let rpcWriteOutcomeTimeout: TimeInterval = 10
    private static let streamDisplayUpdateInterval: TimeInterval = 0.2
    private static let streamDisplayEMATimeConstant: TimeInterval = 0.4

    /// Stable identifier used by the iPad popout-window registry so that a
    /// separate `WindowGroup` scene can find its parent document's bridge.
    nonisolated let sessionID = UUID()
    /// Whether `activate()` has run.
    @ObservationIgnored private var isActivated = false

    init() {
        let defaultWindowSeconds = Self.loadDefaultWindowSeconds()
        viewConfig.windowSeconds = defaultWindowSeconds
        plotPanes = [PlotPaneSelection(id: 0, viewConfig: viewConfig, columns: [])]
        rememberedDeviceURLs = Self.loadRememberedDeviceURLs()
        refreshAvailableDevices()
        logDeviceDiscovery("BridgeClient initialized rememberedURLs=\(rememberedDeviceURLs.count) available=\(availableDevices.count) sessionID=\(sessionID)")
    }

    /// Makes the bridge known outside itself: to the pop-out registry and
    /// to the Sharing settings. Not done in `init`, which must stay free of
    /// side effects: a window holds its bridge in `@State`, whose initial
    /// value is made again each time the window's view is, and all but the
    /// first are thrown away.
    private func activate() {
        guard !isActivated else { return }
        isActivated = true
        BridgeSessionRegistry.shared.register(self)
        #if os(macOS)
        // Sharing follows its switch in Settings while a session is live.
        sharingSettingsTask = Task { [weak self] in
            let changes = NotificationCenter.default
                .notifications(named: UserDefaults.didChangeNotification)
                .map { _ in }
            for await _ in changes {
                self?.updatePublishing()
            }
        }
        #endif
    }

    // Isolated, so that it ends on the main actor whichever thread lets go
    // of the bridge last.
    isolated deinit {
        sharedSessionBrowseTask?.cancel()
        remoteSessionTask?.cancel()
        #if os(macOS)
        sharingSettingsTask?.cancel()
        sessionPublisher?.stop()
        #endif
        if runtime != nil {
            Self.liveRuntimeCount -= 1
        }
        guard isActivated else { return }
        BridgeSessionRegistry.shared.unregister(sessionID: sessionID)
        LoggingSessionMonitor.shared.setLogging(false, sessionID: sessionID, deviceName: "")
    }

    /// Tells the app-wide monitor whether this window is recording, so the
    /// system is kept from napping or sleeping through a log.
    private func refreshLoggingLiveness() {
        let names = devices.map(\.meta.name).filter { !$0.isEmpty }
        let deviceName: String
        switch names.count {
        case 0: deviceName = ""
        case 1: deviceName = names[0]
        default: deviceName = "\(names[0]) + \(names.count - 1) more"
        }
        LoggingSessionMonitor.shared.setLogging(
            isLoggingRequested && !isInspectionMode && !devices.isEmpty,
            sessionID: sessionID,
            deviceName: deviceName
        )
    }

    var latestLogMessage: LogMessage? {
        logMessages.last
    }

    func startIfNeeded() {
        activate()
        guard runtime == nil else {
            logDeviceDiscovery("startIfNeeded reused existing runtime")
            return
        }
        logDeviceDiscovery("startIfNeeded creating Rust runtime")
        statusState = "starting"
        status = "Starting Twinleaf runtime"
#if os(macOS) || TWINLEAF_STATIC_RUST
        do {
            runtime = try RustRuntime(owner: self)
            Self.liveRuntimeCount += 1
            logDeviceDiscovery("Rust runtime created")
        } catch {
            logDeviceDiscovery("Rust runtime failed: \(error.localizedDescription)")
            appendError("Failed to load Twinleaf Rust core: \(error.localizedDescription)")
            status = error.localizedDescription
            statusState = "error"
        }
#else
        runtime = UnavailableBridgeRuntime()
        Self.liveRuntimeCount += 1
        let message = "Twinleaf runtime is not available on iPad yet"
        appendError(message)
        status = message
        statusState = "error"
#endif
    }

    /// Start or stop live device discovery. While active, the Rust core
    /// pushes a fresh deviceList whenever the set of reachable devices
    /// changes, so the picker needs no polling. Starting again restarts the
    /// browse with a clean slate (and applies a new includeAll).
    func setDiscovery(active: Bool, includeAllSerial: Bool? = nil) {
        // Stopping needs no runtime, and must not start one for a window
        // that has shut down.
        if active {
            startIfNeeded()
        }
        #if os(iOS)
        // Browse the local network natively on iOS (the Rust core's raw-socket
        // mDNS is macOS-only), on the same lifetime as the Rust discovery.
        // Like the Rust side, starting again browses from a clean slate.
        bonjourBrowser.stop()
        if active {
            mdnsDevices = []
            bonjourBrowser.start()
        }
        #endif
        setSharedSessionBrowsing(active: active)
        if active {
            refreshAvailableDevices()
        }
        let includeAll = includeAllSerial ?? Self.loadShowAllSerialPorts()
        logDeviceDiscovery("setDiscovery active=\(active) includeAll=\(includeAll)")
        runtime?.setDiscovery(active: active, includeAll: includeAll)
    }

    func debugDevicePicker(_ message: String) {
        logDeviceDiscovery("DevicePicker \(message)")
    }

    /// Chooses the signal graph this document's sessions run, or none. A
    /// session in progress starts over, so that the sensors are mounted with
    /// the graph's outputs beside them, unless that would restart a recording.
    func setSignalGraph(_ graph: SignalGraph?) {
        guard graph != signalGraph else { return }
        signalGraph = graph
        guard let device = sessionDevice, !isInspectionMode else { return }
        guard device.kind != TwinleafLabcast.deviceKind else {
            signalGraphNotice = "A shared session is computed where it is hosted, so a signal graph does not apply to it."
            return
        }
        if logPackets > 0 {
            signalGraphNotice = graph == nil
                ? "The signal graph will stop at the next connection. Reconnecting now would restart this recording."
                : "The signal graph will run from the next connection. Reconnecting now would restart this recording."
            return
        }
        connect(to: device, logURL: sessionLogURL)
    }

    /// Why a signal graph that has been asked for is not running yet.
    enum SignalGraphWait: Equatable {
        /// No sensor is connected. It starts with the next one.
        case sensor
        /// A recording is under way, which starting the graph would restart.
        case recording
        /// The session is on its way back with the graph beside the sensors.
        case starting
    }

    var signalGraphWait: SignalGraphWait? {
        guard signalGraph != nil, signalGraphRoute == nil, !isInspectionMode else { return nil }
        guard let device = sessionDevice, device.kind != TwinleafLabcast.deviceKind else {
            return .sensor
        }
        return logPackets > 0 ? .recording : .starting
    }

    /// How long a graph may take to come up before the next text written
    /// asks for it again.
    private static let signalGraphStartPatience: TimeInterval = 5

    /// Gives the session the text its editor now holds, while no graph is
    /// running. The first such text asks for a graph as `setSignalGraph`
    /// does. Those after it only keep the graph asked for in step, so that
    /// typing neither reconnects the session at every pause nor repeats a
    /// notice. A graph that has not come up some seconds after its
    /// connection began is asked for again.
    func offerSignalGraph(text: String) {
        guard let graph = signalGraph else {
            setSignalGraph(SignalGraph(name: "Signal Graph", text: text))
            return
        }
        guard graph.text != text else { return }
        let next = SignalGraph(name: graph.name, text: text)
        let began = signalGraphConnectedAt.map { Date().timeIntervalSince($0) }
        if signalGraphWait == .starting, (began ?? .infinity) > Self.signalGraphStartPatience {
            setSignalGraph(next)
        } else {
            signalGraph = next
        }
    }

    /// Takes back a graph that was asked for and never came up, so that it
    /// does not start at the next connection. Nothing is running to stop,
    /// so there is no reconnecting and nothing to tell the user.
    func forgetSignalGraph() {
        signalGraph = nil
    }

    func reportSignalGraphProblem(_ message: String) {
        signalGraphNotice = message
    }

    func clearSignalGraphNotice() {
        signalGraphNotice = nil
    }

    func connect(to device: AvailableDevice, logURL: URL?) {
        startIfNeeded()
        sessionDevice = device
        sessionLogURL = logURL
        signalGraphConnectedAt = signalGraph == nil ? nil : Date()
        logDeviceDiscovery("connect selected url=\(device.url) kind=\(device.kind) label=\(device.label)")
        let attemptID = nextConnectionAttemptID
        nextConnectionAttemptID &+= 1
        connectionRPCReadbackRequestIDs.removeAll()
        failPendingRawRpcs()
        failPendingWriteOutcomes()
        pendingRPCRequestIDs.removeAll()
        connectionProgress = .started(attemptID: attemptID, device: device)
        availableUpgrades = []
        upgradeProgress = nil
        setStreamHealth([], incomingLinkStats: nil)
        isInspectionMode = false
        rpcCacheNeedsReload = false
        clearLogMessages()
        clearRPCReadbackState()
        clearStreamDisplayValues()
        plotFrames.resetViewportEnd()
        updateLogFileSize(at: logURL)
        resetLogTiming()
        resetLivePlotTiming()
        logPackets = 0
        logSerializeErrors = 0
        resetPlotPanes()
        clearPlotOutput()
        isPlotPaused = false
        guard runtime != nil else {
            markConnectionFailed(status.isEmpty ? "Twinleaf runtime is unavailable" : status)
            return
        }
        stopRemoteSession()
        stopPublishing()
        if device.kind == TwinleafLabcast.deviceKind {
            startRemoteSession(device, logPath: logURL?.path)
        } else {
            runtime?.connect(url: device.url, route: "/", logPath: logURL?.path, spec: signalGraph?.text)
            #if os(macOS)
            isDeviceSession = true
            #endif
        }
        sendPlotPanes()
    }

    func openLogFile(at url: URL) {
        startIfNeeded()
        isInspectionMode = true
        isPlotPaused = true
        rpcCacheNeedsReload = false
        setStreamHealth([], incomingLinkStats: nil)
        clearLogMessages()
        clearRPCReadbackState()
        clearStreamDisplayValues()
        updateLogFileSize(at: url)
        resetLogTiming()
        resetLivePlotTiming()
        logPackets = 0
        logSerializeErrors = 0
        resetPlotPanes()
        devices.removeAll()
        updateHasUnifiableSensors()
        clearPlotOutput()
        playbackStart = 0
        playbackEnd = 0
        playbackPosition = 0
        plotFrames.resetViewportEnd()
        statusState = "loading"
        status = "Loading \(url.lastPathComponent)"
        stopRemoteSession()
        stopPublishing()
        runtime?.openLog(path: url.path)
        sendPlotPanes()
    }

    func disconnect() {
        sessionDevice = nil
        sessionLogURL = nil
        stopRemoteSession()
        stopPublishing()
        runtime?.disconnect()
        isInspectionMode = false
        rpcCacheNeedsReload = false
        clearRPCReadbackState()
        clearStreamDisplayValues()
        connectionRPCReadbackRequestIDs.removeAll()
        failPendingRawRpcs()
        failPendingWriteOutcomes()
        pendingRPCRequestIDs.removeAll()
        connectionProgress = ConnectionProgress()
        plotFrames.resetViewportEnd()
        resetLogTiming()
        resetLivePlotTiming()
        resetPlotPanes()
        clearPlotOutput()
        isPlotPaused = false
        availableUpgrades = []
        upgradeProgress = nil
        setStreamHealth([], incomingLinkStats: nil)
    }

    /// Ends the session and lets go of the runtime, for a window that is
    /// closing. The last runtime to go stops the app's proxy. Not left to
    /// `deinit`, which anything still holding the bridge would put off.
    func shutdown() {
        setDiscovery(active: false)
        disconnect()
        guard runtime != nil else { return }
        runtime = nil
        Self.liveRuntimeCount -= 1
    }

    /// Whether letting go of this bridge's runtime stops the app's proxy:
    /// no other bridge holds one.
    var holdsLastRuntime: Bool {
        runtime != nil && Self.liveRuntimeCount == 1
    }

    /// Re-run the lazy firmware-availability check for the active session.
    /// Zero the dropped-sample counters in the Connection Health popover.
    func resetHealthCounters() {
        runtime?.resetHealthCounters()
    }

    func checkUpgrade() {
        runtime?.checkUpgrade()
    }

    /// Dismiss a finished (complete/error) upgrade progress display.
    func clearUpgradeProgress() {
        upgradeProgress = nil
    }

    /// Begin flashing the latest published firmware to the device at `route`.
    func performUpgrade(route: String) {
        guard !isInspectionMode else { return }
        upgradeProgress = FirmwareUpgradeProgress(
            route: route,
            phase: .starting,
            message: "Preparing upgrade…",
            fraction: nil
        )
        runtime?.performUpgrade(route: route)
    }

    func cancelConnection() {
        guard connectionProgress.canCancel else { return }
        stopRemoteSession()
        stopPublishing()
        runtime?.disconnect()
        clearRPCReadbackState()
        clearStreamDisplayValues()
        connectionRPCReadbackRequestIDs.removeAll()
        failPendingRawRpcs()
        failPendingWriteOutcomes()
        pendingRPCRequestIDs.removeAll()
        resetLivePlotTiming()
        updateConnectionProgress { progress in
            progress.phase = .cancelled
            progress.message = "Connection canceled"
        }
        statusState = "disconnected"
        status = "Connection canceled"
    }

    func setLogging(enabled: Bool, logURL: URL?) {
        startIfNeeded()
        isLoggingRequested = enabled && logURL != nil
        refreshLoggingLiveness()
        guard enabled, let logURL else {
            runtime?.setLogging(enabled: false, logPath: nil)
            logProgress.setBytes(0)
            logPackets = 0
            logSerializeErrors = 0
            resetLogTiming()
            return
        }

        updateLogFileSize(at: logURL)
        resetLogTiming()
        logPackets = 0
        logSerializeErrors = 0
        runtime?.setLogging(enabled: true, logPath: logURL.path)
    }

    func setColumn(_ key: ColumnKey, enabled: Bool) {
        guard let paneID = plotPanes.first?.id else {
            if enabled {
                addPlotPane(columns: [key])
            }
            return
        }
        setColumn(key, in: paneID, enabled: enabled)
    }

    func setColumn(_ key: ColumnKey, in paneID: Int, enabled: Bool) {
        setColumns([key], in: paneID, enabled: enabled)
    }

    func setColumns(_ keys: [ColumnKey], enabled: Bool) {
        guard let paneID = plotPanes.first?.id else {
            if enabled {
                addPlotPane(columns: keys)
            }
            return
        }
        setColumns(keys, in: paneID, enabled: enabled)
    }

    func setColumns(_ keys: [ColumnKey], in paneID: Int, enabled: Bool) {
        guard let index = plotPanes.firstIndex(where: { $0.id == paneID }) else { return }
        if enabled {
            plotPanes[index].columns = columnsByAdding(keys, to: plotPanes[index].columns)
        } else {
            plotPanes[index].columns.subtract(normalizedPlotKeys(keys))
        }
        updateRuntimePlotPanes()
    }

    /// A click on a stream or column in the sidebar: give it a graph of its
    /// own, or close that graph if it already has one. An empty graph is
    /// filled rather than left above a new one, and the only graph is emptied
    /// rather than closed. `mode` and `logY` set up the graph the columns go
    /// into.
    func togglePlotPane(for keys: [ColumnKey], mode: PlotMode? = nil, logY: Bool? = nil) {
        let columns = limitedColumnSet(from: keys)
        guard !columns.isEmpty else { return }

        if let own = plotPanes.last(where: { $0.columns == columns }) {
            if plotPanes.count > 1 {
                removePlotPane(id: own.id)
            } else {
                setColumns(keys, in: own.id, enabled: false)
            }
        } else if let empty = plotPanes.last(where: { $0.columns.isEmpty }) {
            if let mode { setViewMode(mode, for: empty.id) }
            if let logY { setLogY(logY, for: empty.id) }
            setColumns(keys, in: empty.id, enabled: true)
        } else {
            addPlotPane(columns: keys, mode: mode, logY: logY)
        }
    }

    /// A Command- or Option-click on a stream or column in the sidebar: add
    /// it to the lowest graph, or take it back out.
    func toggleColumnsInLowestPlot(_ keys: [ColumnKey]) {
        guard !keys.isEmpty else {
            return
        }
        guard let paneID = plotPanes.last?.id else {
            addPlotPane(columns: keys)
            return
        }
        setColumns(keys, in: paneID, enabled: !areColumns(keys, selectedIn: paneID))
    }

    func areColumnsSelectedInLowestPlot(_ keys: [ColumnKey]) -> Bool {
        guard !keys.isEmpty,
              let paneID = plotPanes.last?.id else {
            return false
        }
        return areColumns(keys, selectedIn: paneID)
    }

    func dropPlotColumns(_ payload: PlotColumnDragPayload, into targetPaneID: Int) {
        let keys = normalizedPlotKeys(payload.keys)
        guard !keys.isEmpty,
              let targetIndex = plotPanes.firstIndex(where: { $0.id == targetPaneID }) else {
            return
        }

        let updatedTargetColumns = columnsByAdding(keys, to: plotPanes[targetIndex].columns)
        let acceptedKeys = Set(keys).intersection(updatedTargetColumns)
        plotPanes[targetIndex].columns = updatedTargetColumns
        if let sourcePaneID = payload.sourcePaneID,
           sourcePaneID != targetPaneID,
           let sourceIndex = plotPanes.firstIndex(where: { $0.id == sourcePaneID }) {
            plotPanes[sourceIndex].columns.subtract(acceptedKeys)
        }
        updateRuntimePlotPanes()
    }

    /// Open a new graph for dropped columns directly above or below an
    /// existing one. Columns dragged out of another graph's legend move: they
    /// keep that graph's view settings, and a graph left empty by the move
    /// closes.
    @discardableResult
    func insertPlotPane(
        _ payload: PlotColumnDragPayload,
        adjacentTo neighborPaneID: Int,
        above: Bool
    ) -> Int? {
        let keys = normalizedPlotKeys(payload.keys)
        guard !keys.isEmpty, canAddPlotPane,
              plotPanes.contains(where: { $0.id == neighborPaneID }) else {
            return nil
        }
        let columns = limitedColumnSet(from: keys)
        var paneViewConfig = viewConfig
        var emptiedSourcePaneID: Int?
        if let sourcePaneID = payload.sourcePaneID,
           let sourceIndex = plotPanes.firstIndex(where: { $0.id == sourcePaneID }) {
            let remaining = plotPanes[sourceIndex].columns.subtracting(columns)
            if remaining.isEmpty, sourcePaneID == neighborPaneID {
                // Moving a graph's only traces next to itself changes nothing.
                return nil
            }
            paneViewConfig = plotPanes[sourceIndex].viewConfig
            plotPanes[sourceIndex].columns = remaining
            if remaining.isEmpty {
                emptiedSourcePaneID = sourcePaneID
            }
        }

        let id = nextPlotPaneID
        nextPlotPaneID += 1
        let neighborIndex = plotPanes.firstIndex(where: { $0.id == neighborPaneID }) ?? plotPanes.count - 1
        plotPanes.insert(
            PlotPaneSelection(id: id, viewConfig: paneViewConfig, columns: columns),
            at: above ? neighborIndex : neighborIndex + 1
        )
        if let emptiedSourcePaneID {
            removePlotPane(id: emptiedSourcePaneID)
        } else {
            updateRuntimePlotPanes()
        }
        return id
    }

    @discardableResult
    func addPlotPane() -> Int? {
        guard plotPanes.count < Self.maxPlotPaneCount else { return nil }
        let id = nextPlotPaneID
        plotPanes.append(PlotPaneSelection(id: id, viewConfig: viewConfig, columns: []))
        nextPlotPaneID += 1
        sendPlotPanes()
        return id
    }

    @discardableResult
    func addPlotPane(
        columns keys: [ColumnKey],
        mode: PlotMode? = nil,
        logY: Bool? = nil
    ) -> Int? {
        guard !keys.isEmpty,
              plotPanes.count < Self.maxPlotPaneCount else {
            return nil
        }
        let id = nextPlotPaneID
        var paneViewConfig = viewConfig
        if let mode {
            paneViewConfig.mode = mode
        }
        if let logY {
            paneViewConfig.logY = logY
        }
        plotPanes.append(PlotPaneSelection(
            id: id,
            viewConfig: paneViewConfig,
            columns: limitedColumnSet(from: keys)
        ))
        nextPlotPaneID += 1
        updateRuntimePlotPanes()
        return id
    }

    /// Create the noise-floor channels for `keys` and open a pane showing
    /// them. Log Y by default: a noise floor drifting across decades is
    /// unreadable on a linear axis.
    @discardableResult
    func addNoiseFloorPlotPane(
        for keys: [ColumnKey],
        windowSeconds: Double = DerivedChannelDefaults.windowSeconds,
        cadenceSeconds: Double = DerivedChannelDefaults.cadenceSeconds
    ) -> Int? {
        let derivedKeys = addDerivedChannels(
            .noiseFloor,
            for: keys,
            windowSeconds: windowSeconds,
            cadenceSeconds: cadenceSeconds
        )
        return addPlotPane(columns: derivedKeys, mode: .timeseries, logY: true)
    }

    var canAddPlotPane: Bool {
        plotPanes.count < Self.maxPlotPaneCount
    }

    // MARK: - Derived channels

    /// Create derived channels for `keys` if they do not exist yet, and return
    /// every derived key for those sources — existing ones included, so
    /// repeating the action re-plots rather than duplicating.
    @discardableResult
    func addDerivedChannels(
        _ derivation: Derivation,
        for keys: [ColumnKey],
        windowSeconds: Double = DerivedChannelDefaults.windowSeconds,
        cadenceSeconds: Double = DerivedChannelDefaults.cadenceSeconds
    ) -> [ColumnKey] {
        // Deriving from a derived channel is not meaningful for a noise floor
        // and there is no second-order estimator behind it, so sources are
        // always raw columns.
        let sources = Array(Set(keys.filter { !$0.isDerived })).sorted()
        guard !sources.isEmpty else { return [] }

        var didChange = false
        var derivedKeys: [ColumnKey] = []
        for source in sources {
            let key = source.derived(derivation)
            derivedKeys.append(key)
            guard derivedChannels[key] == nil else { continue }
            derivedChannels[key] = DerivedChannelSpec(
                key: key,
                windowSeconds: DerivedChannelDefaults.clampedWindow(windowSeconds),
                cadenceSeconds: DerivedChannelDefaults.clampedCadence(cadenceSeconds),
                detrend: viewConfig.detrend
            )
            didChange = true
        }

        if didChange {
            sendDerivedChannels()
        }
        return derivedKeys
    }

    func removeDerivedChannels(_ keys: [ColumnKey]) {
        let removable = keys.filter { derivedChannels[$0] != nil }
        guard !removable.isEmpty else { return }

        for key in removable {
            derivedChannels[key] = nil
            streamDisplayValues[key] = nil
        }
        for index in plotPanes.indices {
            plotPanes[index].columns.subtract(removable)
        }
        sendDerivedChannels()
        updateRuntimePlotPanes()
    }

    func derivedChannel(for key: ColumnKey) -> DerivedChannelSpec? {
        derivedChannels[key]
    }

    /// Derived channels sourced from `key`, in a stable order.
    func derivedChannels(from key: ColumnKey) -> [DerivedChannelSpec] {
        derivedChannels.values
            .filter { $0.source == key }
            .sorted { $0.key < $1.key }
    }

    func setDerivedWindowSeconds(_ seconds: Double, for key: ColumnKey) {
        updateDerivedChannel(key) {
            $0.windowSeconds = DerivedChannelDefaults.clampedWindow(seconds)
        }
    }

    func setDerivedCadenceSeconds(_ seconds: Double, for key: ColumnKey) {
        updateDerivedChannel(key) {
            $0.cadenceSeconds = DerivedChannelDefaults.clampedCadence(seconds)
        }
    }

    /// Retuning discards the channel's history on the runtime side: estimates
    /// taken over different windows are not the same measurement and must not
    /// share a trace. The plot simply warms up again.
    private func updateDerivedChannel(_ key: ColumnKey, _ update: (inout DerivedChannelSpec) -> Void) {
        guard var spec = derivedChannels[key] else { return }
        let previous = spec
        update(&spec)
        guard spec != previous else { return }
        derivedChannels[key] = spec
        streamDisplayValues[key] = nil
        sendDerivedChannels()
    }

    /// The label and units a derived channel presents, resolved from its
    /// source column's metadata.
    func derivedMetadata(for key: ColumnKey) -> (label: String, units: String)? {
        guard let derivation = key.derivation else { return nil }
        let source = plotMetadata(for: key.source)
        return (
            derivation.label(fromSource: source.label),
            derivation.units(fromSource: source.units)
        )
    }

    private func setStreamHealth(_ streams: [StreamHealthInfo], incomingLinkStats: IncomingLinkStats?) {
        health.update(streams: streams, incomingLinkStats: incomingLinkStats)
        if hasStreamHealth == streams.isEmpty {
            hasStreamHealth = !streams.isEmpty
        }
    }

    func removePlotPane(id: Int) {
        guard let index = plotPanes.firstIndex(where: { $0.id == id }) else { return }
        plotPanes.remove(at: index)
        plotFrames.removePane(id: id)
        pendingPlotSnapshots[id] = nil
        updateRuntimePlotPanes()
    }

    func movePlotPane(id: Int, by offset: Int) {
        guard offset != 0,
              let sourceIndex = plotPanes.firstIndex(where: { $0.id == id }) else {
            return
        }
        let targetIndex = max(0, min(plotPanes.count - 1, sourceIndex + offset))
        guard targetIndex != sourceIndex else { return }
        let pane = plotPanes.remove(at: sourceIndex)
        plotPanes.insert(pane, at: targetIndex)
        updateRuntimePlotPanes()
    }

    /// Put the graphs in the given order. Graphs the list leaves out keep
    /// their relative order after the ones it names.
    func reorderPlotPanes(_ ids: [Int]) {
        let rank = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let reordered = plotPanes.enumerated().sorted { lhs, rhs in
            let lhsRank = rank[lhs.element.id] ?? ids.count + lhs.offset
            let rhsRank = rank[rhs.element.id] ?? ids.count + rhs.offset
            return lhsRank < rhsRank
        }.map(\.element)
        guard reordered.map(\.id) != plotPanes.map(\.id) else { return }
        plotPanes = reordered
        updateRuntimePlotPanes()
    }

    /// Replace every pane wholesale, as a saved-layout restore does.
    ///
    /// Unlike removing a column from a graph, this discards the previous
    /// layout entirely, so derived channels the new layout does not reference
    /// are dropped rather than lingering unreachable in the registry.
    @discardableResult
    func replacePlotPanes(with requests: [PlotPaneRestoreRequest]) -> [Int] {
        clearPlotOutput()
        plotPanes.removeAll()

        let referenced = Set(requests.flatMap(\.columns))
        let orphaned = derivedChannels.keys.filter { !referenced.contains($0) }
        if !orphaned.isEmpty {
            for key in orphaned {
                derivedChannels[key] = nil
                streamDisplayValues[key] = nil
            }
            sendDerivedChannels()
        }

        var restoredIDs: [Int] = []
        for request in requests.prefix(Self.maxPlotPaneCount) {
            let id = nextPlotPaneID
            nextPlotPaneID += 1
            restoredIDs.append(id)
            plotPanes.append(PlotPaneSelection(
                id: id,
                viewConfig: request.viewConfig,
                columns: limitedColumnSet(from: request.columns)
            ))
        }

        updateRuntimePlotPanes()
        return restoredIDs
    }

    func isColumn(_ key: ColumnKey, selectedIn paneID: Int) -> Bool {
        plotPanes.first { $0.id == paneID }?.columns.contains(key) ?? false
    }

    func areColumns(_ keys: [ColumnKey], selectedIn paneID: Int) -> Bool {
        let normalizedKeys = normalizedPlotKeys(keys)
        guard !normalizedKeys.isEmpty,
              let pane = plotPanes.first(where: { $0.id == paneID }) else {
            return false
        }
        return normalizedKeys.allSatisfy { pane.columns.contains($0) }
    }

    /// A graph's traces as last drawn. Read where a view draws them or as
    /// something is done with them; a view that reads this is redrawn with
    /// every frame.
    func plotSeries(for pane: PlotPaneSelection) -> [PlotSeries] {
        plotFrames.series(for: pane, maxCount: Self.maxPlotLineCount)
    }

    /// The names of a graph's traces, for laying out around it and naming
    /// it. Unlike `plotSeries` it changes only when the traces do.
    func plotSeriesLabels(for pane: PlotPaneSelection) -> [String] {
        plotFrames.seriesLabels(for: pane, maxCount: Self.maxPlotLineCount)
    }

    func plotSeriesCount(for pane: PlotPaneSelection) -> Int {
        plotSeriesLabels(for: pane).count
    }

    /// A graph's mode, for laying out around it. It changes only when the
    /// mode does, not with every frame.
    func plotMode(for pane: PlotPaneSelection) -> PlotMode {
        plotFrames.layoutMode(for: pane)
    }

    func displayedWindowSeconds(for pane: PlotPaneSelection) -> Double {
        pane.viewConfig.windowSeconds
    }

    var plotTimeOriginSeconds: Double? {
        isInspectionMode ? logStartSeconds : livePlotStartSeconds
    }

    func viewportEnd(for pane: PlotPaneSelection) -> Double? {
        plotFrames.viewportEnd(for: pane)
    }

    func plotRevision(for pane: PlotPaneSelection) -> UInt64 {
        plotFrames.revision(for: pane)
    }

    func viewConfig(for paneID: Int) -> ViewConfig {
        plotPanes.first { $0.id == paneID }?.viewConfig ?? viewConfig
    }

    func setViewMode(_ mode: PlotMode) {
        guard viewConfig.mode != mode else { return }
        viewConfig.mode = mode
        updateAllPaneViewConfigs { $0.mode = mode }
    }

    func setViewMode(_ mode: PlotMode, for paneID: Int) {
        guard let index = plotPanes.firstIndex(where: { $0.id == paneID }) else { return }

        var nextViewConfig = plotPanes[index].viewConfig
        nextViewConfig.mode = mode
        if mode == .fft {
            nextViewConfig.windowSeconds = viewConfig.windowSeconds
        }

        guard plotPanes[index].viewConfig != nextViewConfig else {
            return
        }
        plotPanes[index].viewConfig = nextViewConfig
        if index == 0 {
            viewConfig.mode = mode
            viewConfig.windowSeconds = nextViewConfig.windowSeconds
        }
        updateRuntimePlotPanes()
    }

    func setWindowSeconds(_ seconds: Double) {
        let clamped = Self.clampedDisplayWindowSeconds(seconds)
        guard abs(viewConfig.windowSeconds - clamped) >= 0.01 else { return }
        viewConfig.windowSeconds = clamped
        updateAllPaneViewConfigs { $0.windowSeconds = clamped }
    }

    func panTimeseriesViewport(by deltaSeconds: Double) {
        guard isInspectionMode, deltaSeconds.isFinite, abs(deltaSeconds) > 0 else { return }
        setPlaybackPosition(playbackPosition + deltaSeconds)
    }

    func zoomTimeseriesWindow(by scale: Double, anchorFraction: Double) {
        guard scale.isFinite, scale > 0 else { return }

        let oldWindow = max(viewConfig.windowSeconds, 1e-6)
        let newWindow = Self.clampedDisplayWindowSeconds(oldWindow / scale)
        guard abs(oldWindow - newWindow) >= 0.01 else { return }

        let anchor = min(max(anchorFraction, 0), 1)
        let viewportEnd = plotFrames.latestViewportEnd ?? playbackPosition
        let anchorTime = viewportEnd - oldWindow + anchor * oldWindow
        let adjustedViewportEnd = anchorTime + (1 - anchor) * newWindow

        setWindowSeconds(newWindow)

        if isInspectionMode, hasPlaybackRange {
            setPlaybackPosition(adjustedViewportEnd)
        }
    }

    func setDetrend(_ detrend: DetrendMethod) {
        guard viewConfig.detrend != detrend else { return }
        viewConfig.detrend = detrend
        updateAllPaneViewConfigs { $0.detrend = detrend }
    }

    func setFFTLogX(_ enabled: Bool) {
        guard viewConfig.fftLogX != enabled else { return }
        viewConfig.fftLogX = enabled
        updateAllPaneViewConfigs { $0.fftLogX = enabled }
    }

    func setFFTDisplayDecimation(_ enabled: Bool) {
        guard viewConfig.fftDisplayDecimation != enabled else { return }
        viewConfig.fftDisplayDecimation = enabled
        updateAllPaneViewConfigs { $0.fftDisplayDecimation = enabled }
    }

    func setFFTLogX(_ enabled: Bool, for paneID: Int) {
        guard let index = plotPanes.firstIndex(where: { $0.id == paneID }),
              plotPanes[index].viewConfig.fftLogX != enabled else {
            return
        }
        plotPanes[index].viewConfig.fftLogX = enabled
        if index == 0 {
            viewConfig.fftLogX = enabled
        }
        updateRuntimePlotPanes()
    }

    func setLogY(_ enabled: Bool) {
        guard viewConfig.logY != enabled else { return }
        viewConfig.logY = enabled
        updateAllPaneViewConfigs { $0.logY = enabled }
    }

    func setLogY(_ enabled: Bool, for paneID: Int) {
        guard let index = plotPanes.firstIndex(where: { $0.id == paneID }),
              plotPanes[index].viewConfig.logY != enabled else {
            return
        }
        plotPanes[index].viewConfig.logY = enabled
        if index == 0 {
            viewConfig.logY = enabled
        }
        updateRuntimePlotPanes()
    }

    func setFFTLogY(_ enabled: Bool) {
        guard viewConfig.fftLogY != enabled else { return }
        viewConfig.fftLogY = enabled
        updateAllPaneViewConfigs { $0.fftLogY = enabled }
    }

    func setFFTLogY(_ enabled: Bool, for paneID: Int) {
        guard let index = plotPanes.firstIndex(where: { $0.id == paneID }),
              plotPanes[index].viewConfig.fftLogY != enabled else {
            return
        }
        plotPanes[index].viewConfig.fftLogY = enabled
        if index == 0 {
            viewConfig.fftLogY = enabled
        }
        updateRuntimePlotPanes()
    }

    func setDecimationMethod(_ method: DecimationMethod) {
        guard viewConfig.decimationMethod != method else { return }
        viewConfig.decimationMethod = method
        updateAllPaneViewConfigs { $0.decimationMethod = method }
    }

    func setResolutionMultiplier(_ multiplier: Int) {
        let clamped = min(200, max(20, multiplier))
        guard viewConfig.resolutionMultiplier != clamped else { return }
        viewConfig.resolutionMultiplier = clamped
        updateAllPaneViewConfigs { $0.resolutionMultiplier = clamped }
    }

    func setPlotWidthPixels(_ width: Double) {
        let rounded = max(64, Int(width.rounded()))
        guard abs(viewConfig.plotWidthPixels - rounded) >= 16 else { return }
        viewConfig.plotWidthPixels = rounded
        updateAllPaneViewConfigs { $0.plotWidthPixels = rounded }
    }

    func togglePlotPaused() {
        setPlotPaused(!isPlotPaused)
    }

    func setPlotPaused(_ paused: Bool) {
        guard !isInspectionMode else {
            isPlotPaused = true
            return
        }
        guard isPlotPaused != paused else { return }
        isPlotPaused = paused

        if paused {
            pendingPlotSnapshots.removeAll()
        } else if !pendingPlotSnapshots.isEmpty {
            for snapshot in pendingPlotSnapshots.values {
                applyPlotSnapshot(snapshot)
            }
            pendingPlotSnapshots.removeAll()
        }
    }

    func setPlaybackPosition(_ position: Double) {
        guard isInspectionMode else { return }
        let clamped = min(max(position, playbackSliderRange.lowerBound), playbackSliderRange.upperBound)
        playbackPosition = clamped
        plotFrames.setViewportEnd(clamped)
        runtime?.setPlayback(position: clamped)
    }

    var hasPlaybackRange: Bool {
        playbackEnd > playbackStart
    }

    var canScrubPlayback: Bool {
        playbackEnd - playbackStart > maximumWindowSeconds
    }

    var playbackSliderRange: ClosedRange<Double> {
        guard hasPlaybackRange else { return 0...0 }
        let lowerBound = min(playbackStart + maximumWindowSeconds, playbackEnd)
        return lowerBound...playbackEnd
    }

    private var maximumWindowSeconds: Double {
        plotPanes
            .map(\.viewConfig.windowSeconds)
            .max()
            ?? viewConfig.windowSeconds
    }

    private static func clampedDisplayWindowSeconds(_ seconds: Double) -> Double {
        PlotWindowDuration.clamped(seconds)
    }

    private static func loadDefaultWindowSeconds() -> Double {
        guard let number = UserDefaults.standard.object(forKey: ViewPreferenceKeys.defaultWindowSeconds) as? NSNumber else {
            return PlotWindowDuration.defaultSeconds
        }
        return clampedDisplayWindowSeconds(number.doubleValue)
    }

    func copyCurrentViewDataToClipboard(paneID: Int) {
        let requestId = UUID().uuidString
        runtime?.copyViewData(
            requestId: requestId,
            paneID: paneID,
            viewportEnd: plotFrames.viewportEnd(forPaneID: paneID)
        )
    }

    func exportLog(sourceURL: URL, destinationURL: URL, format: ExportFormat) {
        startIfNeeded()
        let requestId = UUID().uuidString
        statusState = "exporting"
        status = "Exporting \(sourceURL.lastPathComponent) as \(format.title)"
        runtime?.exportLog(
            requestId: requestId,
            sourcePath: sourceURL.path,
            outputPath: destinationURL.path,
            format: format
        )
    }

    @discardableResult
    func addRememberedDeviceURL(_ rawURL: String) -> AvailableDevice? {
        guard let url = Self.cleanedDeviceURL(rawURL) else { return nil }
        let urls = [url] + rememberedDeviceURLs.filter { $0 != url }
        setRememberedDeviceURLs(urls)
        return Self.rememberedDevice(for: url)
    }

    func updateRememberedDeviceURL(_ currentURL: String, to rawURL: String) {
        var urls = rememberedDeviceURLs
        guard let index = urls.firstIndex(of: currentURL) else { return }

        if let newURL = Self.cleanedDeviceURL(rawURL) {
            urls[index] = newURL
        } else {
            urls.remove(at: index)
        }
        setRememberedDeviceURLs(urls)
    }

    func removeRememberedDeviceURL(_ url: String) {
        setRememberedDeviceURLs(rememberedDeviceURLs.filter { $0 != url })
    }

    @discardableResult
    func callRpc(
        _ rpc: RpcInfo,
        argumentText: String? = nil,
        optimisticallyUpdate: Bool = true,
        onOutcome: ((RPCWriteOutcome) -> Void)? = nil
    ) -> String {
        let requestId = UUID().uuidString
        let argument = argumentText.flatMap { rpcArgument(for: rpc, text: $0) }
        if argument != nil {
            writeRPCIDByRequestID[requestId] = rpc.id
            latestWriteRequestIDByRPCID[rpc.id] = requestId
        }
        if optimisticallyUpdate,
           argument != nil,
           let argumentText {
            previewRpcValue(rpc, argumentText: argumentText)
        }
        if let onOutcome {
            trackWriteOutcome(onOutcome, requestId: requestId)
        }
        if runtime != nil {
            pendingRPCRequestIDs.insert(requestId)
        }
        runtime?.callRpc(
            requestId: requestId,
            route: rpc.route,
            name: rpc.name,
            argument: argument
        )
        return requestId
    }

    /// Holds `handler` until the reply for `requestId` lands. A request that
    /// never gets one — no runtime, or a device that went quiet — fails at the
    /// watchdog rather than leaving the caller waiting forever.
    private func trackWriteOutcome(
        _ handler: @escaping (RPCWriteOutcome) -> Void,
        requestId: String
    ) {
        guard runtime != nil else {
            handler(.failed("Twinleaf runtime is unavailable"))
            return
        }
        rpcWriteOutcomeHandlers[requestId] = handler
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.rpcWriteOutcomeTimeout) { [weak self] in
            self?.completeWriteOutcome(.failed("No reply from the device"), requestId: requestId)
        }
    }

    private func completeWriteOutcome(_ outcome: RPCWriteOutcome, requestId: String) {
        rpcWriteOutcomeHandlers.removeValue(forKey: requestId)?(outcome)
    }

    private func failPendingWriteOutcomes() {
        let handlers = rpcWriteOutcomeHandlers
        rpcWriteOutcomeHandlers.removeAll()
        for handler in handlers.values {
            handler(.failed("Not connected to a device"))
        }
    }

    /// Calls `name` at `route` with already-encoded argument bytes and returns
    /// the raw reply. Unlike `callRpc(_:argumentText:)` this needs no entry in
    /// the device's RPC list, which is what the terminal's lazy typing and
    /// `rpc.*` introspection calls rely on. Every request resolves: the Rust
    /// side answers each one exactly once, and a disconnect fails the rest.
    func callRawRpc(route: String, name: String, argument: Data?) async throws -> Data {
        try await rawReply { runtime, requestId in
            runtime.callRawRpc(
                requestId: requestId,
                route: route,
                name: name,
                argumentHex: argument.map { $0.map { String(format: "%02x", $0) }.joined() }
            )
        }
    }

    /// The text of the signal graph running at `route`.
    func readSignalGraphText(route: String) async throws -> String {
        let bytes = try await rawReply { runtime, requestId in
            runtime.transferSpec(requestId: requestId, route: route, text: nil)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Has the signal graph at `route` run `text` instead. If the text does
    /// not check there, this throws, the graph carries on with the text it
    /// had, and it says what was wrong in its log. A text that is taken
    /// restarts only what it changed.
    func writeSignalGraphText(_ text: String, route: String) async throws {
        _ = try await rawReply { runtime, requestId in
            runtime.transferSpec(requestId: requestId, route: route, text: text)
        }
        noteSignalGraphText(text)
    }

    /// The route of the session's signal graph, once it is running: the
    /// device that answers for a spec.
    var signalGraphRoute: String? {
        devices.first { device in
            device.rpcs.contains { $0.name == "dsp.spec.size" }
        }?.route
    }

    /// Keeps the document's signal graph in step with a text that was put
    /// to the running graph in place, so that the next connection starts
    /// from it. Does not reconnect.
    private func noteSignalGraphText(_ text: String) {
        guard signalGraph?.text != text else { return }
        // A graph that is to stop at the next connection, because
        // stopping it now would restart a recording, is the session's
        // again when it is given a text to run.
        signalGraph = SignalGraph(name: signalGraph?.name ?? "Signal Graph", text: text)
    }

    /// Sends one request that the bridge answers with a `rawRpcResult`, and
    /// waits for the answer.
    private func rawReply(
        _ send: (BridgeRuntime, String) -> Void
    ) async throws -> Data {
        guard let runtime, !isInspectionMode else {
            throw RawRpcError.notConnected
        }
        let requestId = UUID().uuidString
        // Safety net only: the device's own RPC timeout comes back as a
        // `failed` result long before this fires.
        let watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.rawRpcWatchdogInterval)
            guard !Task.isCancelled else { return }
            self?.failPendingRawRpc(requestId: requestId, error: .timedOut)
        }
        defer { watchdog.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            pendingRawRpcContinuations[requestId] = continuation
            send(runtime, requestId)
        }
    }

    private static let rawRpcWatchdogInterval: Duration = .seconds(20)

    private func handleRawRpcResult(_ event: RawRpcResultEvent) {
        guard let continuation = pendingRawRpcContinuations.removeValue(forKey: event.requestId) else {
            return
        }
        guard event.ok else {
            continuation.resume(throwing: RawRpcError.failed(
                message: event.error ?? "RPC failed",
                code: event.code
            ))
            return
        }
        continuation.resume(returning: Self.data(fromHex: event.valueHex ?? ""))
    }

    private func failPendingRawRpc(requestId: String, error: RawRpcError) {
        pendingRawRpcContinuations.removeValue(forKey: requestId)?.resume(throwing: error)
    }

    private func failPendingRawRpcs() {
        let pending = pendingRawRpcContinuations
        pendingRawRpcContinuations.removeAll()
        for continuation in pending.values {
            continuation.resume(throwing: RawRpcError.notConnected)
        }
    }

    private static func data(fromHex hex: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.utf8.count / 2)
        var digits = hex.utf8.makeIterator()
        while let high = digits.next(), let low = digits.next() {
            guard let value = UInt8(String(decoding: [high, low], as: UTF8.self), radix: 16) else {
                break
            }
            bytes.append(value)
        }
        return Data(bytes)
    }

    private func scheduleRPCReadbackAfterWrite(rpcID: String) {
        guard !isInspectionMode,
              let rpc = rpc(id: rpcID),
              rpc.readable,
              rpc.hasMetadata,
              !rpc.isActionRPC else {
            return
        }

        pendingRPCReadbackWorkItems[rpcID]?.cancel()

        let generation = nextRPCReadbackGeneration
        nextRPCReadbackGeneration &+= 1
        pendingRPCReadbackGenerations[rpcID] = generation

        let now = Date()
        let earliestReadback = (lastRPCReadbackAtByRPCID[rpcID] ?? Date.distantPast)
            .addingTimeInterval(Self.rpcReadbackInterval)
        let delay = max(0, earliestReadback.timeIntervalSince(now))

        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.performScheduledRPCReadback(rpcID: rpcID, generation: generation)
            }
        }
        pendingRPCReadbackWorkItems[rpcID] = workItem

        if delay <= 0 {
            DispatchQueue.main.async(execute: workItem)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func performScheduledRPCReadback(rpcID: String, generation: UInt64) {
        guard pendingRPCReadbackGenerations[rpcID] == generation else { return }
        pendingRPCReadbackWorkItems[rpcID] = nil
        pendingRPCReadbackGenerations[rpcID] = nil

        guard !isInspectionMode,
              let rpc = rpc(id: rpcID),
              rpc.readable,
              rpc.hasMetadata,
              !rpc.isActionRPC else {
            return
        }

        lastRPCReadbackAtByRPCID[rpcID] = Date()
        callRpc(rpc)
    }

    private func clearRPCReadbackState() {
        for workItem in pendingRPCReadbackWorkItems.values {
            workItem.cancel()
        }
        pendingRPCReadbackWorkItems.removeAll()
        pendingRPCReadbackGenerations.removeAll()
        lastRPCReadbackAtByRPCID.removeAll()
    }

    func previewRpcValue(_ rpc: RpcInfo, argumentText: String) {
        guard let value = rpcValue(for: rpc, text: argumentText) else { return }
        enqueueRPCPreviewValue(route: rpc.route, name: rpc.name, value: value)
    }

    private func enqueueRPCPreviewValue(route: String, name: String, value: JSONValue) {
        pendingRPCPreviewValues[Self.rpcID(route: route, name: name)] = RPCValueUpdate(
            route: route,
            name: name,
            value: value
        )

        guard !isRPCPreviewFlushScheduled else { return }
        isRPCPreviewFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushPendingRPCPreviewValues()
        }
    }

    private func flushPendingRPCPreviewValues() {
        isRPCPreviewFlushScheduled = false
        let updates = Array(pendingRPCPreviewValues.values)
        pendingRPCPreviewValues.removeAll()
        applyRPCValues(updates)
    }

    func rpc(id: String) -> RpcInfo? {
        devices
            .flatMap(\.rpcs)
            .first { $0.id == id }
    }

    func rpc(route: String, name: String) -> RpcInfo? {
        devices
            .first { $0.route == route }?
            .rpcs
            .first { $0.name == name }
    }

    func rpcValueRevision(id: String) -> UInt64 {
        rpcValueRevisions[id] ?? 0
    }

    func rpcReplyRevision(id: String) -> UInt64 {
        rpcReplyRevisions[id] ?? 0
    }

    /// True until the reply to `requestId` — a value from `callRpc` — arrives.
    /// Every request the runtime accepts is answered exactly once, failures
    /// included, and a disconnect forgets the rest, so a caller pacing itself
    /// on this never waits on a request that cannot finish.
    func isRPCRequestPending(_ requestId: String) -> Bool {
        pendingRPCRequestIDs.contains(requestId)
    }

    func reloadAllRPCs() {
        rpcCacheNeedsReload = false
        reloadRPCRequestIDs = loadReadableRPCs()
    }

    /// Whether any connected device has a setting value to re-read.
    var canReloadRPCs: Bool {
        !isInspectionMode
            && devices.flatMap(\.rpcs).contains { $0.readable && $0.hasMetadata && !$0.isCaptureRPC }
    }

    /// True while the reads from the last `reloadAllRPCs()` are still being
    /// answered, so a held shortcut need not queue the full read again.
    var isReloadingRPCs: Bool {
        !reloadRPCRequestIDs.isDisjoint(with: pendingRPCRequestIDs)
    }

    func trimLogMessages(limit: Int) {
        let limit = LogMessageScrollback.clamped(limit)
        guard logMessages.count > limit else { return }
        logMessages.removeFirst(logMessages.count - limit)
    }

    func clearConnectionProgress() {
        guard !connectionProgress.canCancel else { return }
        connectionRPCReadbackRequestIDs.removeAll()
        connectionProgress = ConnectionProgress()
    }

    func clearLogMessages() {
        logMessages.removeAll()
    }

    private func updateConnectionProgress(_ update: (inout ConnectionProgress) -> Void) {
        guard connectionProgress.isVisible else { return }
        var progress = connectionProgress
        update(&progress)
        progress.updatedAt = Date()
        connectionProgress = progress
    }

    private func markConnectionFailed(_ message: String) {
        updateConnectionProgress { progress in
            progress.phase = .failed
            progress.message = message
        }
        connectionRPCReadbackRequestIDs.removeAll()
    }

    private func updateConnectionStatus(_ event: StatusEvent) {
        updateConnectionProgress { progress in
            progress.message = event.message
            switch event.state {
            case "connecting":
                progress.phase = .connecting
            case "connected":
                progress.phase = .connected
                progress.didEstablishLink = true
            case "discovering":
                progress.phase = .discovering
                progress.didEstablishLink = true
            case "metadata":
                progress.phase = .metadata
                progress.didEstablishLink = true
            case "streaming":
                progress.phase = .streaming
                progress.didEstablishLink = true
            case "disconnected":
                if progress.canCancel {
                    progress.phase = .cancelled
                }
            default:
                break
            }
        }
    }

    private func markConnectionMetadataLoaded(_ nextDevices: [DeviceInfo]) {
        let streams = nextDevices.flatMap(\.streams)
        let streamColumnCount = streams.reduce(0) { $0 + $1.columns.count }
        let rpcs = nextDevices.flatMap(\.rpcs)
        let readableRPCCount = rpcs.filter { $0.readable && $0.hasMetadata && !$0.isCaptureRPC && !$0.isActionRPC }.count

        updateConnectionProgress { progress in
            progress.phase = .metadata
            progress.didEstablishLink = true
            progress.didLoadMetadata = true
            progress.deviceCount = nextDevices.count
            progress.streamCount = streams.count
            progress.streamColumnCount = streamColumnCount
            progress.rpcCount = rpcs.count
            progress.readableRPCCount = readableRPCCount
            progress.message = "Loaded \(nextDevices.count) device(s), \(streams.count) stream(s), \(rpcs.count) setting(s)"
        }
    }

    private func markConnectionStreamValues(count: Int) {
        guard count > 0, connectionProgress.isVisible else { return }
        guard !connectionProgress.didReceiveStreamValues || !connectionProgress.isReadyToDismiss else { return }
        updateConnectionProgress { progress in
            progress.didReceiveStreamValues = true
            progress.streamValueCount += count
        }
    }

    private func markConnectionRPCReply(ok: Bool) {
        updateConnectionProgress { progress in
            progress.didReceiveRPCReply = true
            progress.rpcReplyCount += 1
            if !ok {
                progress.rpcFailureCount += 1
            }
        }
    }

    private func resetPlotPanes() {
        plotPanes = [PlotPaneSelection(id: 0, viewConfig: viewConfig, columns: [])]
        nextPlotPaneID = 1
        activeColumns.removeAll()
        // Derived channels name a specific route, stream and column, so they
        // are session state in the same way pane selections are: keeping them
        // across a disconnect would leave the runtime deriving from sources
        // the next device may not have.
        if !derivedChannels.isEmpty {
            derivedChannels.removeAll()
            sendDerivedChannels()
        }
    }

    private func removeAllPlotPanes() {
        guard !plotPanes.isEmpty || !activeColumns.isEmpty else { return }
        plotPanes.removeAll()
        activeColumns.removeAll()
        clearPlotOutput()
        sendPlotPanes()
    }

    private var hasStreamMetadata: Bool {
        devices.contains { !$0.streams.isEmpty }
    }

    private func updateRuntimePlotPanes() {
        enforcePlotLineLimit()
        let nextActiveColumns = Set(plotPanes.flatMap(\.columns))
        activeColumns = nextActiveColumns
        sendPlotPanes()
    }

    private func normalizedPlotKeys(_ keys: [ColumnKey]) -> [ColumnKey] {
        Array(Set(keys))
            .sorted()
            .prefix(Self.maxPlotLineCount)
            .map { $0 }
    }

    private func limitedColumnSet(from keys: [ColumnKey]) -> Set<ColumnKey> {
        Set(normalizedPlotKeys(keys))
    }

    private func columnsByAdding(_ keys: [ColumnKey], to existing: Set<ColumnKey>) -> Set<ColumnKey> {
        var result = limitedColumnSet(from: Array(existing))
        guard result.count < Self.maxPlotLineCount else {
            return result
        }

        for key in Array(Set(keys)).sorted() where result.count < Self.maxPlotLineCount {
            result.insert(key)
        }
        return result
    }

    private func enforcePlotLineLimit() {
        for index in plotPanes.indices {
            let limitedColumns = limitedColumnSet(from: Array(plotPanes[index].columns))
            if plotPanes[index].columns != limitedColumns {
                plotPanes[index].columns = limitedColumns
            }
        }
    }

    private func sendPlotPanes() {
        runtime?.setPlotPanes(plotPanes)
    }

    private func sendDerivedChannels() {
        runtime?.setDerivedChannels(Array(derivedChannels.values))
    }

    private func updateAllPaneViewConfigs(_ update: (inout ViewConfig) -> Void) {
        guard !plotPanes.isEmpty else {
            sendPlotPanes()
            return
        }

        for index in plotPanes.indices {
            update(&plotPanes[index].viewConfig)
        }
        updateRuntimePlotPanes()
    }

    private func clearPlotOutput() {
        plotFrames.clear()
        pendingPlotSnapshots.removeAll()
    }

    func handleRustEvent(kind: UInt32, data: Data) {
        switch kind {
        case 0:
            handleLine(data)
        case 1:
            handleBinaryPlotFrame(data)
        case 2:
            handleTypedEvent(data)
        default:
            appendError("Unknown Rust event kind \(kind)")
        }
    }

    private func handleBinaryPlotFrame(_ data: Data) {
        let profileStart = BridgeEventProfiler.start()
        do {
            let event = try decodeBinaryPlotFrame(data)
            BridgeEventProfiler.record(
                "plot.receive",
                start: profileStart,
                bytes: data.count,
                seriesCount: event.series.count,
                pointCount: event.pointCount,
                viewportEnd: event.viewportEnd
            )
            handlePlotPayload(
                paneID: event.paneID,
                mode: event.mode,
                viewportEnd: event.viewportEnd,
                series: event.series
            )
        } catch {
            appendError("Failed to decode binary plot frame: \(error.localizedDescription)")
        }
    }

    private func handleTypedEvent(_ data: Data) {
        do {
            var reader = RuntimeEventReader(data: data)
            guard let code = TypedRuntimeEventCode(rawValue: try reader.readUInt16()) else {
                appendError("Unknown typed Rust event")
                return
            }
            if code == .deviceList {
                logDeviceDiscovery("typed deviceList event decoding bytes=\(data.count)")
            }

            switch code {
            case .status:
                let event = StatusEvent(state: try reader.readString(), message: try reader.readString())
                handleStatusEvent(event)
            case .error:
                let event = ErrorEvent(message: try reader.readString())
                handleErrorEvent(event)
            case .debug:
                let event = DebugEvent(message: try reader.readString())
                TwinleafConsole.debug("[Twinleaf] rust debug: \(event.message)")
            case .deviceList:
                handleDeviceList(try reader.readAvailableDevices())
            case .metadata:
                handleMetadataDevices(try reader.readDevices())
            case .playback:
                handlePlaybackEvent(PlaybackEvent(
                    start: try reader.readDouble(),
                    end: try reader.readDouble(),
                    position: try reader.readDouble(),
                    recordingStart: try reader.readOptionalDouble(),
                    timeReferenceStart: try reader.readOptionalDouble()
                ))
            case .logProgress:
                handleLogProgressEvent(LogProgressEvent(
                    packets: try reader.readUInt64(),
                    bytes: try reader.readUInt64(),
                    fileBytes: try reader.readOptionalUInt64(),
                    startSeconds: try reader.readOptionalDouble(),
                    elapsedSeconds: try reader.readOptionalDouble(),
                    timeReferenceStart: try reader.readOptionalDouble(),
                    serializeErrors: try reader.readOptionalUInt64()
                ))
            case .streamValues:
                let profileStart = BridgeEventProfiler.start()
                let event = StreamValuesEvent(values: try reader.readStreamValues())
                BridgeEventProfiler.record(
                    "streamValues.receive",
                    start: profileStart,
                    bytes: data.count,
                    seriesCount: 0,
                    pointCount: event.values.count,
                    viewportEnd: nil
                )
                handleStreamValuesEvent(event)
            case .viewData:
                handleViewDataEvent(ViewDataEvent(
                    requestId: try reader.readString(),
                    ok: try reader.readBool(),
                    text: try reader.readOptionalString(),
                    rows: try reader.readOptionalInt(),
                    error: try reader.readOptionalString()
                ))
            case .exportResult:
                handleExportResult(ExportResultEvent(
                    requestId: try reader.readString(),
                    ok: try reader.readBool(),
                    outputPath: try reader.readOptionalString(),
                    format: try reader.readOptionalString().flatMap(ExportFormat.init(rawValue:)),
                    rows: try reader.readOptionalInt(),
                    bytes: try reader.readOptionalUInt64(),
                    error: try reader.readOptionalString()
                ))
            case .logMessage:
                handleLogMessageEvent(TioLogMessageEvent(
                    route: try reader.readString(),
                    timestampSeconds: try reader.readDouble(),
                    message: try reader.readString(),
                    level: try reader.readUInt8()
                ))
            case .rpcResult:
                handleRpcResult(RpcResultEvent(
                    requestId: try reader.readString(),
                    ok: try reader.readBool(),
                    route: try reader.readOptionalString(),
                    name: try reader.readOptionalString(),
                    value: try reader.readOptionalJSONValue(),
                    error: try reader.readOptionalString()
                ))
            case .rpcInvalidated:
                handleRpcInvalidated(RpcInvalidatedEvent(
                    route: try reader.readString(),
                    name: try reader.readOptionalString(),
                    rpcId: try reader.readOptionalUInt16()
                ))
            case .deviceEvent:
                handleDeviceEvent(DeviceEventEvent(
                    route: try reader.readString(),
                    event: try reader.readString()
                ))
            case .activeColumns:
                activeColumns = Set(try reader.readColumnKeys())
            case .proxyEvent:
                _ = try reader.readString()
            }
            try reader.finish()
        } catch {
            appendError("Failed to decode typed Rust event: \(error.localizedDescription)")
        }
    }

    private func handleLine(_ data: Data) {
        do {
            let kind = try decoder.decode(EventKind.self, from: data)
            switch kind.type {
            case "deviceList":
                handleDeviceList(try decoder.decode(DeviceListEvent.self, from: data).devices)
            case "metadata":
                handleMetadataDevices(try decoder.decode(MetadataEvent.self, from: data).devices)
            case "playback":
                handlePlaybackEvent(try decoder.decode(PlaybackEvent.self, from: data))
            case "logProgress":
                handleLogProgressEvent(try decoder.decode(LogProgressEvent.self, from: data))
            case "streamValues":
                let profileStart = BridgeEventProfiler.start()
                let event = try decoder.decode(StreamValuesEvent.self, from: data)
                BridgeEventProfiler.record(
                    "streamValues.receive",
                    start: profileStart,
                    bytes: data.count,
                    seriesCount: 0,
                    pointCount: event.values.count,
                    viewportEnd: nil
                )
                handleStreamValuesEvent(event)
            case "viewData":
                handleViewDataEvent(try decoder.decode(ViewDataEvent.self, from: data))
            case "exportResult":
                handleExportResult(try decoder.decode(ExportResultEvent.self, from: data))
            case "status":
                let event = try decoder.decode(StatusEvent.self, from: data)
                handleStatusEvent(event)
            case "error":
                let event = try decoder.decode(ErrorEvent.self, from: data)
                handleErrorEvent(event)
            case "debug":
                let event = try decoder.decode(DebugEvent.self, from: data)
                TwinleafConsole.debug("[Twinleaf] rust debug: \(event.message)")
            case "logMessage":
                handleLogMessageEvent(try decoder.decode(TioLogMessageEvent.self, from: data))
            case "rpcResult":
                handleRpcResult(try decoder.decode(RpcResultEvent.self, from: data))
            case "rpcInvalidated":
                handleRpcInvalidated(try decoder.decode(RpcInvalidatedEvent.self, from: data))
            case "settingChanged":
                handleSettingChanged(try decoder.decode(SettingChangedEvent.self, from: data))
            case "rawRpcResult":
                handleRawRpcResult(try decoder.decode(RawRpcResultEvent.self, from: data))
            case "deviceEvent":
                handleDeviceEvent(try decoder.decode(DeviceEventEvent.self, from: data))
            case "upgradeStatus":
                let event = try decoder.decode(UpgradeStatusEvent.self, from: data)
                availableUpgrades = event.available
            case "upgradeProgress":
                handleUpgradeProgressEvent(try decoder.decode(FirmwareUpgradeProgress.self, from: data))
            case "health":
                let event = try decoder.decode(StreamHealthEvent.self, from: data)
                setStreamHealth(
                    event.streams,
                    incomingLinkStats: event.incomingKbps == nil && event.incomingPacketsPerSecond == nil
                        ? nil
                        : IncomingLinkStats(
                            kbps: event.incomingKbps,
                            packetsPerSecond: event.incomingPacketsPerSecond,
                            samplesPerPacket: event.incomingSamplesPerPacket,
                            windowSeconds: event.incomingWindowSeconds
                        )
                )
            default:
                break
            }
        } catch {
            let text = String(data: data, encoding: .utf8) ?? "<binary>"
            appendError("Failed to decode Rust event: \(error.localizedDescription): \(text)")
        }
    }

    private func handleMetadataDevices(_ nextDevices: [DeviceInfo]) {
        clearStreamDisplayValues()
        devices = nextDevices
        updateHasUnifiableSensors()
        rpcCacheNeedsReload = false
        markConnectionMetadataLoaded(nextDevices)
        logStreamMetadataGaps()
        if hasStreamMetadata {
            enableDefaultStreamSelection()
        } else {
            removeAllPlotPanes()
        }
        loadReadableRPCs()
        updatePublishing()
    }

    /// Only the device list itself can change this; live readouts and RPC
    /// values rewrite `devices` without adding, removing or renaming sensors.
    private func updateHasUnifiableSensors() {
        var counts: [String: Int] = [:]
        var next = false
        for device in devices where !device.meta.name.isEmpty {
            counts[device.meta.name, default: 0] += 1
            if counts[device.meta.name] == 2 {
                next = true
                break
            }
        }
        if hasUnifiableSensors != next {
            hasUnifiableSensors = next
        }
    }

    private func handleDeviceList(_ devices: [AvailableDevice]) {
        #if !os(macOS)
        // The Rust side seeds `tcp://localhost` as a convenience for desktop
        // users running `tio-proxy`. On iOS there's no local proxy to reach,
        // so filter it out of the picker.
        discoveredDevices = devices.filter { $0.url != "tcp://localhost" }
        #else
        discoveredDevices = devices
        #endif
        let serialDevices = devices.filter { $0.url.hasPrefix("serial://") }
        let attachedSensors = devices
            .flatMap(\.routes)
            .filter { !$0.isRoot }
            .count
        let attachedSummary = attachedSensors > 0
            ? ", \(attachedSensors) attached sensor\(attachedSensors == 1 ? "" : "s")"
            : ""
        deviceDiscoverySummary = "\(devices.count) device\(devices.count == 1 ? "" : "s"), \(serialDevices.count) serial\(attachedSummary)"
        let rawDevices = devices
            .map {
                let routes = $0.routes
                    .map { "\($0.route)=\($0.name ?? "")" }
                    .joined(separator: ",")
                return "\($0.kind)|\($0.label)|\($0.url)|\($0.detail)|\(routes)"
            }
            .joined(separator: " ; ")
        logDeviceDiscovery("deviceList decoded summary=\(deviceDiscoverySummary) raw=[\(rawDevices)]")
        refreshAvailableDevices()
    }

    private func handleStatusEvent(_ event: StatusEvent) {
        TwinleafConsole.debug("[Twinleaf] rust status: \(event.state): \(event.message)")
        statusState = event.state
        status = event.message
        updateConnectionStatus(event)
        if event.state == "inspection" || event.state == "loading" {
            isInspectionMode = true
            isPlotPaused = true
        }
        if event.state == "logging" {
            markLogActivity(force: true)
        }
        publishSessionInfo()
    }

    private func handleErrorEvent(_ event: ErrorEvent) {
        TwinleafConsole.error("[Twinleaf] rust error: \(event.message)")
        markConnectionFailed(event.message)
        appendError(event.message)
        status = event.message
        statusState = "error"
    }

    private func appendError(_ message: String) {
        errors.append(message)
    }

    private func handleLogMessageEvent(_ event: TioLogMessageEvent) {
        appendLogMessage(
            route: event.route,
            timestampSeconds: event.timestampSeconds,
            message: event.message,
            level: event.level ?? 3
        )
    }

    private func appendLogMessage(route: String, timestampSeconds: Double, message: String, level: UInt8) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        guard !trimmed.isEmpty else { return }
        logMessages.append(LogMessage(
            route: route,
            timestampSeconds: timestampSeconds,
            message: trimmed,
            level: level
        ))
        trimLogMessages(limit: Self.preferredLogMessageLimit())
    }

    private static func preferredLogMessageLimit() -> Int {
        let value = UserDefaults.standard.object(forKey: ViewPreferenceKeys.logMessageLineLimit) as? Int
            ?? LogMessageScrollback.defaultLineLimit
        return LogMessageScrollback.clamped(value)
    }

    private func handlePlotPayload(
        paneID: Int,
        mode: PlotMode,
        viewportEnd: Double?,
        series: [PlotSeries]
    ) {
        if !isInspectionMode {
            markLogActivity()
            updateLivePlotStartIfNeeded(mode: mode, viewportEnd: viewportEnd, series: series)
        }

        let snapshot = PlotSnapshot(
            paneID: paneID,
            mode: mode,
            viewportEnd: viewportEnd,
            series: series
        )

        if isInspectionMode {
            applyPlotSnapshot(snapshot)
            pendingPlotSnapshots[paneID] = nil
            return
        }

        if isPlotPaused {
            pendingPlotSnapshots[paneID] = snapshot
        } else {
            applyLivePlotSnapshot(snapshot)
        }
    }

    /// Draws a live frame, or holds it briefly when the device is hot or
    /// saving power. Only drawing waits: by the time a frame reaches here the
    /// core has already logged its packets.
    private func applyLivePlotSnapshot(_ snapshot: PlotSnapshot) {
        let interval = PlotRefreshGovernor.shared.minimumPlotInterval
        let now = ProcessInfo.processInfo.systemUptime
        let dueAt = (lastLivePlotApplyAt[snapshot.paneID] ?? 0) + interval
        guard interval > 0, now < dueAt else {
            heldPlotSnapshots[snapshot.paneID] = nil
            lastLivePlotApplyAt[snapshot.paneID] = now
            applyPlotSnapshot(snapshot)
            return
        }

        // Keep only the newest frame, and make sure it is drawn even if no
        // later frame arrives to push it out.
        heldPlotSnapshots[snapshot.paneID] = snapshot
        guard heldPlotFlushTask == nil else { return }
        heldPlotFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(dueAt - now))
            self?.flushHeldPlotSnapshots()
        }
    }

    private func flushHeldPlotSnapshots() {
        heldPlotFlushTask = nil
        let held = heldPlotSnapshots
        heldPlotSnapshots.removeAll()
        guard !isPlotPaused, !isInspectionMode else { return }
        let now = ProcessInfo.processInfo.systemUptime
        for snapshot in held.values where plotPanes.contains(where: { $0.id == snapshot.paneID }) {
            lastLivePlotApplyAt[snapshot.paneID] = now
            applyPlotSnapshot(snapshot)
        }
    }

    private func handlePlaybackEvent(_ event: PlaybackEvent) {
        isInspectionMode = true
        isPlotPaused = true
        playbackStart = event.start
        playbackEnd = event.end
        playbackPosition = event.position
        plotFrames.setViewportEnd(event.position)
        setLogStart(
            event.recordingStart ?? (event.start.isFinite ? event.start : nil),
            timeReference: sanitizedTimeReference(event.timeReferenceStart)
        )
        if let start = logStartSeconds, event.end.isFinite {
            logProgress.setElapsedSeconds(max(0, event.end - start))
        }
    }

    /// Where the log starts. Set only on a change: it arrives with every
    /// progress report, and the window lays the graphs out by it.
    private func setLogStart(_ start: Double?, timeReference: Double?) {
        if logStartSeconds != start { logStartSeconds = start }
        if logTimeReferenceStartSeconds != timeReference { logTimeReferenceStartSeconds = timeReference }
    }

    private func handleLogProgressEvent(_ event: LogProgressEvent) {
        logProgress.setBytes(event.fileBytes ?? event.bytes)
        setLogStart(event.startSeconds, timeReference: sanitizedTimeReference(event.timeReferenceStart))
        logProgress.setElapsedSeconds(event.elapsedSeconds)
        logPackets = event.packets
        logSerializeErrors = event.serializeErrors ?? 0
        markLogActivity(force: true)
    }

    private func handleStreamValuesEvent(_ event: StreamValuesEvent) {
        let profileStart = BridgeEventProfiler.start()
        let now = Date()
        markConnectionStreamValues(count: event.values.count)

        for item in event.values {
            updateSmoothedStreamDisplayValue(item.value, for: item.key, at: now)
        }

        let appliedValues = publishStreamDisplayValuesIfNeeded(at: now)

        BridgeEventProfiler.record(
            "streamValues.apply",
            start: profileStart,
            bytes: nil,
            seriesCount: 0,
            pointCount: appliedValues,
            viewportEnd: nil
        )
    }

    private func updateSmoothedStreamDisplayValue(_ rawValue: Double, for key: ColumnKey, at now: Date) {
        guard var state = streamDisplayValues[key] else {
            streamDisplayValues[key] = StreamDisplayValue(value: rawValue, updatedAt: now)
            return
        }

        let elapsed = max(0, now.timeIntervalSince(state.updatedAt))
        state.updatedAt = now

        guard elapsed > 0,
              rawValue.isFinite,
              state.value.isFinite else {
            state.value = rawValue
            streamDisplayValues[key] = state
            return
        }

        let alpha = 1 - exp(-elapsed / Self.streamDisplayEMATimeConstant)
        state.value += alpha * (rawValue - state.value)
        streamDisplayValues[key] = state
    }

    private func publishStreamDisplayValuesIfNeeded(at now: Date, force: Bool = false) -> Int {
        guard !streamDisplayValues.isEmpty else { return 0 }

        let elapsed = now.timeIntervalSince(lastStreamDisplayPublishAt)
        if !force, elapsed < Self.streamDisplayUpdateInterval {
            scheduleStreamDisplayFlush(after: Self.streamDisplayUpdateInterval - elapsed)
            return 0
        }

        return flushStreamDisplayValues(at: now)
    }

    private func scheduleStreamDisplayFlush(after delay: TimeInterval) {
        guard pendingStreamDisplayFlush == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            self?.flushPendingStreamDisplayValues()
        }
        pendingStreamDisplayFlush = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: workItem)
    }

    private func flushPendingStreamDisplayValues() {
        pendingStreamDisplayFlush = nil
        _ = publishStreamDisplayValuesIfNeeded(at: Date(), force: true)
    }

    @discardableResult
    private func flushStreamDisplayValues(at now: Date) -> Int {
        pendingStreamDisplayFlush?.cancel()
        pendingStreamDisplayFlush = nil

        var values: [ColumnKey: Double] = [:]
        values.reserveCapacity(streamDisplayValues.count)
        for (key, state) in streamDisplayValues {
            if key.isDerived {
                values[key] = state.value
            } else if let resolved = resolveColumnIndex(for: key, in: devices) {
                // Filed under the column's own key, which is what a row
                // looks it up by, whichever key the value arrived under.
                let column = devices[resolved.device].streams[resolved.stream].columns[resolved.column]
                values[column.key] = state.value
            }
        }

        lastStreamDisplayPublishAt = now
        return streamValues.replace(with: values) ? values.count : 0
    }

    private func clearStreamDisplayValues() {
        pendingStreamDisplayFlush?.cancel()
        pendingStreamDisplayFlush = nil
        streamDisplayValues.removeAll()
        streamValues.replace(with: [:])
        lastStreamDisplayPublishAt = Date.distantPast
    }

    private func handleViewDataEvent(_ event: ViewDataEvent) {
        guard event.ok, let text = event.text else {
            let message = event.error ?? "Failed to copy view data"
            appendError(message)
            status = message
            statusState = "error"
            return
        }

        copyDataText(text, rows: event.rows ?? 0)
    }

    /// Puts tab-separated rows on the clipboard and reports it the way a plot
    /// pane's copy does. Panes whose data the app already holds — the capture
    /// plot — format their own rows rather than asking the bridge for them.
    func copyDataText(_ text: String, rows: Int) {
        copyTextToClipboard(text)
        status = "Copied \(rows) data row(s) to clipboard"
        statusState = isInspectionMode ? "inspection" : "streaming"
    }

    private func copyTextToClipboard(_ text: String) {
#if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
#elseif os(iOS) || os(visionOS)
        UIPasteboard.general.string = text
#endif
    }

    private func handleExportResult(_ event: ExportResultEvent) {
        if event.ok {
            let filename = event.outputPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "export"
            let rowText = event.rows.map { "\($0) row(s)" } ?? "data"
            status = "Exported \(rowText) to \(filename)"
            statusState = isInspectionMode ? "inspection" : "streaming"
            return
        }

        let message = event.error ?? "Export failed"
        TwinleafConsole.error("[Twinleaf] rust export error: \(message)")
        appendError(message)
        status = message
        statusState = "error"
    }

    private func setRememberedDeviceURLs(_ urls: [String]) {
        rememberedDeviceURLs = Self.normalizedRememberedDeviceURLs(urls)
        UserDefaults.standard.set(rememberedDeviceURLs, forKey: Self.rememberedURLsDefaultsKey)
        refreshAvailableDevices()
    }

    private func refreshAvailableDevices() {
        var seenURLs = Set<String>()
        var devices: [AvailableDevice] = []

        // A Vision Pro has no port to plug a sensor into: its live sources
        // are the sessions Macs share.
        #if !os(visionOS)
        for url in rememberedDeviceURLs where seenURLs.insert(url).inserted {
            devices.append(Self.rememberedDevice(for: url))
        }

        for device in discoveredDevices where seenURLs.insert(device.url).inserted {
            devices.append(device)
        }
        #endif

        #if os(iOS)
        for device in mdnsDevices where seenURLs.insert(device.url).inserted {
            devices.append(device)
        }
        #endif

        for device in sharedSessionDevices where seenURLs.insert(device.url).inserted {
            devices.append(device)
        }

        availableDevices = devices
        let rendered = devices.map { "\($0.kind)|\($0.url)" }.joined(separator: " ; ")
        logDeviceDiscovery("availableDevices refreshed count=\(devices.count) rendered=[\(rendered)]")
    }

    private func applyPlotSnapshot(_ snapshot: PlotSnapshot) {
        let profileStart = BridgeEventProfiler.start()
        // The window lays a graph out by its mode and traces, which the
        // store keeps apart from the frames: a frame alone does not redraw
        // the window.
        plotFrames.apply(
            paneID: snapshot.paneID,
            mode: snapshot.mode,
            viewportEnd: snapshot.viewportEnd,
            series: snapshot.series,
            revision: nextPlotRevision
        )
        nextPlotRevision &+= 1
        BridgeEventProfiler.record(
            "plot.apply",
            start: profileStart,
            bytes: nil,
            seriesCount: snapshot.series.count,
            pointCount: snapshot.pointCount,
            viewportEnd: snapshot.viewportEnd
        )
    }

    private func decodeBinaryPlotFrame(_ data: Data) throws -> BinaryPlotEvent {
        try data.withUnsafeBytes { rawBuffer in
            var reader = BinaryPlotReader(rawBuffer)
            let modeCode = try reader.readUInt8()
            let mode: PlotMode
            switch modeCode {
            case 0:
                mode = .timeseries
            case 1:
                mode = .fft
            default:
                throw BinaryPlotDecodeError.invalidMode(modeCode)
            }

            let flags = try reader.readUInt8()
            let frameVersion = try reader.readUInt16()
            let paneID: Int
            let seriesCount: UInt32
            if frameVersion >= 2 {
                paneID = Int(try reader.readUInt32())
                seriesCount = try reader.readUInt32()
            } else {
                paneID = 0
                seriesCount = try reader.readUInt32()
            }
            let viewportValue = try reader.readDouble()
            let viewportEnd = (flags & 0x01) == 0 ? nil : viewportValue

            var series: [PlotSeries] = []
            series.reserveCapacity(Int(seriesCount))

            for _ in 0..<seriesCount {
                let routeLength = Int(try reader.readUInt16())
                let route = try reader.readString(byteCount: routeLength)
                let streamId = try reader.readUInt8()
                let columnIndex = Int(try reader.readUInt32())
                let derivation = frameVersion >= 5
                    ? try Self.derivation(fromCode: reader.readUInt8())
                    : nil
                let sampleRate = try reader.readDouble()
                let seriesFlags = frameVersion >= 3 ? try reader.readUInt8() : 0
                let encodedNoiseFloor = frameVersion >= 4 ? try reader.readDouble() : .nan
                let noiseFloor = encodedNoiseFloor.isFinite && encodedNoiseFloor > 0
                    ? encodedNoiseFloor
                    : nil
                let pointCount = Int(try reader.readUInt32())
                let key = ColumnKey(
                    route: route,
                    streamId: streamId,
                    columnIndex: columnIndex,
                    derivation: derivation
                )
                let metadata = plotMetadata(for: key)
                var points: [PlotPoint] = []
                points.reserveCapacity(pointCount)
                for _ in 0..<pointCount {
                    points.append(PlotPoint(
                        x: try reader.readDouble(),
                        y: try reader.readDouble()
                    ))
                }
                series.append(PlotSeries(
                    key: key,
                    label: metadata.label,
                    units: metadata.units,
                    sampleRate: sampleRate,
                    points: points,
                    noiseFloor: noiseFloor,
                    isOutsideTimeWindow: (seriesFlags & 0x01) != 0,
                    isWarmingUp: (seriesFlags & 0x02) != 0
                ))
            }

            try reader.finish()
            return BinaryPlotEvent(paneID: paneID, mode: mode, viewportEnd: viewportEnd, series: series)
        }
    }

    private static func derivation(fromCode code: UInt8) -> Derivation? {
        switch code {
        case 1: .noiseFloor
        default: nil
        }
    }

    private func plotMetadata(for key: ColumnKey) -> (label: String, units: String) {
        // A derived channel has no metadata of its own: its identity is its
        // source's, restated. Resolving through the source also means a
        // renamed or re-enumerated device carries its derived channels along.
        if let derivation = key.derivation {
            let source = plotMetadata(for: key.source)
            return (
                derivation.label(fromSource: source.label),
                derivation.units(fromSource: source.units)
            )
        }

        guard let resolved = resolveColumnIndex(for: key, in: devices) else {
            return (
                "\(key.route) stream \(key.streamId) column \(key.columnIndex)",
                ""
            )
        }

        let device = devices[resolved.device]
        let stream = device.streams[resolved.stream]
        let column = stream.columns[resolved.column]
        var label = "\(device.meta.name) \(stream.name).\(column.name)"

        // With several routes in the session (multiple sensors or a hub),
        // identical device types produce identical labels; prefix the route
        // and serial so legend entries stay distinguishable.
        if Set(devices.map(\.route)).count > 1 {
            let serial = device.meta.serialNumber
            let prefix = serial.isEmpty ? device.route : "\(device.route) \(serial)"
            label = "\(prefix) · \(label)"
        }

        return (label, column.units)
    }

    private func resolveColumnIndex(
        for key: ColumnKey,
        in targetDevices: [DeviceInfo]
    ) -> (device: Int, stream: Int, column: Int)? {
        // Derived channels are not device columns. The unify fallback below
        // matches on stream id and column index, which a derived key shares
        // with its source, so without this guard it would resolve to — and
        // overwrite the displayed value of — the very column it derives from.
        guard !key.isDerived else { return nil }

        if let exact = findColumnIndex(for: key, in: targetDevices) {
            return exact
        }

        var uniqueMatch: (device: Int, stream: Int, column: Int)?
        for deviceIndex in targetDevices.indices {
            for streamIndex in targetDevices[deviceIndex].streams.indices
            where targetDevices[deviceIndex].streams[streamIndex].streamId == key.streamId {
                for columnIndex in targetDevices[deviceIndex].streams[streamIndex].columns.indices
                where targetDevices[deviceIndex].streams[streamIndex].columns[columnIndex].key.columnIndex == key.columnIndex {
                    guard uniqueMatch == nil else { return nil }
                    uniqueMatch = (deviceIndex, streamIndex, columnIndex)
                }
            }
        }
        return uniqueMatch
    }

    private func findColumnIndex(
        for key: ColumnKey,
        in targetDevices: [DeviceInfo]
    ) -> (device: Int, stream: Int, column: Int)? {
        guard let deviceIndex = targetDevices.firstIndex(where: { $0.route == key.route }),
              let streamIndex = targetDevices[deviceIndex].streams.firstIndex(where: { $0.streamId == key.streamId }),
              let columnIndex = targetDevices[deviceIndex].streams[streamIndex].columns.firstIndex(where: { $0.key == key }) else {
            return nil
        }
        return (deviceIndex, streamIndex, columnIndex)
    }

    private func markLogActivity(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastLogRevisionMark) >= 0.5 else { return }
        lastLogRevisionMark = now
        onLogActivity?()
    }

    private func updateLogFileSize(at url: URL?) {
        guard let url else {
            logProgress.setBytes(0)
            resetLogTiming()
            return
        }

        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            if let size = attributes[.size] as? NSNumber {
                logProgress.setBytes(size.uint64Value)
            }
        } catch {
            logProgress.setBytes(0)
            resetLogTiming()
        }
    }

    private func resetLogTiming() {
        setLogStart(nil, timeReference: nil)
        logProgress.setElapsedSeconds(nil)
    }

    private func resetLivePlotTiming() {
        livePlotStartSeconds = nil
    }

    private func updateLivePlotStartIfNeeded(
        mode: PlotMode,
        viewportEnd: Double?,
        series: [PlotSeries]
    ) {
        guard livePlotStartSeconds == nil,
              mode == .timeseries else {
            return
        }

        let firstPointTime = series
            .lazy
            .flatMap(\.points)
            .map(\.x)
            .filter { $0.isFinite }
            .min()
        let fallbackTime = viewportEnd?.isFinite == true ? viewportEnd : nil
        guard let start = firstPointTime ?? fallbackTime else {
            return
        }
        livePlotStartSeconds = start
    }

    private func sanitizedTimeReference(_ seconds: Double?) -> Double? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    private func enableDefaultStreamSelection() {
        guard activeColumns.isEmpty else { return }
        guard let firstPaneID = plotPanes.first?.id else { return }

        let defaults = devices
            .lazy
            .compactMap { device -> [ColumnKey]? in
                guard !self.shouldSuppressDefaultStreamSelection(for: device) else { return nil }
                // The first stream that actually carries data columns, in
                // stream-id order. (Previously hardcoded to stream id 1, which
                // skipped devices whose data stream is id 0, e.g. `vector`.)
                let columns = device.streams
                    .filter { !$0.columns.isEmpty }
                    .min { $0.streamId < $1.streamId }?
                    .columns
                    .map(\.key)
                return (columns?.isEmpty == false) ? columns : nil
            }
            .first ?? []

        guard !defaults.isEmpty else { return }
        setColumns(defaults, in: firstPaneID, enabled: true)
    }

    private func shouldSuppressDefaultStreamSelection(for device: DeviceInfo) -> Bool {
        guard Self.loadSuppressCommHubDefaultPlot() else { return false }
        return Self.isCommOrHubBoardName(device.meta.name) || Self.isCommOrHubBoardName(device.route)
    }

    private static func isCommOrHubBoardName(_ rawValue: String) -> Bool {
        let name = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        return name.hasPrefix("comm") || name.hasPrefix("hub")
    }

    private static func loadSuppressCommHubDefaultPlot() -> Bool {
        UserDefaults.standard.object(forKey: ViewPreferenceKeys.suppressCommHubDefaultPlot) as? Bool ?? true
    }

    private static func loadShowAllSerialPorts() -> Bool {
        UserDefaults.standard.object(forKey: ViewPreferenceKeys.showAllSerialPorts) as? Bool ?? true
    }

    private func logStreamMetadataGaps() {
        let missingStreams = devices.flatMap { device in
            device.streams.compactMap { stream -> String? in
                guard stream.nColumns > 0, stream.columns.isEmpty else { return nil }
                let name = device.meta.name.isEmpty ? device.route : device.meta.name
                return "\(name) route=\(device.route) stream=\(stream.streamId) expectedColumns=\(stream.nColumns)"
            }
        }

        guard !missingStreams.isEmpty else { return }
        TwinleafConsole.debug(
            "[Twinleaf] stream metadata incomplete: \(missingStreams.joined(separator: "; "))"
        )
    }

    @discardableResult
    private func loadReadableRPCs() -> Set<String> {
        guard !isInspectionMode else { return [] }
        // `isActionRPC` (a typed void) is excluded: even when the device
        // reports such an RPC as readable, "reading" a unit RPC executes the
        // action — `dev.conf.save/load/reset` etc. would all fire on startup.
        let readableRPCs = devices
            .flatMap(\.rpcs)
            .filter { $0.readable && $0.hasMetadata && !$0.isCaptureRPC && !$0.isActionRPC }
        guard !readableRPCs.isEmpty else { return [] }

        TwinleafConsole.debug("[Twinleaf] loading \(readableRPCs.count) readable RPC value(s)")
        var requestIDs: Set<String> = []
        for rpc in readableRPCs {
            let requestID = callRpc(rpc)
            requestIDs.insert(requestID)
            if connectionProgress.isVisible && connectionProgress.canCancel {
                connectionRPCReadbackRequestIDs.insert(requestID)
            }
        }
        return requestIDs
    }

    private func handleRpcResult(_ event: RpcResultEvent) {
        pendingRPCRequestIDs.remove(event.requestId)
        if connectionRPCReadbackRequestIDs.remove(event.requestId) != nil {
            markConnectionRPCReply(ok: event.ok)
        }

        completeWriteOutcome(
            event.ok ? .succeeded : .failed(event.error),
            requestId: event.requestId
        )

        let writeRPCID = writeRPCIDByRequestID.removeValue(forKey: event.requestId)

        guard event.ok else {
            if let writeRPCID,
               latestWriteRequestIDByRPCID[writeRPCID] == event.requestId {
                latestWriteRequestIDByRPCID[writeRPCID] = nil
                scheduleRPCReadbackAfterWrite(rpcID: writeRPCID)
            }
            if let route = event.route,
               let name = event.name {
                bumpRPCReplyRevision(for: Self.rpcID(route: route, name: name))
                appendError("\(route) \(name): \(event.error ?? "RPC failed")")
            } else {
                appendError(event.error ?? "RPC failed")
            }
            return
        }
        guard let route = event.route,
              let name = event.name else {
            if let writeRPCID,
               latestWriteRequestIDByRPCID[writeRPCID] == event.requestId {
                latestWriteRequestIDByRPCID[writeRPCID] = nil
                scheduleRPCReadbackAfterWrite(rpcID: writeRPCID)
            }
            return
        }

        let rpcID = Self.rpcID(route: route, name: name)
        let isWriteResult = writeRPCID == rpcID
        if let writeRPCID,
           !isWriteResult,
           latestWriteRequestIDByRPCID[writeRPCID] == event.requestId {
            latestWriteRequestIDByRPCID[writeRPCID] = nil
            scheduleRPCReadbackAfterWrite(rpcID: writeRPCID)
        }
        if isWriteResult {
            guard latestWriteRequestIDByRPCID[rpcID] == event.requestId else {
                return
            }
            latestWriteRequestIDByRPCID[rpcID] = nil
            scheduleRPCReadbackAfterWrite(rpcID: rpcID)
        }

        bumpRPCReplyRevision(for: rpcID)

        guard let value = event.value else { return }
        if isWriteResult,
           case .null = value {
            return
        }

        applyRPCValue(route: route, name: name, value: value)
    }

    private func handleRpcInvalidated(_: RpcInvalidatedEvent) {
        rpcCacheNeedsReload = true
    }

    /// The device announces every setting change, whoever made it. While a
    /// write of ours is in flight the field shows that write's value, and its
    /// readback settles the final one; an announcement of an earlier write in
    /// the same burst must not step the field backward.
    private func handleSettingChanged(_ event: SettingChangedEvent) {
        let rpcID = Self.rpcID(route: event.route, name: event.name)
        guard latestWriteRequestIDByRPCID[rpcID] == nil else { return }
        applyRPCValue(route: event.route, name: event.name, value: event.value)
    }

    private func handleUpgradeProgressEvent(_ progress: FirmwareUpgradeProgress) {
        upgradeProgress = progress
        switch progress.phase {
        case .complete:
            // Upgrade landed: the device reboots into the new firmware, so the
            // pending offer for this route is no longer valid.
            availableUpgrades.removeAll { $0.route == progress.route }
        case .error:
            if let message = progress.message {
                appendError("Firmware upgrade failed: \(message)")
            }
        default:
            break
        }
    }

    private func bumpRPCReplyRevision(for id: String) {
        rpcReplyRevisions[id] = (rpcReplyRevisions[id] ?? 0) &+ 1
        rpcReplyChangeToken &+= 1
    }

    private func bumpRPCValueRevisions(for ids: [String]) {
        for id in ids {
            rpcValueRevisions[id] = (rpcValueRevisions[id] ?? 0) &+ 1
        }
        rpcValueChangeToken &+= 1
    }

    private func applyRPCValue(route: String, name: String, value: JSONValue) {
        applyRPCValues([RPCValueUpdate(route: route, name: name, value: value)])
    }

    private func applyRPCValues(_ updates: [RPCValueUpdate]) {
        guard !updates.isEmpty else { return }
        var nextDevices = devices
        var updatedRPCIDs: Set<String> = []

        for update in updates {
            applyRPCValue(update, to: &nextDevices, updatedRPCIDs: &updatedRPCIDs)
        }

        guard !updatedRPCIDs.isEmpty else { return }
        devices = nextDevices
        bumpRPCValueRevisions(for: Array(updatedRPCIDs))
    }

    private func applyRPCValue(
        _ update: RPCValueUpdate,
        to nextDevices: inout [DeviceInfo],
        updatedRPCIDs: inout Set<String>
    ) {
        for deviceIndex in nextDevices.indices where nextDevices[deviceIndex].route == update.route {
            for rpcIndex in nextDevices[deviceIndex].rpcs.indices
            where nextDevices[deviceIndex].rpcs[rpcIndex].name == update.name {
                guard nextDevices[deviceIndex].rpcs[rpcIndex].value != update.value else {
                    continue
                }
                nextDevices[deviceIndex].rpcs[rpcIndex].value = update.value
                updatedRPCIDs.insert(nextDevices[deviceIndex].rpcs[rpcIndex].id)
            }
        }
    }

    private static func rpcID(route: String, name: String) -> String {
        "\(route)#\(name)"
    }

    private func handleDeviceEvent(_ event: DeviceEventEvent) {
        guard event.event.hasPrefix("RpcInvalidated(") else { return }
        handleRpcInvalidated(RpcInvalidatedEvent(
            route: event.route,
            name: Self.rpcInvalidatedName(from: event.event),
            rpcId: Self.rpcInvalidatedID(from: event.event)
        ))
    }

    private static func rpcInvalidatedName(from event: String) -> String? {
        let marker = "RpcInvalidated(Name(\""
        guard let start = event.range(of: marker)?.upperBound,
              let end = event[start...].range(of: "\"))")?.lowerBound else {
            return nil
        }
        return String(event[start..<end])
    }

    private static func rpcInvalidatedID(from event: String) -> UInt16? {
        let marker = "RpcInvalidated(Id("
        guard let start = event.range(of: marker)?.upperBound,
              let end = event[start...].range(of: "))")?.lowerBound else {
            return nil
        }
        return UInt16(event[start..<end])
    }

    private func rpcArgument(for rpc: RpcInfo, text: String) -> Any? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        let base = rpc.argType.split(separator: "<").first.map(String.init) ?? rpc.argType
        switch base {
        case "unit", "":
            return nil
        case "bool":
            return Self.parseBoolArgument(trimmed)
        case "string":
            guard !trimmed.isEmpty else { return nil }
            return trimmed
        case "f32", "f64":
            guard !trimmed.isEmpty else { return nil }
            return Double(trimmed)
        case "i8", "i16", "i32", "i64":
            guard !trimmed.isEmpty else { return nil }
            return Int64(trimmed)
        case "u8", "u16", "u32", "u64":
            guard !trimmed.isEmpty else { return nil }
            return UInt64(trimmed)
        default:
            guard !trimmed.isEmpty else { return nil }
            return trimmed
        }
    }

    private static func parseBoolArgument(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "yes", "on", "1":
            true
        case "false", "no", "off", "0":
            false
        default:
            nil
        }
    }

    private func rpcValue(for rpc: RpcInfo, text: String) -> JSONValue? {
        guard let argument = rpcArgument(for: rpc, text: text) else { return nil }

        switch argument {
        case let value as String:
            return .string(value)
        case let value as Double:
            return .number(value)
        case let value as Int64:
            return .number(Double(value))
        case let value as UInt64:
            return .number(Double(value))
        default:
            return nil
        }
    }

    nonisolated static var packageRoot: URL {
        let source = URL(fileURLWithPath: #filePath)
        return source
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var workingDirectory: URL {
        let root = packageRoot
        if FileManager.default.fileExists(atPath: root.path) {
            return root
        }
        return Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")
    }

    private static func loadRememberedDeviceURLs() -> [String] {
        normalizedRememberedDeviceURLs(
            UserDefaults.standard.stringArray(forKey: rememberedURLsDefaultsKey) ?? []
        )
    }

    private static func normalizedRememberedDeviceURLs(_ urls: [String]) -> [String] {
        var seenURLs = Set<String>()
        var normalized: [String] = []

        for rawURL in urls {
            guard let url = cleanedDeviceURL(rawURL), seenURLs.insert(url).inserted else {
                continue
            }
            normalized.append(url)
        }

        return normalized
    }

    private static func cleanedDeviceURL(_ rawURL: String) -> String? {
        // A remembered entry may hold several whitespace-separated URLs (a
        // multi-sensor mount); canonicalize to single-space separation.
        let url = rawURL
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        return url.isEmpty ? nil : url
    }

    private static func rememberedDevice(for url: String) -> AvailableDevice {
        AvailableDevice(
            url: url,
            label: rememberedDeviceLabel(for: url),
            kind: "remembered",
            detail: rememberedDeviceDetail(for: url)
        )
    }

    private static func rememberedDeviceLabel(for url: String) -> String {
        guard let components = URLComponents(string: url) else {
            return "Saved Device"
        }

        if let host = components.host, !host.isEmpty {
            return host
        }
        if !components.path.isEmpty {
            return URL(fileURLWithPath: components.path).lastPathComponent
        }
        return "Saved Device"
    }

    private static func rememberedDeviceDetail(for url: String) -> String {
        guard let scheme = URLComponents(string: url)?.scheme, !scheme.isEmpty else {
            return "Remembered URL"
        }
        return "Remembered \(scheme.uppercased()) URL"
    }
}

// MARK: - Shared sessions (Labcast)

extension BridgeClient {
    /// Browses for sessions other Macs share while the device picker is open.
    /// They join the picker's list as one more kind of source.
    private func setSharedSessionBrowsing(active: Bool) {
        sharedSessionBrowseTask?.cancel()
        sharedSessionBrowseTask = nil
        guard active else { return }
        sharedSessionBrowseTask = Task { [weak self] in
            for await peers in LabcastBrowser.peers(appID: TwinleafLabcast.appID) {
                guard let self, !Task.isCancelled else { return }
                self.applySharedSessionPeers(peers)
            }
        }
    }

    private func applySharedSessionPeers(_ peers: [LabcastPeer]) {
        var devices: [AvailableDevice] = []
        var peersByURL: [String: LabcastPeer] = [:]
        for peer in peers {
            let host = peer.name.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? peer.name
            let url = "\(TwinleafLabcast.urlScheme)://\(host)"
            guard peersByURL.updateValue(peer, forKey: url) == nil else { continue }
            var detail = [peer.info["device"], "Shared session"]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " \u{00B7} ")
            if peer.requiresPasscode {
                detail += " \u{00B7} passcode required"
            }
            devices.append(AvailableDevice(
                url: url,
                label: peer.name,
                kind: TwinleafLabcast.deviceKind,
                detail: detail
            ))
        }
        sharedSessionDevices = devices
        sharedSessionPeers = peersByURL
        refreshAvailableDevices()
    }

    /// Views the session `device` stands for. The Rust core runs a session fed
    /// with the publisher's packets, so plotting and logging are the ones a
    /// device session uses. Nothing is sent back: a shared session is
    /// read-only, and the core refuses RPCs on it.
    private func startRemoteSession(_ device: AvailableDevice, logPath: String?) {
        guard let peer = sharedSessionPeers[device.url] else {
            markConnectionFailed("\(device.label) is no longer sharing a session")
            return
        }
        let passcode = TwinleafLabcast.storedPasscode
        if peer.requiresPasscode, passcode == nil {
            markConnectionFailed("\(peer.name) requires a passcode. Enter it under Sharing in Settings.")
            return
        }
        runtime?.connectRemote(label: peer.name, logPath: logPath)
        let source = RemoteSessionSource(peer: peer, passcode: peer.requiresPasscode ? passcode : nil)
        remoteSource = source
        let label = peer.name
        remoteSessionTask = Task { [weak self] in
            for await event in source.events() {
                guard let self, !Task.isCancelled else { return }
                self.handleRemoteSessionEvent(event, label: label)
            }
        }
    }

    private func stopRemoteSession() {
        remoteSessionTask?.cancel()
        remoteSessionTask = nil
        remoteSource?.stop()
        remoteSource = nil
    }

    private func handleRemoteSessionEvent(_ event: RemoteSessionSource.Event, label: String) {
        switch event {
        case .packets(let packets):
            runtime?.remoteIngest(packets)
        case .info(let info):
            // The publisher's trouble with its sensor is the viewer's too.
            if info.state == "error" {
                status = "\(label): \(info.message)"
            }
        case .state(.waiting(let reason)):
            statusState = "connecting"
            status = "Waiting for \(label): \(reason)"
            let message = status
            updateConnectionProgress { $0.message = message }
        case .state(.connected):
            if !devices.isEmpty {
                statusState = "streaming"
                status = "Streaming from \(label)"
            }
        case .state:
            break
        }
    }

    /// Starts, stops or reconfigures sharing of this window's device session
    /// to match the Sharing settings. Only a Mac shares, and only a session
    /// with its own devices: a viewed session is not passed on.
    private func updatePublishing() {
        #if os(macOS)
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: TwinleafLabcast.publishEnabledKey),
              isDeviceSession, !isInspectionMode, !devices.isEmpty else {
            stopPublishing(keepingSession: true)
            return
        }
        let configuration = SharedSessionPublisher.Configuration(
            name: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            passcode: TwinleafLabcast.storedPasscode,
            deviceSummary: devices.map(\.meta.name).filter { !$0.isEmpty }.joined(separator: ", ")
        )
        if sessionPublisher?.configuration != configuration {
            sessionPublisher?.stop()
            let publisher = SharedSessionPublisher(configuration: configuration)
            sessionPublisher = publisher
            lastPublishedSessionInfo = nil
            Task { [weak self] in
                do {
                    try await publisher.start()
                } catch {
                    self?.appendError("Could not share this session: \(error.localizedDescription)")
                }
            }
            // The core answers with the session's metadata, which the
            // publisher keeps for viewers whenever they join, then hands over
            // every packet the session receives.
            runtime?.setPublishing { data in
                if let frame = SharedSessionFrame(data) {
                    publisher.publish(frame)
                }
            }
        }
        publishSessionInfo()
        #endif
    }

    private func stopPublishing(keepingSession: Bool = false) {
        #if os(macOS)
        if !keepingSession {
            isDeviceSession = false
        }
        guard let publisher = sessionPublisher else { return }
        sessionPublisher = nil
        lastPublishedSessionInfo = nil
        publisher.stop()
        runtime?.setPublishing(nil)
        #endif
    }

    private func publishSessionInfo() {
        #if os(macOS)
        guard let sessionPublisher else { return }
        let info = SharedSessionInfo(
            state: statusState,
            message: status,
            devices: devices.map { device in
                .init(
                    route: device.route,
                    name: device.meta.name,
                    serialNumber: device.meta.serialNumber,
                    firmware: device.meta.firmwareHash,
                    streams: device.streams.map { stream in
                        .init(
                            id: stream.streamId,
                            name: stream.name,
                            sampleRate: stream.effectiveSamplingRate,
                            columns: stream.columns.map { column in
                                .init(
                                    name: column.name,
                                    units: column.units,
                                    description: column.description,
                                    dataType: column.dataType
                                )
                            }
                        )
                    }
                )
            }
        )
        guard info != lastPublishedSessionInfo else { return }
        lastPublishedSessionInfo = info
        sessionPublisher.publish(info)
        #endif
    }
}

private struct EventKind: Decodable {
    let type: String
}

private struct DeviceListEvent: Decodable {
    let devices: [AvailableDevice]
}

private struct MetadataEvent: Decodable {
    let devices: [DeviceInfo]
}

private struct BinaryPlotEvent {
    let paneID: Int
    let mode: PlotMode
    let viewportEnd: Double?
    let series: [PlotSeries]

    var pointCount: Int {
        series.reduce(0) { $0 + $1.points.count }
    }
}

private struct PlaybackEvent: Decodable {
    let start: Double
    let end: Double
    let position: Double
    let recordingStart: Double?
    let timeReferenceStart: Double?
}

private struct LogProgressEvent: Decodable {
    let packets: UInt64
    let bytes: UInt64
    let fileBytes: UInt64?
    let startSeconds: Double?
    let elapsedSeconds: Double?
    let timeReferenceStart: Double?
    let serializeErrors: UInt64?
}

private struct StreamValuesEvent: Decodable {
    let values: [StreamValueEvent]
}

private struct StreamValueEvent: Decodable {
    let key: ColumnKey
    let value: Double
}

private struct ViewDataEvent: Decodable {
    let requestId: String
    let ok: Bool
    let text: String?
    let rows: Int?
    let error: String?
}

private struct ExportResultEvent: Decodable {
    let requestId: String
    let ok: Bool
    let outputPath: String?
    let format: ExportFormat?
    let rows: Int?
    let bytes: UInt64?
    let error: String?
}

private struct PlotSnapshot {
    let paneID: Int
    let mode: PlotMode
    let viewportEnd: Double?
    let series: [PlotSeries]

    var pointCount: Int {
        series.reduce(0) { $0 + $1.points.count }
    }
}

private struct StatusEvent: Decodable {
    let state: String
    let message: String
}

private struct ErrorEvent: Decodable {
    let message: String
}

// MARK: - Health diagnostics models (module-internal: used by the UI layer)

/// Per-stream timing/rate diagnostics from the bridge's health monitor.
struct StreamHealthInfo: Decodable, Hashable, Identifiable {
    let route: String
    let streamId: Int
    let name: String
    let rateHz: Double?
    let ppm: Double?
    let driftSeconds: Double?
    let jitterMs: Double?
    let received: UInt64
    let dropped: UInt64
    let sessionId: UInt32?
    let stale: Bool

    var id: String { "\(route)#\(streamId)" }
}

/// Aggregate incoming link statistics across every connected device, each
/// averaged over the trailing `windowSeconds`. A field is `nil` when the
/// bridge cannot report it yet.
struct IncomingLinkStats: Hashable {
    /// Kilobits per second of TIO packet bytes (header, payload, and routing).
    let kbps: Double?
    /// Packets of every type per second.
    let packetsPerSecond: Double?
    /// Mean samples aggregated into each stream data packet.
    let samplesPerPacket: Double?
    let windowSeconds: Double
}

private struct StreamHealthEvent: Decodable {
    let streams: [StreamHealthInfo]
    /// `nil` until the bridge has a full emit interval of data, or when the
    /// raw packet feed is gone.
    let incomingKbps: Double?
    let incomingPacketsPerSecond: Double?
    /// `nil` until a data packet with known sample size has arrived.
    let incomingSamplesPerPacket: Double?
    let incomingWindowSeconds: Double
}

// MARK: - Firmware upgrade models (module-internal: used by the UI layer)

/// A device with a newer published firmware available.
struct FirmwareUpgrade: Decodable, Hashable, Identifiable {
    let route: String
    let deviceName: String
    let currentVersion: String
    let newVersion: String
    let newHash: String
    let filename: String

    var id: String { route }
}

private struct UpgradeStatusEvent: Decodable {
    let available: [FirmwareUpgrade]
}

/// Phases of a firmware flash, mirroring the Rust `FlashEvent` progression.
enum FirmwareUpgradePhase: String, Decodable, Hashable {
    case starting
    case downloading
    case stopping
    case stopped
    case uploading
    case committing
    case finalizing
    case complete
    case error
    case unknown

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = FirmwareUpgradePhase(rawValue: raw) ?? .unknown
    }

    var isTerminal: Bool { self == .complete || self == .error }
}

/// Live progress of an in-flight firmware flash. Decoded directly from the
/// `upgradeProgress` bridge event (extra keys like `type` are ignored).
struct FirmwareUpgradeProgress: Decodable, Hashable {
    let route: String
    let phase: FirmwareUpgradePhase
    var chunk: Int?
    var total: Int?
    var fraction: Double?
    var message: String?
    var newVersion: String?
    var filename: String?

    init(
        route: String,
        phase: FirmwareUpgradePhase,
        message: String?,
        fraction: Double?
    ) {
        self.route = route
        self.phase = phase
        self.message = message
        self.fraction = fraction
    }
}

private struct DebugEvent: Decodable {
    let message: String
}

private struct TioLogMessageEvent: Decodable {
    let route: String
    let timestampSeconds: Double
    let message: String
    let level: UInt8?
}

private struct DeviceEventEvent: Decodable {
    let route: String
    let event: String
}

private struct RpcResultEvent: Decodable {
    let requestId: String
    let ok: Bool
    let route: String?
    let name: String?
    let value: JSONValue?
    let error: String?
}

private struct RpcInvalidatedEvent: Decodable {
    let route: String
    let name: String?
    let rpcId: UInt16?
}

private struct SettingChangedEvent: Decodable {
    let route: String
    let name: String
    let value: JSONValue
}

private struct RawRpcResultEvent: Decodable {
    let requestId: String
    let ok: Bool
    let valueHex: String?
    let error: String?
    let code: UInt16?
}

private enum TypedRuntimeEventCode: UInt16 {
    case status = 1
    case error = 2
    case debug = 3
    case deviceList = 4
    case metadata = 5
    case playback = 6
    case logProgress = 7
    case streamValues = 8
    case viewData = 9
    case exportResult = 10
    case logMessage = 11
    case rpcResult = 12
    case rpcInvalidated = 13
    case deviceEvent = 14
    case activeColumns = 15
    case proxyEvent = 16
}

private enum RuntimeEventDecodeError: LocalizedError {
    case truncated
    case invalidString
    case invalidJSONTag(UInt8)
    case trailingBytes(Int)

    var errorDescription: String? {
        switch self {
        case .truncated:
            "Unexpected end of typed Rust event"
        case .invalidString:
            "Invalid UTF-8 string in typed Rust event"
        case .invalidJSONTag(let tag):
            "Invalid typed JSON value tag \(tag)"
        case .trailingBytes(let count):
            "Typed Rust event has \(count) trailing byte(s)"
        }
    }
}

private struct RuntimeEventReader {
    private let bytes: [UInt8]
    private var offset = 0

    init(data: Data) {
        bytes = Array(data)
    }

    mutating func readUInt8() throws -> UInt8 {
        try require(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readBool() throws -> Bool {
        try readUInt8() != 0
    }

    mutating func readUInt16() throws -> UInt16 {
        UInt16(try readLittleEndianInteger(byteCount: 2))
    }

    mutating func readUInt32() throws -> UInt32 {
        UInt32(try readLittleEndianInteger(byteCount: 4))
    }

    mutating func readUInt64() throws -> UInt64 {
        try readLittleEndianInteger(byteCount: 8)
    }

    mutating func readInt64() throws -> Int64 {
        Int64(bitPattern: try readUInt64())
    }

    mutating func readDouble() throws -> Double {
        Double(bitPattern: try readUInt64())
    }

    mutating func readString() throws -> String {
        let byteCount = Int(clamping: try readUInt32())
        try require(byteCount)
        let start = offset
        offset += byteCount
        guard let value = String(bytes: bytes[start..<offset], encoding: .utf8) else {
            throw RuntimeEventDecodeError.invalidString
        }
        return value
    }

    mutating func readOptionalString() throws -> String? {
        guard try readBool() else { return nil }
        return try readString()
    }

    mutating func readOptionalUInt64() throws -> UInt64? {
        guard try readBool() else { return nil }
        return try readUInt64()
    }

    mutating func readOptionalUInt16() throws -> UInt16? {
        try readOptionalUInt64().map { UInt16(clamping: $0) }
    }

    mutating func readOptionalInt() throws -> Int? {
        try readOptionalUInt64().map { Int(clamping: $0) }
    }

    mutating func readOptionalDouble() throws -> Double? {
        guard try readBool() else { return nil }
        return try readDouble()
    }

    mutating func readOptionalJSONValue() throws -> JSONValue? {
        guard try readBool() else { return nil }
        return try readJSONValue()
    }

    mutating func readJSONValue() throws -> JSONValue {
        let tag = try readUInt8()
        switch tag {
        case 0:
            return .null
        case 1:
            return .bool(try readBool())
        case 2:
            return .number(try readDouble())
        case 3:
            return .string(try readString())
        case 4:
            let count = try readCount()
            var values: [JSONValue] = []
            values.reserveCapacity(count)
            for _ in 0..<count {
                values.append(try readJSONValue())
            }
            return .array(values)
        case 5:
            let count = try readCount()
            var object: [String: JSONValue] = [:]
            object.reserveCapacity(count)
            for _ in 0..<count {
                object[try readString()] = try readJSONValue()
            }
            return .object(object)
        default:
            throw RuntimeEventDecodeError.invalidJSONTag(tag)
        }
    }

    mutating func readAvailableDevices() throws -> [AvailableDevice] {
        let count = try readCount()
        var devices: [AvailableDevice] = []
        devices.reserveCapacity(count)
        for _ in 0..<count {
            let url = try readString()
            let label = try readString()
            let kind = try readString()
            let detail = try readString()
            let routeCount = try readCount()
            var routes: [AvailableDeviceRoute] = []
            routes.reserveCapacity(routeCount)
            for _ in 0..<routeCount {
                routes.append(AvailableDeviceRoute(
                    route: try readString(),
                    name: try readOptionalString()
                ))
            }
            devices.append(AvailableDevice(
                url: url,
                label: label,
                kind: kind,
                detail: detail,
                routes: routes
            ))
        }
        return devices
    }

    mutating func readDevices() throws -> [DeviceInfo] {
        let count = try readCount()
        var devices: [DeviceInfo] = []
        devices.reserveCapacity(count)
        for _ in 0..<count {
            devices.append(DeviceInfo(
                url: try readString(),
                route: try readString(),
                meta: try readDeviceMeta(),
                streams: try readStreams(),
                rpcs: try readRPCs()
            ))
        }
        return devices
    }

    mutating func readStreamValues() throws -> [StreamValueEvent] {
        let count = try readCount()
        var values: [StreamValueEvent] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            values.append(StreamValueEvent(
                key: try readColumnKey(),
                value: try readDouble()
            ))
        }
        return values
    }

    mutating func readColumnKeys() throws -> [ColumnKey] {
        let count = try readCount()
        var keys: [ColumnKey] = []
        keys.reserveCapacity(count)
        for _ in 0..<count {
            keys.append(try readColumnKey())
        }
        return keys
    }

    func finish() throws {
        let trailing = bytes.count - offset
        guard trailing == 0 else {
            throw RuntimeEventDecodeError.trailingBytes(trailing)
        }
    }

    private mutating func readDeviceMeta() throws -> DeviceMeta {
        DeviceMeta(
            serialNumber: try readString(),
            firmwareHash: try readString(),
            nStreams: Int(clamping: try readUInt64()),
            sessionId: UInt32(clamping: try readUInt64()),
            name: try readString()
        )
    }

    private mutating func readStreams() throws -> [StreamInfo] {
        let count = try readCount()
        var streams: [StreamInfo] = []
        streams.reserveCapacity(count)
        for _ in 0..<count {
            streams.append(StreamInfo(
                streamId: try readUInt8(),
                name: try readString(),
                nColumns: Int(clamping: try readUInt64()),
                sampleSize: Int(clamping: try readUInt64()),
                effectiveSamplingRate: try readDouble(),
                columns: try readColumns()
            ))
        }
        return streams
    }

    private mutating func readColumns() throws -> [ColumnInfo] {
        let count = try readCount()
        var columns: [ColumnInfo] = []
        columns.reserveCapacity(count)
        for _ in 0..<count {
            columns.append(ColumnInfo(
                key: try readColumnKey(),
                name: try readString(),
                units: try readString(),
                dataType: try readString(),
                description: try readString(),
                displayValue: try readOptionalDouble()
            ))
        }
        return columns
    }

    private mutating func readRPCs() throws -> [RpcInfo] {
        let count = try readCount()
        var rpcs: [RpcInfo] = []
        rpcs.reserveCapacity(count)
        for _ in 0..<count {
            rpcs.append(RpcInfo(
                route: try readString(),
                name: try readString(),
                size: Int(clamping: try readUInt64()),
                permissions: try readString(),
                argType: try readString(),
                readable: try readBool(),
                writable: try readBool(),
                persistent: try readBool(),
                unknown: try readBool(),
                value: try readOptionalJSONValue()
            ))
        }
        return rpcs
    }

    private mutating func readColumnKey() throws -> ColumnKey {
        ColumnKey(
            route: try readString(),
            streamId: try readUInt8(),
            columnIndex: max(0, Int(clamping: try readInt64()))
        )
    }

    private mutating func readCount() throws -> Int {
        Int(clamping: try readUInt32())
    }

    private mutating func readLittleEndianInteger(byteCount: Int) throws -> UInt64 {
        try require(byteCount)
        defer { offset += byteCount }
        var value: UInt64 = 0
        for index in 0..<byteCount {
            value |= UInt64(bytes[offset + index]) << UInt64(index * 8)
        }
        return value
    }

    private func require(_ count: Int) throws {
        guard count >= 0, offset + count <= bytes.count else {
            throw RuntimeEventDecodeError.truncated
        }
    }
}

private enum BinaryPlotDecodeError: LocalizedError {
    case truncated
    case invalidMode(UInt8)
    case invalidString
    case trailingBytes(Int)

    var errorDescription: String? {
        switch self {
        case .truncated:
            "Unexpected end of binary plot frame"
        case .invalidMode(let mode):
            "Invalid binary plot mode \(mode)"
        case .invalidString:
            "Invalid UTF-8 string in binary plot frame"
        case .trailingBytes(let count):
            "Binary plot frame has \(count) trailing byte(s)"
        }
    }
}

private struct BinaryPlotReader {
    private let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(_ bytes: UnsafeRawBufferPointer) {
        self.bytes = bytes
    }

    mutating func readUInt8() throws -> UInt8 {
        try require(1)
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt16() throws -> UInt16 {
        try require(2)
        defer { offset += 2 }
        return UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    mutating func readUInt32() throws -> UInt32 {
        try require(4)
        defer { offset += 4 }
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    mutating func readDouble() throws -> Double {
        try require(8)
        defer { offset += 8 }
        let bits = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
        return Double(bitPattern: bits)
    }

    mutating func readString(byteCount: Int) throws -> String {
        try require(byteCount)
        let start = offset
        offset += byteCount
        let slice = bytes[start..<offset]
        guard let value = String(bytes: slice, encoding: .utf8) else {
            throw BinaryPlotDecodeError.invalidString
        }
        return value
    }

    func finish() throws {
        let trailing = bytes.count - offset
        guard trailing == 0 else {
            throw BinaryPlotDecodeError.trailingBytes(trailing)
        }
    }

    private func require(_ count: Int) throws {
        guard count >= 0, offset + count <= bytes.count else {
            throw BinaryPlotDecodeError.truncated
        }
    }
}

@MainActor
private enum BridgeEventProfiler {
    private struct Cadence {
        var windowStart = DispatchTime.now().uptimeNanoseconds
        var count = 0
        var totalMicros: UInt64 = 0
        var totalBytes = 0
        var totalPoints = 0
        var lastSeriesCount = 0
        var lastPointCount = 0
        var lastViewportEnd: Double?
    }

    private static var cadenceByName: [String: Cadence] = [:]

    static let enabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return isEnabled(environment["TWINLEAF_PLOT_PROFILE"])
            || isEnabled(environment["TWINLEAF_STREAM_PROFILE"])
            || UserDefaults.standard.bool(forKey: "PlotProfilingEnabled")
    }()

    private static func isEnabled(_ value: String?) -> Bool {
        switch value?.lowercased() {
        case "1", "true", "yes", "on":
            return true
        default:
            return false
        }
    }

    static func start() -> UInt64 {
        guard enabled else { return 0 }
        return DispatchTime.now().uptimeNanoseconds
    }

    static func record(
        _ name: String,
        start: UInt64,
        bytes: Int?,
        seriesCount: Int,
        pointCount: Int,
        viewportEnd: Double?
    ) {
        guard enabled, start > 0 else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        var cadence = cadenceByName[name] ?? Cadence(windowStart: now)
        cadence.count += 1
        cadence.totalMicros += UInt64((now - start) / 1_000)
        cadence.totalBytes += bytes ?? 0
        cadence.totalPoints += pointCount
        cadence.lastSeriesCount = seriesCount
        cadence.lastPointCount = pointCount
        cadence.lastViewportEnd = viewportEnd

        let elapsedNanos = now - cadence.windowStart
        guard elapsedNanos >= 1_000_000_000 else {
            cadenceByName[name] = cadence
            return
        }

        let seconds = Double(elapsedNanos) / 1_000_000_000
        let rate = Double(cadence.count) / seconds
        let avgMs = Double(cadence.totalMicros) / Double(cadence.count) / 1_000
        let avgKB = Double(cadence.totalBytes) / Double(max(cadence.count, 1)) / 1_024
        let avgPoints = Double(cadence.totalPoints) / Double(cadence.count)
        let viewport = cadence.lastViewportEnd.map { String(format: "%.6f", $0) } ?? "none"

        fputs(
            "[Twinleaf] profile \(name): \(String(format: "%.1f", rate))/s avg=\(String(format: "%.2f", avgMs)) ms avgKB=\(String(format: "%.1f", avgKB)) avgPoints=\(String(format: "%.0f", avgPoints)) lastSeries=\(cadence.lastSeriesCount) lastPoints=\(cadence.lastPointCount) lastViewport=\(viewport)\n",
            stderr
        )

        cadenceByName[name] = Cadence(windowStart: now)
    }
}

#if os(iOS)
/// iOS-native mDNS/Bonjour discovery of Twinleaf network devices.
///
/// macOS gets network discovery from the Rust core (raw multicast under the
/// sandbox). iOS forbids raw multicast without the approval-gated multicast
/// entitlement, so on iOS we browse with `NetServiceBrowser` instead, which
/// needs only the Local Network permission plus the `NSBonjourServices`
/// Info.plist keys. Resolving each service yields its advertised `.local`
/// hostname and port, so connect URLs read `tcp://twinleaf-00076.local:7855`
/// (no raw IP / interface scope). TCP is preferred when a device advertises
/// both transports.
///
/// Not `@MainActor`: `NetService`/`NetServiceBrowser` deliver delegate
/// callbacks on the run loop they are scheduled on. Everything here is driven
/// on the main run loop, and `onChange` is hopped onto the main actor when
/// fired.
final class BonjourDeviceBrowser: NSObject {
    /// Called on the main actor whenever the discovered set changes.
    var onChange: (@MainActor ([AvailableDevice]) -> Void)?

    private static let serviceTypes = ["_twinleaf._tcp.", "_twinleaf._udp."]

    private var browsers: [NetServiceBrowser] = []
    /// Services currently being resolved or already resolved, retained so they
    /// are not deallocated mid-resolution. Keyed by "scheme|instanceName".
    private var services: [String: NetService] = [:]
    private var devicesByKey: [String: AvailableDevice] = [:]

    func start() {
        guard browsers.isEmpty else { return }
        for type in Self.serviceTypes {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(browser)
        }
    }

    func stop() {
        for browser in browsers {
            browser.stop()
        }
        browsers.removeAll()
        for service in services.values {
            service.stop()
        }
        services.removeAll()
        devicesByKey.removeAll()
    }

    private static func scheme(for type: String) -> String {
        type.contains("_udp") ? "udp" : "tcp"
    }

    private func key(scheme: String, name: String) -> String {
        "\(scheme)|\(name)"
    }

    /// Merge per-scheme entries into one device per instance name, preferring
    /// the TCP advertisement when a device offers both, then notify.
    private func publish() {
        var byName: [String: AvailableDevice] = [:]
        for (entryKey, device) in devicesByKey {
            let name = entryKey.split(separator: "|", maxSplits: 1).last.map(String.init) ?? entryKey
            if let existing = byName[name], existing.url.hasPrefix("tcp") {
                continue
            }
            byName[name] = device
        }
        let merged = byName.values.sorted { $0.url < $1.url }
        // Capture only Sendable locals (not self) so the main-actor hop is
        // data-race-free under Swift 6. Delegate callbacks already run on the
        // main run loop, so this asserts isolation rather than dispatching.
        let callback = onChange
        MainActor.assumeIsolated {
            callback?(merged)
        }
    }
}

extension BonjourDeviceBrowser: NetServiceBrowserDelegate {
    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        let scheme = Self.scheme(for: service.type)
        let entryKey = key(scheme: scheme, name: service.name)
        services[entryKey] = service
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        let scheme = Self.scheme(for: service.type)
        let entryKey = key(scheme: scheme, name: service.name)
        services[entryKey]?.stop()
        services.removeValue(forKey: entryKey)
        if devicesByKey.removeValue(forKey: entryKey) != nil {
            publish()
        }
    }
}

extension BonjourDeviceBrowser: NetServiceDelegate {
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = sender.hostName, sender.port > 0 else { return }
        let hostText = host.hasSuffix(".") ? String(host.dropLast()) : host
        let scheme = Self.scheme(for: sender.type)
        let entryKey = key(scheme: scheme, name: sender.name)
        devicesByKey[entryKey] = AvailableDevice(
            url: "\(scheme)://\(hostText):\(sender.port)",
            label: sender.name,
            kind: "network",
            detail: "\(scheme.uppercased()) \u{00B7} \(hostText):\(sender.port)"
        )
        publish()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        let scheme = Self.scheme(for: sender.type)
        services.removeValue(forKey: key(scheme: scheme, name: sender.name))
    }
}
#endif
