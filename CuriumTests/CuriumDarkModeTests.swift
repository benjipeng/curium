import Foundation
import JavaScriptCore
import Testing

@Suite("Curium Native Dark Mode")
@MainActor
struct CuriumDarkModeTests {

    @Test("Host normalizer canonicalizes HTTP(S) hosts and strips www.")
    func hostNormalization() {
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: URL(string: "https://WWW.Example.COM./docs")) == "example.com")
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: URL(string: "http://news.ycombinator.com/item?id=1")) == "news.ycombinator.com")
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: URL(string: "https://www.com/")) == "www.com")
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: URL(string: "chrome-extension://abc/options.html")) == nil)
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: URL(string: "about:blank")) == nil)
        #expect(CuriumDarkModeHostNormalizer.normalizedHost(from: nil) == nil)
    }

    @Test("Effective dark resolution handles appearance, web mode, site overrides, and store coexistence")
    func effectiveResolutionMatrix() {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "curium-darkmode-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "dark-mode.json", directoryHint: .notDirectory)

        let store = CuriumDarkModeStore(storageURL: fileURL, initialSystemIsDark: false)
        let exampleURL = URL(string: "https://www.example.com/article")!

        // Default: appAppearance = .system, systemIsDark = false, webMode = .auto -> inactive
        #expect(store.effectiveAppIsDark == false)
        #expect(store.isWebDarkModeGloballyActive == false)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == false)

        // Switching iOS system dark mode enables Auto web dark mode
        store.updateSystemDarkMode(true)
        #expect(store.effectiveAppIsDark == true)
        #expect(store.isWebDarkModeGloballyActive == true)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == true)

        // Explicit Light App Appearance overrides system dark mode for Auto web dark mode
        store.setAppAppearance(.light)
        #expect(store.effectiveAppIsDark == false)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == false)

        // Explicit Web Mode .on stays active even in Light App Appearance
        store.setWebMode(.on)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == true)

        // One-tap toggle on active site excludes it
        store.toggleDarkMode(for: exampleURL)
        #expect(store.siteOverride(for: exampleURL) == .forceLight)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == false)

        // Toggling again clears redundant override since global is .on
        store.toggleDarkMode(for: exampleURL)
        #expect(store.siteOverride(for: exampleURL) == nil)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == true)

        // Store Dark Reader coexistence pauses built-in dark mode automatically
        store.setStoreDarkReaderActive(true)
        #expect(store.isWebDarkModeGloballyActive == false)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == false)
        store.setStoreDarkReaderActive(false)
        #expect(store.isWebDarkModeEnabled(for: exampleURL) == true)
    }

    @Test("Settings persist durably and recover cleanly from corrupt files")
    func durablePersistenceRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "curium-darkmode-persist-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "dark-mode.json", directoryHint: .notDirectory)

        let writer = CuriumDarkModeStore(storageURL: fileURL, initialSystemIsDark: true)
        writer.setAppAppearance(.dark)
        writer.setWebMode(.on)
        writer.setPreset(.oled)
        writer.setSiteOverride(.forceLight, for: URL(string: "https://www.github.com/"))
        writer.setSiteOverride(.forceDark, for: URL(string: "https://news.ycombinator.com/"))

        let reader = CuriumDarkModeStore(storageURL: fileURL, initialSystemIsDark: false)
        #expect(reader.appAppearance == .dark)
        #expect(reader.webMode == .on)
        #expect(reader.preset == .oled)
        #expect(reader.siteOverrides["github.com"] == .forceLight)
        #expect(reader.siteOverrides["news.ycombinator.com"] == .forceDark)

        // Corrupt file falls back cleanly to defaults without throwing
        try Data("{not valid json".utf8).write(to: fileURL, options: .atomic)
        let fallback = CuriumDarkModeStore(storageURL: fileURL, initialSystemIsDark: false)
        #expect(fallback.appAppearance == .system)
        #expect(fallback.webMode == .auto)
        #expect(fallback.preset == .obsidian)
        #expect(fallback.siteOverrides.isEmpty)
    }

    @Test("Extension ID, manifest invariants, and hidden built-in registration")
    func extensionManifestAndIdentity() throws {
        let derived = CuriumDarkModeExtension.deriveExtensionID(
            publicKeyBase64: CuriumDarkModeExtension.publicKeyBase64
        )
        #expect(derived == CuriumDarkModeExtension.extensionID)
        #expect(CuriumExtensionStore.hiddenBuiltInExtensionIDs.contains(CuriumDarkModeExtension.extensionID))

        let manifestData = Data(CuriumDarkModeExtension.manifestJSON.utf8)
        let manifest = try #require(
            JSONSerialization.jsonObject(with: manifestData) as? [String: Any]
        )
        #expect(manifest["manifest_version"] as? Int == 3)
        #expect(manifest["web_accessible_resources"] == nil)
        #expect(manifest["permissions"] as? [String] == ["scripting", "tabs"])

        let bg = try #require(manifest["background"] as? [String: Any])
        #expect(bg["service_worker"] as? String == "bg.js")

        let scripts = try #require(manifest["content_scripts"] as? [[String: Any]])
        #expect(scripts.count == 1)
        #expect(scripts[0]["run_at"] as? String == "document_start")
        #expect(scripts[0]["world"] as? String == "ISOLATED")
        #expect(scripts[0]["all_frames"] as? Bool == true)
        #expect(scripts[0]["match_about_blank"] == nil)
        #expect(scripts[0]["js"] as? [String] == ["bootstrap_pre.js", "darkreader.min.js", "dark_mode_content.js"])
    }

    @Test("Ping event name generator produces valid 128-bit hex channels")
    func pingChannelValidation() {
        let ch1 = CuriumDarkModeExtension.generatePingEventName()
        let ch2 = CuriumDarkModeExtension.generatePingEventName()
        #expect(CuriumDarkModeExtension.isValidPingEventName(ch1))
        #expect(CuriumDarkModeExtension.isValidPingEventName(ch2))
        #expect(ch1 != ch2)
        #expect(!CuriumDarkModeExtension.isValidPingEventName("curium-dr-short"))
        #expect(!CuriumDarkModeExtension.isValidPingEventName("curium-dr-zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"))
    }

    @Test("Embedded JavaScript files parse cleanly in JavaScriptCore")
    func embeddedScriptsCompile() {
        let pre = CuriumDarkModeExtension.makeBootstrapPreScript(
            pingEventName: CuriumDarkModeExtension.generatePingEventName()
        )
        #expect(!pre.contains("curium-dr-preload"))
        let scripts: [(String, String)] = [
            ("bootstrap_pre.js", pre),
            ("bg.js", CuriumDarkModeExtension.backgroundServiceWorkerScript),
            ("dark_mode_content.js", CuriumDarkModeExtension.contentScript),
        ]

        for (name, source) in scripts {
            let ctx = JSContext()!
            var syntaxError: String?
            ctx.exceptionHandler = { _, exc in
                syntaxError = exc?.toString()
            }
            // Wrap in Function constructor to validate syntax without executing DOM/chrome globals.
            let encoded = try! String(
                data: JSONSerialization.data(withJSONObject: [source]),
                encoding: .utf8
            )!
            _ = ctx.evaluateScript("new Function((\(encoded))[0]); true;")
            #expect(syntaxError == nil, "JS syntax error in \(name): \(syntaxError ?? "")")
        }
    }
}
