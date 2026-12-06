// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A document's log while the document is open: a file of its own in the
/// temporary directory, which the Rust core records into and reads back.
///
/// The log is never held in memory here. Opening a `.tio` copies the file to
/// this one and saving copies this one out, both away from the main actor,
/// and on a volume that can clone files neither moves any data.
struct TioLog: Sendable, Equatable {
    let temporaryURL: URL
    /// True for a log that was read from the document's file.
    let isLoadedFromFile: Bool
    /// How much the document's file held when it was read.
    let initialByteCount: Int

    /// A log for a document that has nothing in it yet. No file is made for
    /// it until something is recorded.
    init(isLoadedFromFile: Bool = false, initialByteCount: Int = 0) {
        temporaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.fileNamePrefix)\(UUID().uuidString)")
            .appendingPathExtension("tio")
        self.isLoadedFromFile = isLoadedFromFile
        self.initialByteCount = initialByteCount
    }

    /// True for a recording that was opened to be looked at, not added to.
    var shouldOpenForInspection: Bool {
        isLoadedFromFile && initialByteCount > 0
    }

    func ensureLogFile() {
        guard !FileManager.default.fileExists(atPath: temporaryURL.path) else { return }
        _ = FileManager.default.createFile(atPath: temporaryURL.path, contents: Data())
    }

    /// Size of the log on disk, or 0 when it does not exist. Reads the file
    /// attributes rather than the contents so this stays cheap for long
    /// recordings.
    var logByteCount: Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: temporaryURL.path)
        return (attributes?[.size] as? NSNumber)?.intValue ?? 0
    }

    func removeLogFile() {
        guard FileManager.default.fileExists(atPath: temporaryURL.path) else { return }
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    private static let fileNamePrefix = "Twinleaf-"

    /// Removes logs left by documents that never closed: the app was quit
    /// with them open, was killed, or crashed. A document that closes
    /// removes its own.
    ///
    /// Only logs untouched for a day go, so that a second copy of the app
    /// running beside this one keeps the logs of its open documents.
    static func removeAbandonedLogFiles(olderThan age: TimeInterval = 24 * 60 * 60) {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
        let cutoff = Date(timeIntervalSinceNow: -age)
        let files = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files
        where file.pathExtension == "tio" && file.lastPathComponent.hasPrefix(fileNamePrefix) {
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? fileManager.removeItem(at: file)
        }
    }
}

/// Opens a `.tio` file by copying it to a log of the document's own.
struct TioLogReader: DocumentReader {
    @concurrent
    func read(from source: sending URL, progress: consuming Subprogress) async throws -> sending TioLog {
        let isScoped = source.startAccessingSecurityScopedResource()
        defer {
            if isScoped { source.stopAccessingSecurityScopedResource() }
        }
        let byteCount = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let log = TioLog(isLoadedFromFile: true, initialByteCount: byteCount)
        // An empty file is a document nothing has been recorded into yet.
        // Its log is made when recording starts.
        if byteCount > 0 {
            try FileManager.default.copyItem(at: source, to: log.temporaryURL)
        }
        TwinleafConsole.debug("[Twinleaf] opened \(byteCount) byte(s) into \(log.temporaryURL.path)")
        return log
    }
}

/// Saves a document by copying its log out.
struct TioLogWriter: DocumentWriter {
    @concurrent
    func write(
        snapshot: sending TioLog,
        to destination: sending URL,
        previous: sending TioLog?,
        progress: consuming Subprogress
    ) async throws {
        let fileManager = FileManager.default
        let source = snapshot.temporaryURL
        TwinleafConsole.debug("[Twinleaf] saving \(snapshot.logByteCount) byte(s) from \(source.path)")

        // Nothing recorded: the document is an empty file.
        guard fileManager.fileExists(atPath: source.path) else {
            try Data().write(to: destination, options: .atomic)
            return
        }
        // On the Mac the destination is a new file beside the document,
        // which the system then moves into place.
        guard fileManager.fileExists(atPath: destination.path) else {
            try fileManager.copyItem(at: source, to: destination)
            return
        }
        // On iOS it is the document itself, and closing a log that was only
        // looked at saves it too. A file that already holds the log is left
        // as it is, with its date. Sizes are compared first: a log only
        // ever grows, so the contents are read only when nothing was added.
        let destinationSize = try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if destinationSize == snapshot.logByteCount,
           fileManager.contentsEqual(atPath: source.path, andPath: destination.path) {
            return
        }
        // Otherwise the copy is made beside it and
        // swapped in whole, so a copy that fails leaves the document as it
        // was, and the swap keeps what the file is tagged with.
        let scratchDirectory = try fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination,
            create: true
        )
        defer { try? fileManager.removeItem(at: scratchDirectory) }
        let scratch = scratchDirectory.appendingPathComponent(destination.lastPathComponent)
        try fileManager.copyItem(at: source, to: scratch)
        _ = try fileManager.replaceItemAt(destination, withItemAt: scratch)
    }
}

/// A `.tio` log open in a window: a recording in progress, or a saved one
/// being looked at.
///
/// The document is there before its log is. A file is read away from the
/// main actor, and until that is done, or it is settled that there is no
/// file to read, `log` is nil and the window shows nothing of the document.
@MainActor
@Observable
final class TioLogDocument: Document {
    nonisolated static var readableContentTypes: [UTType] { [.twinleafTIO] }
    nonisolated static var writableContentTypes: [UTType] { [.twinleafTIO] }

    /// The document's log, once it is known which it is: the one read from
    /// the file, or a new one for a document that has no file.
    private(set) var log: TioLog?

    @ObservationIgnored private let configuration: URLDocumentConfiguration

    /// Where the document is kept, once it is kept somewhere. It follows a
    /// rename and a save elsewhere.
    var fileURL: URL? { configuration.fileURL }

    init(configuration: URLDocumentConfiguration) {
        self.configuration = configuration
    }

    /// The log is the document's while it is open and nobody's after: what
    /// was to be kept of it has been saved to the document's file by now.
    isolated deinit {
        TwinleafConsole.debug("[Twinleaf] document closed, removing \(log?.temporaryURL.path ?? "no log")")
        log?.removeLogFile()
    }

    /// Settles what a document nothing was read into is: with no file to
    /// read it is a new one, and gets a new log. Asked once the window is
    /// up and not as the document is made, when the Mac may not yet have
    /// said where an existing document's file is.
    func startNewLogIfThereIsNoFile() {
        guard log == nil, !hasUnreadFile else { return }
        log = TioLog()
    }

    /// Whether there is a file whose contents have not arrived yet.
    private var hasUnreadFile: Bool {
        guard log == nil, let fileURL else { return false }
        return FileManager.default.fileExists(atPath: fileURL.path)
    }

    // MARK: Reading

    nonisolated func reader(configuration: sending ReadConfiguration) -> sending TioLogReader {
        TioLogReader()
    }

    func apply(snapshot: sending TioLog, previous: sending TioLog?) async throws {
        // A recording under way is the document, whatever its file has
        // become since: it is not given up for what was read again. A log
        // that was only being looked at, or has nothing in it, is.
        if let log, !log.shouldOpenForInspection, log.logByteCount > 0 {
            snapshot.removeLogFile()
            return
        }
        let replaced = log
        log = snapshot
        replaced?.removeLogFile()
    }

    // MARK: Writing

    nonisolated func writer(configuration: sending WriteConfiguration) -> sending TioLogWriter {
        TioLogWriter()
    }

    func snapshot(contentType: UTType) async throws -> sending TioLog {
        if let log {
            return log
        }
        // Asked before anything was read. On iOS and visionOS that is how a
        // new document's file comes to be: the document is made for a file
        // that is not there yet and is at once asked what to put in it. A
        // file that is there and not read yet is never written over.
        if hasUnreadFile {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedFailureReasonErrorKey: "The log has not finished opening.",
            ])
        }
        let log = TioLog()
        self.log = log
        return log
    }
}
