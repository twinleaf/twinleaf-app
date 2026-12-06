// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Process-wide map from `BridgeClient.sessionID` to the live bridge instance.
///
/// On iPad, "pop out a plot" launches a separate SwiftUI `WindowGroup` scene
/// — an independent `UIScene` with its own view hierarchy. Those scenes can
/// only carry `Hashable & Codable` payloads, so the popout descriptor stores
/// the parent document's `sessionID` and the popout view looks the bridge up
/// here.
///
/// Holds the bridge weakly: the parent `DocumentWindowContent` owns it in
/// its `@State`, and the popout's view keeps it alive while the popout is
/// open. When both go away the registry entry becomes nil naturally.
///
/// Everything here is on the main actor, as the bridge is. The bridge's
/// `deinit` is isolated to it too, so it unregisters without a lock.
@MainActor
final class BridgeSessionRegistry {
    static let shared = BridgeSessionRegistry()

    private var entries: [UUID: WeakBridge] = [:]

    private init() {}

    func register(_ bridge: BridgeClient) {
        entries[bridge.sessionID] = WeakBridge(bridge: bridge)
    }

    func unregister(sessionID: UUID) {
        entries.removeValue(forKey: sessionID)
    }

    func bridge(for sessionID: UUID) -> BridgeClient? {
        entries[sessionID]?.bridge
    }
}

private final class WeakBridge {
    weak var bridge: BridgeClient?
    init(bridge: BridgeClient) { self.bridge = bridge }
}

/// Descriptor passed via `openWindow(value:)` to launch an iPad plot popout.
/// Must be Codable + Hashable so SwiftUI can serialize it into scene state.
struct PlotPopoutDescriptor: Hashable, Codable, Identifiable {
    var sessionID: UUID
    var paneID: Int

    var id: String { "\(sessionID.uuidString)#\(paneID)" }
}
