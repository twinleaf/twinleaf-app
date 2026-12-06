// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
#endif
import SwiftUI

struct TwinleafCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .importExport) {
            Button("Export...") {
                postCommand(.showExportPanel)
            }
            .keyboardShortcut("e", modifiers: [.command])
        }

#if os(macOS)
        // Replaces the stock Page Setup/Print pair: the print panel already
        // exposes paper size and orientation, and the document window picks
        // the initial orientation from the shape of its plot area.
        CommandGroup(replacing: .printItem) {
            Button("Print...") {
                postCommand(.printDocument)
            }
            .keyboardShortcut("p", modifiers: [.command])
        }
#endif

        CommandMenu("Device") {
            Button("Connect to Device...") {
                NotificationCenter.default.post(name: .showDevicePicker, object: nil)
            }
            .keyboardShortcut("k", modifiers: [.command])

            Button("Refresh Device List") {
                NotificationCenter.default.post(name: .refreshDeviceList, object: nil)
            }
            .keyboardShortcut("r", modifiers: [.command, .option, .shift])

            Button("Reload Settings") {
                postCommand(.reloadSettings)
            }
            .keyboardShortcut("r", modifiers: [.command])

            Divider()

            Button("Toggle Log Data") {
                postCommand(.toggleDataLogging)
            }
            .keyboardShortcut("l", modifiers: [.command, .option])

            Divider()

            // A spec that computes new streams from the sensors'. They
            // appear as one more device, with the spec's params as settings.
            Button("Open Signal Graph...") {
                postCommand(.openSignalGraph)
            }
            .keyboardShortcut("g", modifiers: [.command, .option])

            // Its text beside the graph the text describes. Changes go to
            // the running graph as they are made.
            Button("Edit Signal Graph...") {
                postCommand(.editSignalGraph)
            }
            .keyboardShortcut("e", modifiers: [.command, .option])

            Button("Remove Signal Graph") {
                postCommand(.removeSignalGraph)
            }
        }

        CommandGroup(after: .toolbar) {
            TwinleafDistractionFreeControl(usesMenuShortcut: true)

            Button("Find Setting") {
                NotificationCenter.default.post(name: .focusRPCSearch, object: nil)
            }
            .keyboardShortcut("f", modifiers: [.command])

            Divider()

            TwinleafInterfaceVisibilityControls(
                includesToolbar: true,
                usesMenuShortcuts: true
            )

            Divider()

            TwinleafInterfaceDetailControls()
        }

        CommandMenu("Plot") {
            Button("Toggle Pause") {
                NotificationCenter.default.post(name: .togglePlotPause, object: nil)
            }
            .keyboardShortcut("p", modifiers: [.command, .option])

            Button("Settings...") {
                NotificationCenter.default.post(name: .showPlotSettings, object: nil)
            }
            .keyboardShortcut(",", modifiers: [.command])
        }
    }

    private func postCommand(_ name: Notification.Name) {
        NotificationCenter.default.post(name: name, object: currentWindowID)
    }

    private var currentWindowID: ObjectIdentifier? {
#if os(macOS)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            return ObjectIdentifier(window)
        }
#endif
        return nil
    }
}
