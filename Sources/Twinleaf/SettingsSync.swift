// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Carries the user's general preferences between their devices through
/// iCloud's key-value store.
///
/// Settings stay in `UserDefaults`, where every `@AppStorage` reads them; this
/// only copies a fixed list of keys in both directions. What describes one
/// machine or one sensor rather than the person stays put: serial-port
/// options, remembered device URLs, panel visibility and widths, per-board
/// layouts, the disk-space threshold, profiling flags, and whether a
/// connection records from the start. Recording by default suits a Mac on a
/// bench and not a phone, so choosing it on one must not turn it on on the
/// other.
@MainActor
final class SettingsSync {
    static let shared = SettingsSync()

    static let syncedKeys: [String] = [
        ViewPreferenceKeys.defaultWindowSeconds,
        ViewPreferenceKeys.suppressCommHubDefaultPlot,
        ViewPreferenceKeys.logMessageLineLimit,
        ViewPreferenceKeys.captureAutoDelaySeconds,
        ViewPreferenceKeys.rpcFloatPrecisionPPM,
        ViewPreferenceKeys.rpcSliderRateLimitHz,
        ViewPreferenceKeys.yAxisHysteresis,
        ViewPreferenceKeys.fftAxisHysteresis,
        ViewPreferenceKeys.noiseFloorWindowSeconds,
        ViewPreferenceKeys.noiseFloorCadenceSeconds,
        ViewPreferenceKeys.traceColorPaletteLight,
        ViewPreferenceKeys.traceColorPaletteDark,
        ViewPreferenceKeys.unifySensors,
    ]

    private let defaults: UserDefaults
    private let store: NSUbiquitousKeyValueStore
    private var observers: [NSObjectProtocol] = []

    init(defaults: UserDefaults = .standard, store: NSUbiquitousKeyValueStore = .default) {
        self.defaults = defaults
        self.store = store
    }

    /// Begins syncing. Without the iCloud entitlement, or signed out of
    /// iCloud, the store simply never reports or accepts anything.
    func start() {
        guard observers.isEmpty else { return }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store,
            queue: .main
        ) { [weak self] notification in
            let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
            MainActor.assumeIsolated { self?.pull(keys: keys ?? Self.syncedKeys) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.push() }
        })
        store.synchronize()
        pull(keys: Self.syncedKeys)
    }

    /// Cloud to device, for keys the cloud has a value for.
    private func pull(keys: [String]) {
        for key in keys where Self.syncedKeys.contains(key) {
            guard let value = store.object(forKey: key) as? NSObject,
                  (defaults.object(forKey: key) as? NSObject) != value
            else { continue }
            defaults.set(value, forKey: key)
        }
    }

    /// Device to cloud, for keys the user has actually set. A registered
    /// default is not a choice and must not overwrite one made elsewhere.
    private func push() {
        let chosen = defaults.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "") ?? [:]
        for key in Self.syncedKeys {
            guard let value = chosen[key] as? NSObject,
                  (store.object(forKey: key) as? NSObject) != value
            else { continue }
            store.set(value, forKey: key)
        }
    }
}
