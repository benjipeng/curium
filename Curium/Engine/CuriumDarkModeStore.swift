import Foundation
import Observation
import OSLog
import SwiftUI
import UIKit

/// Independent appearance override for Curium's native UIKit / SwiftUI chrome.
enum CuriumAppAppearance: String, CaseIterable, Identifiable, Codable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    func resolvesToDark(systemIsDark: Bool) -> Bool {
        switch self {
        case .system: return systemIsDark
        case .light: return false
        case .dark: return true
        }
    }
}

/// Global policy for Curium's built-in Dark Reader web theme engine.
enum CuriumWebDarkModeBehavior: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case on
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .on: return "On"
        case .off: return "Off"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "Matches Curium appearance"
        case .on: return "Always darken light sites"
        case .off: return "Off (respects site defaults)"
        }
    }

    var systemImage: String {
        switch self {
        case .auto: return "sparkles"
        case .on: return "moon.fill"
        case .off: return "moon"
        }
    }
}

/// Calibrated Dark Reader Dynamic Theme presets.
enum CuriumWebDarkThemePreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case oled
    case obsidian
    case graphite
    case paper

    var id: String { rawValue }

    var title: String {
        switch self {
        case .oled: return "OLED"
        case .obsidian: return "Obsidian"
        case .graphite: return "Graphite"
        case .paper: return "Paper"
        }
    }

    var isDarkScheme: Bool {
        self != .paper
    }

    var backgroundHex: String {
        switch self {
        case .oled: return "#000000"
        case .obsidian: return "#181a1b"
        case .graphite: return "#242629"
        case .paper: return "#dfd3ba"
        }
    }

    var textHex: String {
        switch self {
        case .oled: return "#f2f2f7"
        case .obsidian: return "#e8e6e3"
        case .graphite: return "#e6e4df"
        case .paper: return "#231f1a"
        }
    }

    var backgroundRGB: (r: Int, g: Int, b: Int) {
        switch self {
        case .oled: return (0, 0, 0)
        case .obsidian: return (24, 26, 27)
        case .graphite: return (36, 38, 41)
        case .paper: return (223, 211, 186)
        }
    }

    var canvasUIColor: UIColor {
        let c = backgroundRGB
        return UIColor(
            red: CGFloat(c.r) / 255.0,
            green: CGFloat(c.g) / 255.0,
            blue: CGFloat(c.b) / 255.0,
            alpha: 1.0
        )
    }

    var swatchColor: Color {
        Color(uiColor: canvasUIColor)
    }

    var darkReaderThemeDictionary: [String: Any] {
        switch self {
        case .oled, .obsidian, .graphite:
            return [
                "mode": 1,
                "brightness": 100,
                "contrast": 100,
                "sepia": 0,
                "grayscale": 0,
                "darkSchemeBackgroundColor": backgroundHex,
                "darkSchemeTextColor": textHex,
                "selectionColor": "auto",
                "styleSystemControls": true,
            ]
        case .paper:
            return [
                "mode": 0,
                "brightness": 98,
                "contrast": 100,
                "sepia": 10,
                "grayscale": 0,
                "lightSchemeBackgroundColor": backgroundHex,
                "lightSchemeTextColor": textHex,
                "selectionColor": "auto",
                "styleSystemControls": true,
            ]
        }
    }
}

/// Explicit per-host override for Curium's built-in web dark mode.
enum CuriumSiteDarkOverride: String, Codable, Equatable, Sendable {
    case forceDark
    case forceLight

    var title: String {
        switch self {
        case .forceDark: return "Always Dark"
        case .forceLight: return "Excluded"
        }
    }
}

/// Canonical host normalizer shared between Swift UI and the built-in MV3 extension.
enum CuriumDarkModeHostNormalizer {
    /// Normalizes an HTTP/HTTPS URL into a canonical host key.
    /// Lowercases, trims trailing dots, strips a leading `www.` label when subdomains
    /// remain, and rejects non-HTTP(S) schemes.
    static func normalizedHost(from url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty else {
            return nil
        }
        return normalizedHost(fromHostString: rawHost)
    }

    static func normalizedHost(fromHostString rawHost: String) -> String? {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return nil }
        if host.hasPrefix("www."), host.count > 4 {
            let remainder = String(host.dropFirst(4))
            if remainder.contains(".") {
                host = remainder
            }
        }
        return host
    }
}

/// Durable persisted settings payload stored in `<CuriumSupportRoot>/dark-mode.json`.
struct CuriumDarkModePersistedState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int = currentSchemaVersion
    var appAppearance: CuriumAppAppearance = .system
    var webMode: CuriumWebDarkModeBehavior = .auto
    var preset: CuriumWebDarkThemePreset = .obsidian
    var siteOverrides: [String: CuriumSiteDarkOverride] = [:]
}

/// Runtime snapshot serialized to `TrustedUnpackedExtensions/curium_dark_mode/runtime_config.json`.
struct CuriumDarkModeRuntimeSnapshot: Equatable, Sendable {
    let revision: Int
    let webMode: CuriumWebDarkModeBehavior
    let preset: CuriumWebDarkThemePreset
    let effectiveDark: Bool
    let storeDarkReaderActive: Bool
    let forceDarkHosts: [String]
    let forceLightHosts: [String]

    var isGloballyActive: Bool {
        guard !storeDarkReaderActive else { return false }
        switch webMode {
        case .on: return true
        case .auto: return effectiveDark
        case .off: return false
        }
    }

    func jsonData() throws -> Data {
        let payload: [String: Any] = [
            "revision": revision,
            "mode": webMode.rawValue,
            "preset": preset.rawValue,
            "effectiveDark": effectiveDark,
            "storeDarkReaderActive": storeDarkReaderActive,
            "bgHex": preset.backgroundHex,
            "textHex": preset.textHex,
            "isDarkScheme": preset.isDarkScheme,
            "theme": preset.darkReaderThemeDictionary,
            "forceDarkHosts": forceDarkHosts,
            "forceLightHosts": forceLightHosts,
        ]
        return try JSONSerialization.data(
            withJSONObject: payload,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }
}

/// RAII handle that automatically unsubscribes from `CuriumDarkModeStore` on deallocation.
final class CuriumDarkModeObserverToken: @unchecked Sendable {
    private let id: UUID
    private weak var store: CuriumDarkModeStore?

    @MainActor
    init(id: UUID, store: CuriumDarkModeStore) {
        self.id = id
        self.store = store
    }

    deinit {
        let id = self.id
        let store = self.store
        Task { @MainActor in
            store?.removeObserver(id)
        }
    }
}

/// Single source of truth for Curium's App Appearance and built-in Dark Reader engine.
@MainActor
@Observable
final class CuriumDarkModeStore {
    static let shared = CuriumDarkModeStore()

    /// Official Chrome Web Store Dark Reader extension ID.
    static let storeDarkReaderExtensionID = "eimadpbcbfnmbkopoojfekhnkhdbieeh"

    private static let log = Logger(subsystem: "com.appautomaton.curium", category: "darkmode")
    private static let fileName = "dark-mode.json"

    private let storageURL: URL?
    @ObservationIgnored private var changeObservers: [UUID: @MainActor (CuriumDarkModeRuntimeSnapshot) -> Void] = [:]

    private(set) var appAppearance: CuriumAppAppearance = .system
    private(set) var webMode: CuriumWebDarkModeBehavior = .auto
    private(set) var preset: CuriumWebDarkThemePreset = .obsidian
    private(set) var siteOverrides: [String: CuriumSiteDarkOverride] = [:]
    private(set) var systemIsDark: Bool = false
    private(set) var storeDarkReaderActive: Bool = false
    private(set) var revision: Int = 1

    var effectiveAppIsDark: Bool {
        appAppearance.resolvesToDark(systemIsDark: systemIsDark)
    }

    /// True when the built-in engine is allowed to darken light websites globally.
    var isWebDarkModeGloballyActive: Bool {
        runtimeSnapshot.isGloballyActive
    }

    /// Background canvas tint for loading / fallback frames when web dark mode is active.
    var activeWebFallbackCanvasColor: UIColor? {
        guard isWebDarkModeGloballyActive else { return nil }
        return preset.canvasUIColor
    }

    var sortedSiteOverrides: [(host: String, override: CuriumSiteDarkOverride)] {
        siteOverrides.keys.sorted().compactMap { host in
            siteOverrides[host].map { (host: host, override: $0) }
        }
    }

    var runtimeSnapshot: CuriumDarkModeRuntimeSnapshot {
        var forceDark: [String] = []
        var forceLight: [String] = []
        for (host, rule) in siteOverrides {
            switch rule {
            case .forceDark: forceDark.append(host)
            case .forceLight: forceLight.append(host)
            }
        }
        forceDark.sort()
        forceLight.sort()
        return CuriumDarkModeRuntimeSnapshot(
            revision: revision,
            webMode: webMode,
            preset: preset,
            effectiveDark: effectiveAppIsDark,
            storeDarkReaderActive: storeDarkReaderActive,
            forceDarkHosts: forceDark,
            forceLightHosts: forceLight
        )
    }

    init(storageURL: URL? = nil, initialSystemIsDark: Bool? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            self.storageURL = Self.defaultStorageURL()
        }
        self.systemIsDark = initialSystemIsDark ?? Self.detectCurrentSystemIsDark()
        loadPersistedState()
    }

    // MARK: - Effective Resolution

    func siteOverride(for url: URL?) -> CuriumSiteDarkOverride? {
        guard let host = CuriumDarkModeHostNormalizer.normalizedHost(from: url) else {
            return nil
        }
        return siteOverrides[host]
    }

    /// Whether the built-in dark engine is expected to be active for a given URL
    /// (excluding native dark-site skips resolved dynamically inside the page).
    func isWebDarkModeEnabled(for url: URL?) -> Bool {
        guard !storeDarkReaderActive else { return false }
        if let host = CuriumDarkModeHostNormalizer.normalizedHost(from: url),
           let rule = siteOverrides[host] {
            return rule == .forceDark
        }
        return isWebDarkModeGloballyActive
    }

    func webFallbackCanvasColor(for url: URL?) -> UIColor? {
        guard let url, isWebDarkModeEnabled(for: url) else { return nil }
        return preset.canvasUIColor
    }

    // MARK: - Mutations

    func setAppAppearance(_ next: CuriumAppAppearance) {
        guard appAppearance != next else { return }
        appAppearance = next
        persistAndNotify()
    }

    func setWebMode(_ next: CuriumWebDarkModeBehavior) {
        guard webMode != next else { return }
        webMode = next
        persistAndNotify()
    }

    func setPreset(_ next: CuriumWebDarkThemePreset) {
        guard preset != next else { return }
        preset = next
        persistAndNotify()
    }

    func setSiteOverride(_ override: CuriumSiteDarkOverride?, for url: URL?) {
        guard let host = CuriumDarkModeHostNormalizer.normalizedHost(from: url) else {
            return
        }
        setSiteOverride(override, forNormalizedHost: host)
    }

    func setSiteOverride(_ override: CuriumSiteDarkOverride?, forNormalizedHost rawHost: String) {
        guard let host = CuriumDarkModeHostNormalizer.normalizedHost(fromHostString: rawHost) else {
            return
        }
        if siteOverrides[host] == override {
            return
        }
        if let override {
            siteOverrides[host] = override
        } else {
            siteOverrides.removeValue(forKey: host)
        }
        persistAndNotify()
    }

    /// One-tap toggle for the current site. Flips against the effective state so tapping
    /// always produces an immediate, predictable change.
    func toggleDarkMode(for url: URL?) {
        guard let host = CuriumDarkModeHostNormalizer.normalizedHost(from: url) else {
            return
        }
        let currentlyEnabled = isWebDarkModeEnabled(for: url)
        let target: CuriumSiteDarkOverride = currentlyEnabled ? .forceLight : .forceDark
        // If the target matches the global default, clear the override instead of storing
        // a redundant entry.
        let globalMatchesTarget = (target == .forceDark && isWebDarkModeGloballyActive)
            || (target == .forceLight && !isWebDarkModeGloballyActive)
        if globalMatchesTarget && siteOverrides[host] != nil {
            setSiteOverride(nil, forNormalizedHost: host)
        } else {
            setSiteOverride(target, forNormalizedHost: host)
        }
    }

    func clearAllSiteOverrides() {
        guard !siteOverrides.isEmpty else { return }
        siteOverrides.removeAll()
        persistAndNotify()
    }

    func updateSystemDarkMode(_ isDark: Bool) {
        guard systemIsDark != isDark else { return }
        let previousEffective = effectiveAppIsDark
        systemIsDark = isDark
        if previousEffective != effectiveAppIsDark {
            bumpAndNotify()
        }
    }

    func setStoreDarkReaderActive(_ active: Bool) {
        guard storeDarkReaderActive != active else { return }
        storeDarkReaderActive = active
        bumpAndNotify()
    }

    // MARK: - Observation

    @discardableResult
    func addObserver(_ handler: @escaping @MainActor (CuriumDarkModeRuntimeSnapshot) -> Void) -> CuriumDarkModeObserverToken {
        let id = UUID()
        changeObservers[id] = handler
        return CuriumDarkModeObserverToken(id: id, store: self)
    }

    func removeObserver(_ token: UUID) {
        changeObservers.removeValue(forKey: token)
    }

    // MARK: - Persistence

    private func persistAndNotify() {
        savePersistedState()
        bumpAndNotify()
    }

    private func bumpAndNotify() {
        revision += 1
        let snapshot = runtimeSnapshot
        for observer in changeObservers.values {
            observer(snapshot)
        }
    }

    private func loadPersistedState() {
        guard let url = storageURL,
              FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(CuriumDarkModePersistedState.self, from: data)
            appAppearance = decoded.appAppearance
            webMode = decoded.webMode
            preset = decoded.preset
            var sanitized: [String: CuriumSiteDarkOverride] = [:]
            for (rawHost, rule) in decoded.siteOverrides {
                if let host = CuriumDarkModeHostNormalizer.normalizedHost(fromHostString: rawHost) {
                    sanitized[host] = rule
                }
            }
            siteOverrides = sanitized
        } catch {
            Self.log.error("Failed to decode dark-mode.json; using defaults: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func savePersistedState() {
        guard let url = storageURL else { return }
        let state = CuriumDarkModePersistedState(
            appAppearance: appAppearance,
            webMode: webMode,
            preset: preset,
            siteOverrides: siteOverrides
        )
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
        } catch {
            Self.log.error("Failed to persist dark-mode.json: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func defaultStorageURL() -> URL? {
        do {
            let root = try CuriumLibraryLocation.supportRootDirectory()
            return root.appending(path: fileName, directoryHint: .notDirectory)
        } catch {
            log.error("Failed to resolve Curium support root for dark-mode.json: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func detectCurrentSystemIsDark() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            if windowScene.activationState == .foregroundActive {
                return windowScene.traitCollection.userInterfaceStyle == .dark
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                return windowScene.traitCollection.userInterfaceStyle == .dark
            }
        }
        return UITraitCollection.current.userInterfaceStyle == .dark
    }
}
