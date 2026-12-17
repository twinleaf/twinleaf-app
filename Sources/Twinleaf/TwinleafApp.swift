// SPDX-License-Identifier: Apache-2.0

import Foundation
import SwiftUI
import TipKit

#if os(macOS)
import AppKit
#endif

@main
struct TwinleafApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(TwinleafAppDelegate.self) private var appDelegate
    #endif

    init() {
        try? Tips.configure()
        SettingsSync.shared.start()
        Task.detached(priority: .utility) {
            TioLog.removeAbandonedLogFiles()
        }
    }

    var body: some Scene {
        #if os(macOS)
        DocumentGroup { document in
            DocumentWindow(document: document)
        } makeDocument: { configuration, _ in
            TioLogDocument(configuration: configuration)
        }
        .commands {
            TwinleafCommands()
        }
        .defaultLaunchBehavior(.suppressed)
        // A document's signal graph editor. Opened from its document and of
        // no use without it, so it neither opens at launch nor comes back.
        WindowGroup("Signal Graph", for: SignalGraphEditorDescriptor.self) { $descriptor in
            if let descriptor {
                SignalGraphEditorScene(descriptor: descriptor)
            }
        }
        .defaultSize(width: 1120, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        #else
        DocumentGroup { document in
            DocumentWindow(document: document)
        } makeDocument: { configuration, _ in
            TioLogDocument(configuration: configuration)
        }
        .commands {
            TwinleafCommands()
        }
        DocumentGroupLaunchScene("Twinleaf") {
            NewDocumentButton("Connect")
        }
        WindowGroup(for: PlotPopoutDescriptor.self) { $descriptor in
            if let descriptor {
                IPadPlotPopoutScene(descriptor: descriptor)
            }
        }
        WindowGroup("Signal Graph", for: SignalGraphEditorDescriptor.self) { $descriptor in
            if let descriptor {
                SignalGraphEditorScene(descriptor: descriptor)
            }
        }
        #endif
    }
}

#if os(macOS)
@MainActor
final class TwinleafAppDelegate: NSObject, NSApplicationDelegate {
    private var didScheduleStartupDocument = false
    private var didRequestStartupDocument = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        scheduleUntitledDocumentFallback()
    }

    /// Quitting stops the app's proxy whatever windows are open, and a quit
    /// closes no window through its close button, which would ask.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let alert = ProxyCloseConfirmation.alert(for: .app) else { return .terminateNow }
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        scheduleUntitledDocumentFallback()
        return true
    }

    private func scheduleUntitledDocumentFallback() {
        guard !didScheduleStartupDocument else { return }
        didScheduleStartupDocument = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
            self?.openUntitledDocumentIfNeeded()
        }
    }

    private func openUntitledDocumentIfNeeded() {
        guard !didRequestStartupDocument else { return }
        guard NSDocumentController.shared.documents.isEmpty else { return }
        didRequestStartupDocument = true
        NSDocumentController.shared.newDocument(nil)
    }
}
#endif
