// SPDX-License-Identifier: Apache-2.0

import SwiftUI
import UniformTypeIdentifiers

// MARK: - Outline

/// What the Rust front end makes of a signal graph's text: how to colour it,
/// what is wrong with it, the graph it describes, and where in the text each
/// part of that graph is written. Mirrors `twinleaf_dsp::lang::outline::Outline`.
///
/// Offsets count UTF-16 code units, as `NSRange` does.
struct SignalGraphOutline: Decodable, Equatable {
    struct Span: Decodable, Hashable {
        var start: Int
        var end: Int

        var length: Int { max(0, end - start) }
        var nsRange: NSRange { NSRange(location: start, length: length) }

        func contains(_ other: NSRange) -> Bool {
            start <= other.location && other.location + other.length <= end
        }

        func touches(_ other: Span) -> Bool {
            start < max(other.end, other.start + 1) && other.start < max(end, start + 1)
        }
    }

    struct Mark: Decodable, Equatable {
        var range: Span
        var `class`: String
    }

    struct Related: Decodable, Equatable {
        var range: Span
        var label: String
    }

    struct Note: Decodable, Equatable {
        var kind: String
        var text: String
    }

    struct Problem: Decodable, Equatable, Identifiable {
        var severity: String
        var code: String?
        var message: String
        var label: String
        var range: Span
        var line: Int
        var column: Int
        var related: [Related]
        var notes: [Note]
        var rendered: String

        var id: String { "\(line):\(column):\(code ?? ""):\(message)" }
        var isError: Bool { severity == "error" }
    }

    /// A stage that may be piped on after a node, written out. For a
    /// source it is a whole output that begins with the source.
    struct Stage: Decodable, Equatable, Identifiable {
        var function: String
        var text: String

        var id: String { function }

        /// The call itself, such as `lowpass(50 Hz)`, without the pipe or
        /// the definition ahead of it.
        var call: String {
            let text = text as NSString
            let lead = text.range(of: function, options: .backwards).location
            return text.substring(from: lead == NSNotFound ? 0 : lead)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Text to put into the spec, which defines something on a line of
    /// its own.
    struct Insert: Decodable, Equatable {
        var at: Int
        var text: String
        /// The name it defines, where that stands once the text is in.
        var name: Span

        /// The definition alone, such as `source aux = aux`.
        var written: String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// What the definition reads, as it is written: `aux`, or
        /// `aux.triangle`.
        var reference: String {
            written.components(separatedBy: " = ").last ?? written
        }
    }

    /// A stream there is to read, with the definitions that make it a
    /// source.
    struct Readable: Decodable, Equatable, Identifiable {
        struct Column: Decodable, Equatable, Identifiable {
            var name: String
            var unit: String
            /// The definition that reads this column alone.
            var one: Insert

            var id: String { name }
        }

        /// How a source names it: its name, or its path where several
        /// sensors have a stream of that name.
        var stream: String
        /// Where its sensor is, as `/0`.
        var route: String
        /// It in words, such as `500 Hz · 2 ch · V`.
        var signal: String
        /// The definition that reads every column of it.
        var all: Insert
        var columns: [Column]

        var id: String { "\(route) \(stream)" }
    }

    /// A function the text may call.
    struct Callable: Decodable, Equatable, Identifiable {
        var name: String
        /// How a call is written, defaults included.
        var usage: String
        /// What it gives, in a few words.
        var gives: String
        /// Whether it is piped onto one signal. The rest join several.
        var piped: Bool
        /// Whether a running graph can run it.
        var live: Bool

        var id: String { name }
    }

    struct Node: Decodable, Equatable, Identifiable {
        var id: String
        /// `source`, `function`, `operator`, `select` or `output`.
        var kind: String
        var title: String
        var detail: String
        var name: String?
        var inputs: [String]
        var signal: String
        var rate: Double
        var channels: [String]
        var runs: Bool
        /// All of the text that makes the node, inputs included.
        var range: Span
        /// The text that is this node and no other.
        var focus: Span
        /// The text to delete to take a piped stage out.
        var remove: Span?
        /// Where a stage may be piped on after it.
        var append: Int?
        var stages: [Stage]
        /// Where an output that begins with it goes. Only a source has
        /// one, since nothing is piped onto a source where it is defined.
        var start: Int?
        /// The outputs that may be started there, each a whole definition.
        var starts: [Stage]

        /// What can be added from this node: stages piped on after it,
        /// or for a source, outputs that begin with it.
        var offered: [Stage] { stages.isEmpty ? starts : stages }

        /// Whether what it offers is a new output and not a stage piped on.
        var startsOutput: Bool { stages.isEmpty && !starts.isEmpty }

        /// What to call it where a line names it: its own name if the text
        /// gives it one, and otherwise how it is written.
        var label: String {
            name ?? (detail.isEmpty ? title : "\(title)(\(detail))")
        }
    }

    struct Param: Decodable, Equatable, Identifiable {
        var name: String
        var unit: String
        var value: Double
        var low: Double?
        var high: Double?
        var range: Span
        /// The digits of the value: what to replace to set it.
        var digits: Span

        var id: String { name }
    }

    var ok: Bool
    var marks: [Mark]
    var problems: [Problem]
    var nodes: [Node]
    var params: [Param]
    /// The streams there are to read. Empty with no sensor to ask.
    var streams: [Readable]
    /// Every function the text may call.
    var functions: [Callable]

    static let empty = SignalGraphOutline(
        ok: true, marks: [], problems: [], nodes: [], params: [], streams: [], functions: []
    )

    /// Reads `text` against the streams there are to read, so that a source
    /// need only name its stream. With none given there is no device to
    /// ask, and a source states its own rate and channels. Empty where the
    /// Rust core is not there to read it.
    static func read(_ text: String, streams: [KnownStream]? = nil) -> SignalGraphOutline {
        let listed = streams
            .flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) }
        guard let json = RustRuntime.specOutlineJSON(text, streams: listed),
              let outline = try? JSONDecoder().decode(SignalGraphOutline.self, from: json) else {
            return .empty
        }
        return outline
    }

    /// A stream a source may name, as its sensor describes it.
    struct KnownStream: Encodable, Hashable {
        struct Column: Encodable, Hashable {
            var name: String
            var unit: String
        }

        /// Where the sensor is, as `/0`.
        var route: String
        var name: String
        /// Samples per second.
        var rate: Double
        var columns: [Column]
    }

    /// The streams of `devices` that a graph may read, leaving out the
    /// device at `graphRoute`, which is the graph's own outputs. Nil when
    /// there are none, as before a sensor has described itself.
    static func knownStreams(of devices: [DeviceInfo], besides graphRoute: String?) -> [KnownStream]? {
        let streams = devices
            .filter { $0.route != graphRoute }
            .flatMap { device in
                device.streams
                    .filter { $0.effectiveSamplingRate > 0 && !$0.columns.isEmpty }
                    .map { stream in
                        KnownStream(
                            route: device.route,
                            name: stream.name,
                            rate: stream.effectiveSamplingRate,
                            columns: stream.columns.map { .init(name: $0.name, unit: $0.units) }
                        )
                    }
            }
        return streams.isEmpty ? nil : streams
    }

    /// The node a caret or a selection is in: the smallest whose own text
    /// holds it, or failing that the smallest it is part of.
    func node(at selection: NSRange) -> Node? {
        let own = nodes
            .filter { $0.focus.contains(selection) }
            .min { $0.focus.length < $1.focus.length }
        if let own {
            return own
        }
        return nodes
            .filter { $0.range.contains(selection) }
            .min { $0.range.length < $1.range.length }
    }

    /// Whether the text computes anything. One with no outputs checks, and
    /// yet is no graph: a running one will not take it.
    var hasOutputs: Bool {
        nodes.contains { $0.kind == "output" }
    }

    func node(id: String?) -> Node? {
        guard let id else { return nil }
        return nodes.first { $0.id == id }
    }

    /// The nodes the text has something to say about: for each problem,
    /// the one node its place is in, and not the nodes built on that one.
    var flagged: Set<String> {
        Set(problems.compactMap { node(at: $0.range.nsRange)?.id })
    }
}

// MARK: - Model

/// What the editor asks of its text view. Edits go through the view so that
/// they land in its undo history: a canvas gesture and a keystroke are then
/// undone the same way, in the order they were made.
@MainActor
protocol SignalGraphTextPort: AnyObject {
    func replace(_ range: NSRange, with text: String, selecting: NSRange?)
    func setText(_ text: String)
    func reveal(_ range: NSRange)
    func restyle()
}

/// A signal graph being edited: its text, what the text describes, and the
/// running graph it is put to.
///
/// The text is the only state. The canvas draws what the text says, and
/// every gesture on it is a splice of the text between offsets the outline
/// hands out. Nothing is ever written back from the graph.
@MainActor
@Observable
final class SignalGraphEditorModel {
    /// How things stand between the text here and the graph that is running.
    enum Link: Equatable {
        /// No graph is running in this session, and none is asked for.
        case offline
        /// A graph has been asked for and is not up yet.
        case waiting(BridgeClient.SignalGraphWait)
        /// The graph is running this text.
        case running
        /// The text here has changes the graph has not been given.
        case edited
        case applying
        /// The graph was given the text and would not take it.
        case refused
        case failed(String)
    }

    private(set) var text: String
    private(set) var outline: SignalGraphOutline
    /// The outline of the last text that checked. The canvas draws this
    /// one, so that the graph does not fall apart at every keystroke that
    /// leaves a call half written.
    private(set) var drawn: SignalGraphOutline
    private(set) var selectedNodeID: String?
    private(set) var link: Link = .offline
    /// The text the graph is running, as last read from it or put to it.
    private(set) var runningText: String?

    let bridge: BridgeClient
    @ObservationIgnored weak var port: SignalGraphTextPort?

    @ObservationIgnored private var applyTask: Task<Void, Never>?
    private var isApplying = false
    /// Whether the text has been changed here since it was last the
    /// session's. A graph that comes up with another text does not replace
    /// one that has.
    private var isEdited = false
    /// Whether the text the editor opened with has been given to the
    /// session, which happens once, when the editor first learns how the
    /// session stands.
    private var hasOpened = false
    /// The device's log messages already seen when the last text was put to
    /// it, so that what it says about that text can be told from the rest.
    private var logSeen: Set<UUID> = []
    /// Set while the text view's selection is being moved to a node, or
    /// moves because of a splice, so that the move does not pick a node of
    /// its own.
    @ObservationIgnored private var isRevealing = false

    init(bridge: BridgeClient) {
        self.bridge = bridge
        // What is running, or what was last written here and not run, or
        // failing both a text to begin from.
        let text = bridge.signalGraph?.text
            ?? bridge.signalGraphDraft
            ?? Self.starterText(for: bridge.devices)
        self.text = text
        let outline = SignalGraphOutline.read(
            text,
            streams: SignalGraphOutline.knownStreams(of: bridge.devices, besides: bridge.signalGraphRoute)
        )
        self.outline = outline
        drawn = outline
    }

    /// Whether the graph drawn is of an earlier text, the one here having
    /// errors.
    var drawnIsStale: Bool {
        !outline.ok
    }

    /// The sensors' streams, which is where a source finds the rate,
    /// channels and units it does not state.
    private var knownStreams: [SignalGraphOutline.KnownStream]? {
        SignalGraphOutline.knownStreams(of: bridge.devices, besides: bridge.signalGraphRoute)
    }

    var selectedNode: SignalGraphOutline.Node? {
        drawnIsStale ? nil : outline.node(id: selectedNodeID)
    }

    /// The route of the running graph, if there is one.
    var route: String? {
        bridge.signalGraphRoute
    }

    var hasChanges: Bool {
        runningText.map { $0 != text } ?? true
    }

    /// What the running graph has said since the last text was put to it:
    /// why it refused one, or what it found the sensors to be. It arrives
    /// when it will, after the text that provoked it was taken; read from
    /// the bridge's log, this changes for whoever shows it when that does.
    var deviceMessages: [LogMessage] {
        guard let route else { return [] }
        // It also notes every text it takes and every param set. Those are
        // not news here.
        return bridge.logMessages.filter {
            $0.route == route && $0.isProblem && !logSeen.contains($0.id)
        }
    }

    // MARK: Text

    /// The text view's text changed, by typing or by a splice made through it.
    func textDidChange(_ newText: String) {
        guard newText != text else { return }
        text = newText
        // Kept with the session, so that a text that is not running is
        // still here when the editor is opened again.
        bridge.signalGraphDraft = newText
        outline = SignalGraphOutline.read(newText, streams: knownStreams)
        if outline.ok {
            drawn = outline
        }
        if outline.node(id: selectedNodeID) == nil {
            selectedNodeID = nil
        }
        port?.restyle()
        isEdited = true
        noteEdited()
        scheduleApply(after: Self.pause)
    }

    /// How long the text is left alone after a keystroke before it is
    /// applied, so that a line is not run at every moment it happens to
    /// check on the way to being written.
    private static let pause: Duration = .milliseconds(700)

    func selectionDidChange(_ selection: NSRange) {
        guard !isRevealing else { return }
        let id = outline.node(at: selection)?.id
        guard id != selectedNodeID else { return }
        selectedNodeID = id
        port?.restyle()
    }

    /// Replaces a stretch of the text, through the text view when there is
    /// one, so that the change can be undone there.
    private func splice(_ range: NSRange, with replacement: String, selecting: NSRange? = nil) {
        if let port {
            // The caret moves with the edit. That is not the user going
            // to look at another node.
            isRevealing = true
            port.replace(range, with: replacement, selecting: selecting)
            isRevealing = false
            return
        }
        let edited = NSMutableString(string: text)
        let location = min(range.location, edited.length)
        let length = min(range.length, edited.length - location)
        edited.replaceCharacters(in: NSRange(location: location, length: length), with: replacement)
        textDidChange(edited as String)
    }

    /// Replaces the whole text with one that came from elsewhere: the
    /// running graph, or a file. Not an edit, so not undoable.
    private func load(_ newText: String) {
        guard newText != text else { return }
        text = newText
        isEdited = false
        bridge.signalGraphDraft = newText
        outline = SignalGraphOutline.read(newText, streams: knownStreams)
        drawn = outline
        selectedNodeID = nil
        port?.setText(newText)
        port?.restyle()
    }

    // MARK: Canvas gestures

    func select(_ node: SignalGraphOutline.Node?) {
        selectedNodeID = node?.id
        port?.restyle()
        guard let node else { return }
        isRevealing = true
        port?.reveal(node.focus.nsRange)
        isRevealing = false
    }

    func reveal(_ range: SignalGraphOutline.Span) {
        port?.reveal(range.nsRange)
    }

    /// Selects the place a line and column name, as the device's log does.
    func reveal(line: Int, column: Int) {
        let lines = text.components(separatedBy: "\n")
        guard line >= 1, line <= lines.count else { return }
        let before = lines[..<(line - 1)].reduce(0) { $0 + ($1 as NSString).length + 1 }
        let text = lines[line - 1]
        let index = text.index(text.startIndex, offsetBy: max(0, column - 1), limitedBy: text.endIndex)
            ?? text.endIndex
        let offset = before + text[..<index].utf16.count
        port?.reveal(NSRange(location: offset, length: 0))
    }

    /// Sets a param by replacing its digits.
    func setParam(named name: String, to value: Double) {
        guard let param = outline.params.first(where: { $0.name == name }),
              param.value != value else {
            return
        }
        splice(param.digits.nsRange, with: Self.written(value))
        scheduleApply(after: .milliseconds(40))
    }

    /// Takes a piped stage out by deleting its text.
    func remove(_ node: SignalGraphOutline.Node) {
        guard let remove = node.remove else { return }
        splice(remove.nsRange, with: "", selecting: NSRange(location: remove.start, length: 0))
        // The nodes after it have moved up; what was selected is gone.
        selectedNodeID = nil
        port?.restyle()
        scheduleApply(after: .milliseconds(40))
    }

    /// Pipes a stage on after a node by inserting its text there. A source
    /// has nowhere to pipe one, so for a source the text is a whole output
    /// that begins with it, and goes at the end.
    func append(_ stage: SignalGraphOutline.Stage, after node: SignalGraphOutline.Node) {
        guard let at = node.append ?? node.start else { return }
        // The text opens with a pipe, or with the output's definition.
        // Select the call that ends it, which is what there is to edit next.
        let lead = (stage.text as NSString).range(of: stage.function, options: .backwards).location
        let call = NSRange(
            location: at + (lead == NSNotFound ? 0 : lead),
            length: (stage.call as NSString).length
        )
        splice(NSRange(location: at, length: 0), with: stage.text, selecting: call)
        selectedNodeID = outline.node(at: call)?.id
        port?.restyle()
        scheduleApply(after: .milliseconds(40))
    }

    /// Puts a definition into the text, and selects the name it was given
    /// so that it can be typed over.
    func insert(_ definition: SignalGraphOutline.Insert) {
        let name = definition.name.nsRange
        splice(NSRange(location: definition.at, length: 0), with: definition.text, selecting: name)
        selectedNodeID = outline.node(at: name)?.id
        port?.restyle()
        scheduleApply(after: .milliseconds(40))
    }

    /// The node a function chosen from the toolbar is added to: the one
    /// selected, if anything can be added there, and otherwise the end of
    /// the last pipeline written, or failing that the last source.
    var stageTarget: SignalGraphOutline.Node? {
        guard outline.ok else { return nil }
        if let selected = selectedNode, !selected.offered.isEmpty {
            return selected
        }
        let piped = outline.nodes.filter { !$0.stages.isEmpty }
        let last = piped.compactMap(\.append).max()
        // An output and the stage that ends it share a place. The output
        // is the one with a name to go by.
        return piped.last { $0.append == last && $0.kind == "output" }
            ?? piped.last { $0.append == last }
            ?? outline.nodes.last { !$0.starts.isEmpty }
    }

    // MARK: The running graph

    /// Takes up with the session as it is now: reads the running graph's
    /// text if one is running, and takes it when there are no edits here to
    /// lose.
    func refresh() async {
        let opening = !hasOpened
        hasOpened = true
        guard let route else {
            runningText = nil
            link = standing
            // The text the editor opens with is what the session computes,
            // like any text after it. Only one the user has written can be
            // here to run, one whose graph was removed from the Device menu
            // among them: the example to begin from is commented out.
            if opening, bridge.signalGraph == nil, outline.ok, outline.hasOutputs {
                offer()
            }
            return
        }
        guard !isApplying else { return }
        do {
            let running = try await bridge.readSignalGraphText(route: route)
            // A graph that has just come up may have started from a text
            // since overtaken: it is asked for after a pause in the typing
            // and takes a moment to arrive. The text here is then the one
            // meant, and the graph is brought to it.
            let arrived = runningText == nil
            let wasClean = runningText.map { $0 == text } ?? !isEdited
            runningText = running
            if wasClean {
                load(running)
            }
            if link != .refused {
                link = running == text ? .running : .edited
            }
            if arrived, running != text {
                scheduleApply(after: .milliseconds(40))
            }
        } catch {
            link = .failed(error.localizedDescription)
        }
    }

    /// Discards the edits here for the text the graph is running.
    func revert() {
        guard let runningText else { return }
        applyTask?.cancel()
        load(runningText)
        link = .running
    }

    /// Replaces the text with a file's.
    func open(_ newText: String) {
        load(newText)
        isEdited = true
        noteEdited()
        scheduleApply(after: .milliseconds(50))
    }

    /// How things stand with no graph running: one asked for is on its
    /// way, or waits for what it needs.
    private var standing: Link {
        bridge.signalGraphWait.map(Link.waiting) ?? .offline
    }

    /// Gives the session the text while no graph is running. One with an
    /// output asks for a graph, which reconnects the session to mount the
    /// outputs beside the sensors. One with none is no graph, and takes
    /// back one that was asked for and has not come up.
    private func offer() {
        if outline.hasOutputs {
            bridge.offerSignalGraph(text: text)
        } else if bridge.signalGraph != nil {
            bridge.forgetSignalGraph()
        }
        link = standing
    }

    private func noteEdited() {
        guard !isApplying else { return }
        guard route != nil else {
            // A text that will ask for a graph when the pause is over.
            link = outline.ok && outline.hasOutputs ? .edited : standing
            return
        }
        link = hasChanges ? .edited : .running
    }

    /// How long a text that has lost its outputs is left before the graph
    /// is taken away. Longer than the pause after a keystroke: the session
    /// reconnects, and an output cut to be pasted elsewhere should not
    /// cost that twice.
    private static let stopPause: Duration = .seconds(2)

    private func scheduleApply(after delay: Duration) {
        applyTask?.cancel()
        let stops = route != nil && outline.ok && !outline.hasOutputs
        let delay = stops ? max(delay, Self.stopPause) : delay
        applyTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.apply()
        }
    }

    /// Makes the text what the session computes. There is nothing to press
    /// for this: it follows every change to the text, after a pause.
    private func apply() async {
        // A text that does not check is not sent: the graph would refuse it
        // for the reasons already shown here.
        guard outline.ok, !isApplying else { return }
        guard let route else {
            offer()
            return
        }
        guard outline.hasOutputs else {
            // A text that computes nothing is no graph, and a running one
            // refuses it. The graph is taken away, which reconnects the
            // session as starting it did.
            bridge.setSignalGraph(nil)
            return
        }
        guard hasChanges else { return }
        isApplying = true
        link = .applying
        let sent = text
        logSeen = Set(bridge.logMessages.map(\.id))
        do {
            try await bridge.writeSignalGraphText(sent, route: route)
            runningText = sent
            link = .running
        } catch RawRpcError.failed(_, let code) where code != nil {
            // The device answered, and the answer was no. Why is in its log.
            link = .refused
        } catch {
            link = .failed(error.localizedDescription)
        }
        isApplying = false
        if text != sent {
            noteEdited()
            scheduleApply(after: .milliseconds(40))
        }
    }

    // MARK: Writing

    /// A number as a spec writes it: plain digits, a point for the decimal
    /// mark whatever the locale, and no more of them than a slider means.
    static func written(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        let style = FloatingPointFormatStyle<Double>.number
            .precision(.significantDigits(1...6))
            .grouping(.never)
            .locale(Locale(identifier: "en_US_POSIX"))
        return value.formatted(style)
    }

    /// A text to begin from when the session has no graph: an example over
    /// its first stream, a source and one output, with every line commented
    /// out. The editor runs the text it is given, and an example is not
    /// something anyone asked to have computed. Taking the marks off runs
    /// it. The source names its stream and no more, since the sensor says
    /// the rest. Nothing else is said in it: the toolbar says what there is
    /// to read and to call.
    static func starterText(for devices: [DeviceInfo]) -> String {
        example(for: devices)
            .split(separator: "\n")
            .map { "# \($0)\n" }
            .joined()
    }

    private static func example(for devices: [DeviceInfo]) -> String {
        let plain = /[A-Za-z_][A-Za-z0-9_]*/
        for device in devices {
            for stream in device.streams {
                guard !stream.columns.isEmpty,
                      stream.name.wholeMatch(of: plain) != nil,
                      stream.effectiveSamplingRate > 0 else {
                    continue
                }
                // By its name where one sensor has a stream of that name,
                // and by its path where several do.
                let shared = devices.filter { other in
                    other.streams.contains { $0.name == stream.name }
                }.count > 1
                let route = device.route == "/" ? "" : device.route
                let named = shared ? "\(route)/\(stream.name)" : stream.name
                let edge = written(max(stream.effectiveSamplingRate / 20, 0.001))
                return """
                source a = \(named)
                param edge : Hz = \(edge) [\(written(stream.effectiveSamplingRate / 1000)) .. \(written(stream.effectiveSamplingRate / 2.5))]
                out smooth = a | lowpass(edge)
                """
            }
        }
        // No sensor has described a stream, so there is nothing to ask and
        // the source says what it reads.
        return """
        source a = /0/field @rate(1000) @channels(x, y, z) @unit(nT)
        param edge : Hz = 50 [1 .. 400]
        out smooth = a | lowpass(edge)
        """
    }
}

// MARK: - Window

/// What opens an editor window: the document whose signal graph it edits.
struct SignalGraphEditorDescriptor: Hashable, Codable {
    var sessionID: UUID
}

/// The editor's scene. It finds its document's bridge by session, as a
/// popped-out plot does.
struct SignalGraphEditorScene: View {
    let descriptor: SignalGraphEditorDescriptor
    @Environment(\.dismissWindow) private var dismissWindow
    #if os(iOS)
    /// Whether this is the only window the app has, so that it cannot
    /// close itself in favour of another.
    @State private var isStranded = false
    #endif

    var body: some View {
        if let bridge = BridgeSessionRegistry.shared.bridge(for: descriptor.sessionID) {
            SignalGraphEditorView(bridge: bridge)
        } else {
            // A window the system brought back after its document closed. A
            // session is new at every launch, so the document will not come
            // back to it.
            #if os(iOS)
            // iPad restores every window of the last run and cannot be told
            // to leave this one out, so the window closes itself and shows
            // another of the app's. It says what it was only where it is
            // the last one, and closing it would leave the app.
            if isStranded {
                unavailable
            } else {
                Color.clear
                    .background(StaleWindowRetirer { isStranded = true })
            }
            #else
            unavailable
            #endif
        }
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label("Signal Graph Unavailable", systemImage: "point.3.connected.trianglepath.dotted")
        } description: {
            Text("The original document is no longer open.")
        } actions: {
            Button("Close") {
                dismissWindow()
            }
        }
    }
}

/// Opens a document's signal graph editor when its command is chosen: in a
/// window of its own where the platform has windows, so that the plots stay
/// in view while the graph is changed, and over the document where it has
/// not.
struct SignalGraphEditorOpener: View {
    let bridge: BridgeClient
    /// Whether a command posted from a menu is meant for this document.
    let receives: (Notification) -> Bool
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var showingSheet = false

    private static let sessionKey = "TwinleafSignalGraphSession"

    /// Asks for the editor of one document's signal graph, as a button in
    /// that document's window does. The menu bar asks by window, and where
    /// windows have no such name every document would answer, so the
    /// document is named too.
    @MainActor
    static func request(for bridge: BridgeClient, window: ObjectIdentifier?) {
        NotificationCenter.default.post(
            name: .editSignalGraph,
            object: window,
            userInfo: [sessionKey: bridge.sessionID]
        )
    }

    var body: some View {
        documentSceneNote
            .onReceive(NotificationCenter.default.publisher(for: .editSignalGraph)) { notification in
                if let asked = notification.userInfo?[Self.sessionKey] as? UUID {
                    guard asked == bridge.sessionID else { return }
                } else {
                    guard receives(notification) else { return }
                }
                // A recording being inspected has no sensors to compute from.
                guard !bridge.isInspectionMode else { return }
                if supportsMultipleWindows {
                    openWindow(value: SignalGraphEditorDescriptor(sessionID: bridge.sessionID))
                } else {
                    showingSheet = true
                }
            }
            .sheet(isPresented: $showingSheet) {
                SignalGraphEditorView(bridge: bridge) {
                    showingSheet = false
                }
            }
    }

    /// Notes which scene shows the document, where the editor's window
    /// covers it and has to be able to hand the screen back.
    @ViewBuilder
    private var documentSceneNote: some View {
        #if os(iOS)
        DocumentSceneNote(sessionID: bridge.sessionID)
        #else
        Color.clear
        #endif
    }
}

#if os(iOS)
/// The scene each document is shown in. On iPad an editor in a window of
/// its own may fill the screen, and goes back to its document through this.
@MainActor
enum DocumentScenes {
    /// By session, the persistent identifier of the scene's session.
    private static var scenes: [UUID: String] = [:]

    static func note(_ scene: UIWindowScene, for sessionID: UUID) {
        scenes[sessionID] = scene.session.persistentIdentifier
    }

    /// Brings the document's window to the front. False if it has none
    /// that is still open.
    static func activate(for sessionID: UUID) -> Bool {
        guard let identifier = scenes[sessionID],
              let session = UIApplication.shared.openSessions.first(where: {
                  $0.persistentIdentifier == identifier
              }) else {
            return false
        }
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session))
        return true
    }

    /// The sessions of windows that are closing themselves.
    private static var retiring: Set<String> = []

    /// Closes a window that has lost its document and shows another of the
    /// app's windows in its place. False if the app has no other, and the
    /// window is left as it is.
    static func retire(_ scene: UIWindowScene) -> Bool {
        let application = UIApplication.shared
        let stale = scene.session
        if retiring.contains(stale.persistentIdentifier) {
            return true
        }
        let others = application.openSessions.filter {
            $0 != stale && !retiring.contains($0.persistentIdentifier)
        }
        // One already on screen is the least surprising to be left with.
        let shown = others.first { $0.scene?.activationState == .foregroundActive }
            ?? others.first { $0.scene?.activationState == .foregroundInactive }
        guard let other = shown ?? others.first(where: { $0.scene != nil }) ?? others.first else {
            return false
        }
        retiring.insert(stale.persistentIdentifier)
        application.activateSceneSession(for: UISceneSessionActivationRequest(session: other))
        Task { @MainActor in
            // Closing the window in front before another has come forward
            // leaves the app for the Home Screen.
            for _ in 0..<40 where other.scene?.activationState != .foregroundActive {
                try? await Task.sleep(for: .milliseconds(50))
            }
            application.requestSceneSessionDestruction(stale, options: nil, errorHandler: nil)
        }
        return true
    }
}

/// Sits in a window that has lost its document and closes it. A popped-out
/// plot's window uses it as the editor's does.
struct StaleWindowRetirer: UIViewRepresentable {
    /// Called where the window is the app's last and stays.
    let stranded: () -> Void

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.stranded = stranded
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.stranded = stranded
    }

    final class Probe: UIView {
        var stranded: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window?.windowScene != nil else { return }
            // Not within the update that put the view in its window.
            Task { @MainActor [weak self] in
                guard let self, let scene = self.window?.windowScene else { return }
                if !DocumentScenes.retire(scene) {
                    self.stranded?()
                }
            }
        }
    }
}

/// Sits in a document's window and says which scene that is.
private struct DocumentSceneNote: UIViewRepresentable {
    let sessionID: UUID

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.sessionID = sessionID
        probe.isUserInteractionEnabled = false
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.sessionID = sessionID
        probe.note()
    }

    final class Probe: UIView {
        var sessionID: UUID?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            note()
        }

        func note() {
            guard let sessionID, let scene = window?.windowScene else { return }
            DocumentScenes.note(scene, for: sessionID)
        }
    }
}
#endif

/// Text on one side, the graph it describes on the other.
struct SignalGraphEditorView: View {
    let bridge: BridgeClient
    /// Closes the editor, where it is shown over its document.
    var done: (() -> Void)?
    /// Made as the editor appears and not as an initial value: that would
    /// read the text again every time this view is made.
    @State private var model: SignalGraphEditorModel?

    var body: some View {
        ZStack {
            if let model {
                SignalGraphEditorContent(bridge: bridge, done: done, model: model)
            }
        }
        .onAppear {
            if model == nil {
                model = SignalGraphEditorModel(bridge: bridge)
            }
        }
    }
}

private struct SignalGraphEditorContent: View {
    let bridge: BridgeClient
    var done: (() -> Void)?
    let model: SignalGraphEditorModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var compactPane = CompactPane.text
    @State private var showingOpenPanel = false
    @State private var showingSavePanel = false

    private enum CompactPane: String, CaseIterable, Identifiable {
        case text = "Text"
        case graph = "Graph"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            panes
                .navigationTitle(bridge.signalGraph?.name ?? "Signal Graph")
                #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    #if os(iOS)
                    // In a window of its own the editor may cover its
                    // document, and nothing else on screen leads back.
                    if done == nil {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: returnToDocument) {
                                HStack(spacing: 3) {
                                    Image(systemName: "chevron.backward")
                                        .fontWeight(.semibold)
                                    Text("Back")
                                }
                            }
                            .accessibilityLabel("Back to Document")
                            .help("Go back to the document. The editor stays open behind it")
                        }
                    }
                    #endif
                    SignalGraphEditorToolbar(
                        model: model,
                        // Where there is room, the menus that say what
                        // there is to add are spelt out.
                        titled: horizontalSizeClass != .compact,
                        showingOpenPanel: $showingOpenPanel,
                        showingSavePanel: $showingSavePanel
                    )
                    if let done {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done", action: done)
                        }
                    }
                }
        }
        .fileImporter(
            isPresented: $showingOpenPanel,
            allowedContentTypes: SignalGraphFile.contentTypes
        ) { result in
            openFile(result)
        }
        .background {
            // On a view of its own: two file panels on one view do not both
            // present.
            Color.clear.fileExporter(
                isPresented: $showingSavePanel,
                document: SignalGraphTextFile(text: model.text),
                contentType: .plainText,
                defaultFilename: bridge.signalGraph?.name ?? "graph.tsl"
            ) { _ in }
        }
        // The graph appears, goes, or is changed from elsewhere: a slider
        // in the main window sets a param by rewriting the same text.
        .task(id: bridge.signalGraphRoute) {
            await model.refresh()
        }
        .onChange(of: bridge.rpcValueChangeToken) {
            Task { await model.refresh() }
        }
    }

    @ViewBuilder
    private var panes: some View {
        #if os(macOS)
        HSplitView {
            SignalGraphTextPane(model: model)
                .frame(minWidth: 320, idealWidth: 480)
            SignalGraphCanvasPane(model: model)
                .frame(minWidth: 360, idealWidth: 620)
        }
        .frame(minWidth: 760, minHeight: 420)
        #else
        if horizontalSizeClass == .compact {
            VStack(spacing: 0) {
                Picker("Pane", selection: $compactPane) {
                    ForEach(CompactPane.allCases) { pane in
                        Text(pane.rawValue).tag(pane)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                // Both stay alive, so that the text view keeps its undo
                // history while the graph is looked at.
                ZStack {
                    SignalGraphTextPane(model: model)
                        .opacity(compactPane == .text ? 1 : 0)
                        .allowsHitTesting(compactPane == .text)
                    SignalGraphCanvasPane(model: model)
                        .opacity(compactPane == .graph ? 1 : 0)
                        .allowsHitTesting(compactPane == .graph)
                }
            }
        } else {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    SignalGraphTextPane(model: model)
                        .frame(width: geometry.size.width * 0.44)
                    Divider()
                    SignalGraphCanvasPane(model: model)
                }
            }
        }
        #endif
    }

    #if os(iOS)
    /// Brings the document's window forward. The editor is left open, so
    /// that a text not yet run is still here when it is come back to.
    private func returnToDocument() {
        if !DocumentScenes.activate(for: bridge.sessionID) {
            // The document has gone, and so has any use for its editor.
            dismissWindow()
        }
    }
    #endif

    private func openFile(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            model.open(text)
        }
    }
}

/// A signal graph's text as a file to save.
final class SignalGraphTextFile: WritableDocument, Sendable {
    static let writableContentTypes: [UTType] = [.plainText]

    let text: String

    init(text: String) {
        self.text = text
    }

    func writer(configuration: sending WriteConfiguration) -> sending FileWrapperDocumentWriter<String> {
        FileWrapperDocumentWriter(configuration) { text, _ in
            FileWrapper(regularFileWithContents: Data(text.utf8))
        }
    }

    func snapshot(contentType: UTType) async throws -> sending String {
        text
    }
}

private struct SignalGraphEditorToolbar: ToolbarContent {
    let model: SignalGraphEditorModel
    /// Whether the menus of what there is to add show their names.
    let titled: Bool
    @Binding var showingOpenPanel: Bool
    @Binding var showingSavePanel: Bool

    #if os(macOS)
    private let leading = ToolbarItemPlacement.navigation
    #else
    private let leading = ToolbarItemPlacement.topBarLeading
    #endif

    var body: some ToolbarContent {
        // What there is to build a graph from, where it is seen first.
        ToolbarItemGroup(placement: leading) {
            SignalGraphSourcesMenu(model: model, titled: titled)
            SignalGraphFunctionsMenu(model: model, titled: titled)
        }
        ToolbarItem(placement: .principal) {
            SignalGraphStatusButton(model: model)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            // Nothing here starts, stops or applies. The text is what the
            // session computes, a pause after it was last changed.
            Button {
                model.revert()
            } label: {
                Label("Revert", systemImage: "arrow.uturn.backward")
            }
            .disabled(model.runningText == nil || !model.hasChanges)
            .help("Go back to the text the graph is running")

            Menu {
                Button("Open...") { showingOpenPanel = true }
                Button("Save As...") { showingSavePanel = true }
            } label: {
                Label("File", systemImage: "doc")
            }
        }
    }
}

/// The sensors' streams, each with its columns. Choosing one writes the
/// source that reads it.
///
/// The list is flat, a section to a stream. A menu within the menu would
/// be tidier, but the menu is rebuilt whenever the outline is read
/// again, and a submenu that is rebuilt while it is open no longer acts
/// when one of its items is chosen.
private struct SignalGraphSourcesMenu: View {
    let model: SignalGraphEditorModel
    let titled: Bool

    var body: some View {
        let streams = model.outline.streams
        let sensors = Set(streams.map(\.route)).count
        Menu {
            if streams.isEmpty {
                Section("No sensor has described its streams") {}
            }
            ForEach(streams) { stream in
                // The sensor is named only where there is more than one.
                Section(sensors > 1 ? "Sensor \(stream.route) · \(stream.signal)" : stream.signal) {
                    Button {
                        model.insert(stream.all)
                    } label: {
                        Text(stream.stream)
                        Text(stream.columns.count == 1 ? "The whole stream" : "All \(stream.columns.count) columns")
                    }
                    ForEach(stream.columns) { column in
                        Button {
                            model.insert(column.one)
                        } label: {
                            Text(column.one.reference)
                            Text(column.unit.isEmpty ? "One column" : "One column, in \(column.unit)")
                        }
                    }
                }
            }
        } label: {
            SignalGraphToolbarMenuLabel(title: "Sources", systemImage: "waveform", titled: titled)
        }
        .help("Read one of the sensors' streams, or one column of it")
    }
}

/// The functions there are. Those that can be piped onto the node at hand
/// are written to suit it, and choosing one puts it in. The rest are listed
/// as they are called, to be written in the text.
private struct SignalGraphFunctionsMenu: View {
    let model: SignalGraphEditorModel
    let titled: Bool

    var body: some View {
        let functions = model.outline.functions
        let target = model.stageTarget
        let offered = target?.offered ?? []
        let rest = functions.filter { function in
            !offered.contains { $0.function == function.name }
        }
        Menu {
            if let target, !offered.isEmpty {
                Section(target.startsOutput ? "New Output from \(target.label)" : "Pipe onto \(target.label)") {
                    ForEach(offered) { stage in
                        Button {
                            model.append(stage, after: target)
                        } label: {
                            Text(stage.call)
                            Text(functions.first { $0.name == stage.function }?.gives ?? "")
                        }
                    }
                }
            }
            if !rest.isEmpty {
                Section(restTitle(offering: !offered.isEmpty)) {
                    ForEach(rest) { function in
                        Button {} label: {
                            Text(function.usage)
                            Text(function.live ? function.gives : "\(function.gives). Over a recording.")
                        }
                        .disabled(true)
                    }
                }
            }
        } label: {
            SignalGraphToolbarMenuLabel(title: "Functions", systemImage: "function", titled: titled)
        }
        .help("Pipe a function onto the selected node, or see what there is to call")
    }

    /// What heads the functions that are only listed: why none can be put
    /// in, where none can.
    private func restTitle(offering: Bool) -> String {
        if offering {
            return "Written in the Text"
        }
        return model.outline.ok
            ? "Add a Source to Pipe a Function Onto"
            : "Functions, Once the Text Checks"
    }
}

/// A toolbar menu's symbol, with its name beside it where there is room.
/// A bar shows a label's symbol alone whatever its style, so the two are
/// set side by side here.
private struct SignalGraphToolbarMenuLabel: View {
    let title: String
    let systemImage: String
    let titled: Bool

    var body: some View {
        if titled {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                Text(title)
            }
            .accessibilityElement(children: .combine)
        } else {
            Label(title, systemImage: systemImage)
        }
    }
}

/// How the text here stands with the running graph, as the bar shows it:
/// a symbol, and the words for it when they are asked for.
private struct SignalGraphStatus: Equatable {
    /// What the symbol is saying, which is all its colour and movement go
    /// by. There are five things to tell apart at a glance, and the words
    /// tell the rest.
    enum Kind {
        /// Nothing runs, and nothing is on its way to.
        case idle
        /// The text is on its way to the graph. It gets there by itself.
        case working
        /// Something outside the editor has to happen first.
        case waiting
        case running
        case broken
    }

    let kind: Kind
    let title: String
    let detail: String

    var symbol: String {
        switch kind {
        case .idle: return "circle.dashed"
        case .working: return "progress.indicator"
        case .waiting: return "hourglass"
        case .running: return "checkmark.circle.fill"
        case .broken: return "exclamationmark.triangle.fill"
        }
    }

    /// The colour says whose move it is: nobody's while the text is on its
    /// way or there is nothing to run.
    var color: Color? {
        switch kind {
        case .idle: return .secondary
        case .working: return nil
        case .waiting: return .orange
        case .running: return .green
        case .broken: return .red
        }
    }
}

extension SignalGraphEditorModel {
    fileprivate var status: SignalGraphStatus {
        let errors = outline.problems.filter(\.isError).count
        if errors > 0 {
            return SignalGraphStatus(
                kind: .broken,
                title: errors == 1 ? "1 Error" : "\(errors) Errors",
                // With no graph running there may still be one waiting to,
                // on the last text that checked.
                detail: route == nil
                    ? "The text is applied once it checks."
                    : "The graph goes on running the last text that checked."
            )
        }
        // The graph took the text and then found fault with it: the sensors
        // are not what the text says they are.
        if link == .running, !deviceMessages.isEmpty {
            return SignalGraphStatus(
                kind: .broken,
                title: "Problem Reported by the Graph",
                detail: "The graph took this text and found fault with it. What it said is under the text."
            )
        }
        switch link {
        case .offline:
            // A text with no outputs checks, and is no graph.
            guard outline.hasOutputs else {
                return SignalGraphStatus(
                    kind: .idle,
                    title: "No Outputs",
                    detail: "A graph starts when the text has an output."
                )
            }
            // A text that would run and does not: the graph was removed
            // from the Device menu with the editor open. Opening the editor
            // again would run it.
            return SignalGraphStatus(
                kind: .idle,
                title: "Not Running",
                detail: "A graph starts when the text is next edited."
            )
        case .waiting(.starting):
            return SignalGraphStatus(
                kind: .working,
                title: "Starting",
                detail: "The session is reconnecting with the graph in it."
            )
        case .waiting(.sensor):
            return SignalGraphStatus(
                kind: .waiting,
                title: "Waiting for a Sensor",
                detail: "The graph runs when a sensor is connected."
            )
        case .waiting(.recording):
            return SignalGraphStatus(
                kind: .waiting,
                title: "Waiting for the Next Connection",
                detail: "Reconnecting now would restart the recording, so the graph runs from the next connection."
            )
        case .running:
            return SignalGraphStatus(
                kind: .running,
                title: "Running",
                detail: "The session is computing this text."
            )
        case .edited:
            return SignalGraphStatus(
                kind: .working,
                title: "Edited",
                detail: "The change is applied a moment after the last one."
            )
        case .applying:
            return SignalGraphStatus(
                kind: .working,
                title: "Applying",
                detail: "The graph is being given this text."
            )
        case .refused:
            return SignalGraphStatus(
                kind: .broken,
                title: "Refused by the Graph",
                detail: "The graph would not take this text. What it said is under the text."
            )
        case .failed(let message):
            return SignalGraphStatus(kind: .broken, title: "Failed", detail: message)
        }
    }
}

/// The status in the bar. It is a symbol alone, since the bar gives a
/// button its room and gives words in a view of one's own none. The words
/// are a click away, and are what a pointer resting on it is told.
private struct SignalGraphStatusButton: View {
    let model: SignalGraphEditorModel
    @State private var showingDetail = false

    var body: some View {
        let status = model.status
        Button {
            showingDetail = true
        } label: {
            Label {
                Text(status.title)
            } icon: {
                SignalGraphStatusSymbol(status: status)
            }
        }
        .labelStyle(.iconOnly)
        // A bar on iPad draws its symbols in the button's tint and no other
        // colour.
        .tint(status.color)
        .help(status.title)
        #if os(macOS)
        .popover(isPresented: $showingDetail, arrowEdge: .bottom) {
            SignalGraphStatusDetail(status: status)
        }
        #else
        // No edge is asked for here. From the middle of an iPad's bar an
        // arrow at the bottom is taken to be at the popover's own bottom,
        // which puts the popover above the bar and off the screen.
        .popover(isPresented: $showingDetail) {
            SignalGraphStatusDetail(status: status)
        }
        #endif
    }
}

/// The status in words: what it is, and what follows from it.
private struct SignalGraphStatusDetail: View {
    let status: SignalGraphStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(status.title)
                    .font(.headline)
            } icon: {
                SignalGraphStatusSymbol(status: status)
            }
            Text(status.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 280, alignment: .leading)
        .presentationCompactAdaptation(.popover)
    }
}

private struct SignalGraphStatusSymbol: View {
    let status: SignalGraphStatus

    var body: some View {
        Image(systemName: status.symbol)
            .symbolEffect(
                .variableColor.iterative,
                options: .repeat(.continuous),
                isActive: status.kind == .working
            )
            .foregroundStyle(status.color ?? .primary)
    }
}

// MARK: - Text pane

/// The text, and under it what is wrong with it.
struct SignalGraphTextPane: View {
    let model: SignalGraphEditorModel

    var body: some View {
        VStack(spacing: 0) {
            SignalGraphTextView(model: model)
            SignalGraphProblemList(model: model)
        }
    }
}

/// What is wrong with the text, as it reads here, and what the running
/// graph has had to say, which may know more: it has the sensors.
private struct SignalGraphProblemList: View {
    let model: SignalGraphEditorModel

    var body: some View {
        let problems = model.outline.problems
        let messages = model.deviceMessages.suffix(4)
        if !problems.isEmpty || !messages.isEmpty {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(problems) { problem in
                        SignalGraphProblemRow(problem: problem) {
                            model.reveal(problem.range)
                        }
                    }
                    ForEach(Array(messages)) { message in
                        SignalGraphDeviceMessageRow(message: message.message) { line, column in
                            model.reveal(line: line, column: column)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 170)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SignalGraphProblemRow: View {
    let problem: SignalGraphOutline.Problem
    let reveal: () -> Void

    var body: some View {
        Button(action: reveal) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: problem.isError ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(problem.isError ? .red : .yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.message)
                        .font(.callout)
                        .foregroundStyle(.primary)
                    ForEach(Array(problem.notes.enumerated()), id: \.offset) { _, note in
                        Text("\(note.kind): \(note.text)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Text("\(problem.line):\(problem.column)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(problem.rendered)
    }
}

/// Something the running graph logged. Where it names a place in the text,
/// as a refusal does, a click goes there.
private struct SignalGraphDeviceMessageRow: View {
    let message: String
    let reveal: (Int, Int) -> Void

    var body: some View {
        Button {
            if let place {
                reveal(place.line, place.column)
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "cpu")
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(12)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The first `--> dsp.spec:line:column` in the message.
    private var place: (line: Int, column: Int)? {
        guard let match = message.firstMatch(of: /--> [^:\s]+:(\d+):(\d+)/),
              let line = Int(match.1), let column = Int(match.2) else {
            return nil
        }
        return (line, column)
    }
}
