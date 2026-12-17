// SPDX-License-Identifier: Apache-2.0

#if os(macOS)
import AppKit
import SwiftUI

/// Asks before closing cuts off the programs other than this app that are
/// connected to its proxy. The proxy stops with the last window, and with
/// the app.
@MainActor
enum ProxyCloseConfirmation {
    enum Closing {
        case window
        case app
    }

    /// The alert asking whether to go on, or nil when no other program is
    /// connected.
    static func alert(for closing: Closing) -> NSAlert? {
        let clients = RustRuntime.appProxyOutsideClients()
        guard !clients.isEmpty else { return nil }

        let who = clients.count == 1 ? named(clients[0]) : "\(clients.count) programs"
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch closing {
        case .window:
            alert.messageText = "Close this window and disconnect \(who)?"
            alert.addButton(withTitle: "Close")
        case .app:
            alert.messageText = "Quit Twinleaf and disconnect \(who)?"
            alert.addButton(withTitle: "Quit")
        }
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true

        let stops = closing == .window ? "this window closes" : "Twinleaf quits"
        let listed = clients.map(describe).formatted(.list(type: .and))
        let verb = clients.count == 1 ? "is" : "are"
        alert.informativeText = listed.prefix(1).uppercased() + listed.dropFirst()
            + " \(verb) connected to Twinleaf’s proxy, which stops when \(stops)."
        return alert
    }

    private static func named(_ client: AppProxyClient) -> String {
        client.name.map { "“\($0)”" } ?? "a program"
    }

    private static func describe(_ client: AppProxyClient) -> String {
        if let pid = client.pid {
            return "\(named(client)) (process \(pid))"
        }
        return "\(named(client)) at \(client.peer)"
    }
}

/// Puts the confirmation in front of closing the window it is in, when
/// that close stops the app's proxy.
struct ProxyCloseConfirmationAnchor: NSViewRepresentable {
    let bridge: BridgeClient

    final class Anchor: NSView {
        weak var bridge: BridgeClient?
        private var isAsking = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            WindowCloseGuard.install(on: window).shouldClose = { [weak self] window, close in
                self?.shouldClose(window, close: close) ?? true
            }
        }

        private func shouldClose(_ window: NSWindow, close: @escaping () -> Void) -> Bool {
            guard !isAsking else { return false }
            guard let bridge, bridge.holdsLastRuntime,
                  let alert = ProxyCloseConfirmation.alert(for: .window) else {
                return true
            }
            isAsking = true
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.isAsking = false
                if response == .alertFirstButtonReturn {
                    close()
                }
            }
            return false
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor(frame: .zero)
        anchor.bridge = bridge
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.bridge = bridge
    }
}

/// Stands in as a window's delegate to ask before the window closes, and
/// hands everything else to the delegate SwiftUI gave it.
@MainActor
private final class WindowCloseGuard: NSObject, NSWindowDelegate {
    /// Whether the window may close now. One that says no is given the way
    /// to close it later, as an alert's answer does.
    var shouldClose: ((NSWindow, _ close: @escaping () -> Void) -> Bool)?
    /// Set once, before the guard is the window's delegate. Read wherever
    /// AppKit asks what the delegate answers to.
    private nonisolated(unsafe) weak var original: (any NSWindowDelegate)?

    private nonisolated(unsafe) static var associationKey: UInt8 = 0

    private init(original: (any NSWindowDelegate)?) {
        self.original = original
    }

    /// The window's guard, made its delegate the first time. The window
    /// keeps it, as it keeps no delegate itself.
    static func install(on window: NSWindow) -> WindowCloseGuard {
        if let existing = window.delegate as? WindowCloseGuard {
            return existing
        }
        let closeGuard = WindowCloseGuard(original: window.delegate)
        objc_setAssociatedObject(window, &associationKey, closeGuard, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        window.delegate = closeGuard
        return closeGuard
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if let original, original.responds(to: selector) {
            return original
        }
        return super.forwardingTarget(for: selector)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        guard let shouldClose else { return originalAllowsClose(window) }
        // A document window is asked this once its document has agreed to
        // close, so a close put off for an answer is finished here rather
        // than started over, which would ask about saving again. It waits a
        // turn, for the alert's sheet to leave the window.
        let close = { [weak self, weak window] in
            DispatchQueue.main.async {
                guard let self, let window, self.originalAllowsClose(window) else { return }
                window.close()
            }
        }
        return shouldClose(window, close) && originalAllowsClose(window)
    }

    private func originalAllowsClose(_ window: NSWindow) -> Bool {
        original?.windowShouldClose?(window) ?? true
    }
}
#endif
