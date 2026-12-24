import CryptoKit
import CuriumEngineContract
import Foundation
import OSLog
import Security

/// Built-in Manifest V3 dynamic dark-mode engine powered by official Dark Reader `4.9.137`.
///
/// Installed into each profile's `TrustedUnpackedExtensions` directory and hidden from
/// user-facing extension lists (`CuriumExtensionStore.hiddenBuiltInExtensionIDs`).
/// Runs strictly in `world: "ISOLATED"` at `run_at: "document_start"` across `all_frames`
/// with both `disableStyleSheetsProxy` and `disableCustomElementRegistryProxy` enabled
/// (zero MAIN-world script injection or prototype patching), omits `web_accessible_resources`
/// (zero page probe surface), and reads live Swift-written configuration from
/// `runtime_config.json` inside the extension's own trusted directory.
enum CuriumDarkModeExtension {
    static let directoryName = "curium_dark_mode"
    static let manifestVersion = "1.1.0"
    static let darkReaderVersion = "4.9.137"
    static let versionStampFileName = ".curium_version"
    static let pingChannelFileName = ".curium_ping_channel"
    static let runtimeConfigFileName = "runtime_config.json"

    /// Static RSA-2048 SubjectPublicKeyInfo (DER, base64-encoded).
    /// The corresponding private key was discarded at generation time so Chromium
    /// derives a stable, deterministic extension ID.
    static let publicKeyBase64 =
        "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAnJURaR5etBvCSgDLWGHM"
        + "pCdbBW3bv6xwVtt8MLPMfGLqOvm1gzsP8MAvgd7VWDfhm2fkKaSUcea27Hbayb5N"
        + "afC+5CB+5QBMUirv3cQm5tQJOgap0z0sCGt6Zhl1/RF0eAKP065hmlvMOKwpWkzR"
        + "Msfr3PA7eAKDIY1rPCvRWVXE13lOHjLsda1lwrRhjPWNiG6cdhWFrK5vXXrgH76x"
        + "Op1t8OVfY9aypV1rjPv1i+EzECLfsuWILmFGW9dvuC9jW7ThBstaZ6n9R/w4EjZ2"
        + "XlbvNBPIi5vJlDsq8S02pGsyKd0K89e1yBKSd1K9v4uTV1IvqEAIc6XeWyWs1jei"
        + "jQIDAQAB"

    static let extensionID = "bjeilooaeajjdiidnhfcdkbeejoppkee"
    static let hiddenExtensionIDs: Set<String> = [extensionID]

    static let bundledResourceFiles: [(name: String, ext: String)] = [
        ("darkreader.min", "js"),
        ("dark-sites", "config"),
        ("detector-hints", "config"),
        ("dynamic-theme-fixes", "config"),
    ]

    private static let log = Logger(subsystem: "com.appautomaton.curium", category: "darkmode")
    private static let retryBackoffs: [Duration] = [
        .milliseconds(200),
        .milliseconds(400),
        .milliseconds(800),
        .milliseconds(1500),
        .milliseconds(2500),
        .milliseconds(3000),
    ]

    /// Computes Chromium's 32-character `a`-`p` extension ID from a base64-encoded
    /// SubjectPublicKeyInfo DER public key (`crx_file::id_util::GenerateId`).
    static func deriveExtensionID(publicKeyBase64: String) -> String? {
        let stripped = publicKeyBase64
            .replacingOccurrences(of: "-----BEGIN PUBLIC KEY-----", with: "")
            .replacingOccurrences(of: "-----END PUBLIC KEY-----", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
        guard !stripped.isEmpty,
              let derData = Data(base64Encoded: stripped),
              !derData.isEmpty else {
            return nil
        }
        let digest = SHA256.hash(data: derData)
        let alphabet = Array("abcdefghijklmnop".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        for byte in digest.prefix(16) {
            bytes.append(alphabet[Int((byte >> 4) & 0x0F)])
            bytes.append(alphabet[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static var manifestJSON: String {
        let manifest: [String: Any] = [
            "manifest_version": 3,
            "name": "Curium Dark Mode",
            "version": manifestVersion,
            "key": publicKeyBase64,
            "permissions": ["scripting", "tabs"],
            "host_permissions": ["http://*/*", "https://*/*"],
            "background": [
                "service_worker": "bg.js",
            ],
            "content_scripts": [
                [
                    "matches": ["http://*/*", "https://*/*"],
                    "js": ["bootstrap_pre.js", "darkreader.min.js", "dark_mode_content.js"],
                    "run_at": "document_start",
                    "world": "ISOLATED",
                    "all_frames": true,
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: manifest,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
        let text = String(data: data, encoding: .utf8) else {
            preconditionFailure("CuriumDarkModeExtension manifest serialization failed")
        }
        return text + "\n"
    }

    /// Generates a cryptographically random, unguessable per-profile DOM event channel name.
    static func generatePingEventName() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "curium-dr-\(hex)"
    }

    static func isValidPingEventName(_ candidate: String) -> Bool {
        guard candidate.hasPrefix("curium-dr-"), candidate.count == 42 else { return false }
        let suffix = candidate.dropFirst("curium-dr-".count)
        return suffix.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Runs synchronously BEFORE `darkreader.min.js` at `document_start`.
    /// Captures native `chrome.runtime` bindings before Dark Reader's API shim wraps them
    /// and stores the private per-profile ping channel name. Leaves the DOM completely
    /// untouched so inactive, excluded, or natively dark pages have zero DOM footprint.
    static func makeBootstrapPreScript(pingEventName: String) -> String {
        let safeChannel = isValidPingEventName(pingEventName) ? pingEventName : generatePingEventName()
        return #"""
(() => {
  'use strict';
  const PRE_KEY = Symbol.for('com.appautomaton.curium.darkModePre');
  if (globalThis[PRE_KEY]) return;

  const nativeSendMessage = (typeof chrome !== 'undefined' && chrome.runtime && typeof chrome.runtime.sendMessage === 'function')
    ? chrome.runtime.sendMessage.bind(chrome.runtime)
    : null;
  const nativeAddListener = (typeof chrome !== 'undefined' && chrome.runtime && chrome.runtime.onMessage && typeof chrome.runtime.onMessage.addListener === 'function')
    ? chrome.runtime.onMessage.addListener.bind(chrome.runtime.onMessage)
    : null;

  const isTopFrame = (() => {
    try { return window.self === window.top; } catch (_) { return false; }
  })();

  Object.defineProperty(globalThis, PRE_KEY, {
    value: {
      pingEventName: '\#(safeChannel)',
      nativeSendMessage,
      nativeAddListener,
      isTopFrame,
    },
    configurable: false,
    enumerable: false,
    writable: false,
  });
})();
"""#
    }

    /// MV3 Service Worker (`bg.js`) shared across all tabs in the active profile.
    /// Serves live Swift-written `runtime_config.json`, lazily indexes official Dark Reader
    /// `dark-sites.config`, `detector-hints.config`, and `dynamic-theme-fixes.config` only
    /// when web dark mode is active, inherits top-level site rules for cross-origin iframes,
    /// injects into already-committed restored tabs on boot, and performs SSRF-hardened,
    /// redirect-safe, cookieless, LRU-cached cross-origin CSS/asset fetches.
    static let backgroundServiceWorkerScript: String = #"""
(() => {
  'use strict';

  const MAX_TEXT_BYTES = 2 * 1024 * 1024;
  const MAX_DATA_URL_BYTES = 512 * 1024;
  const FETCH_TIMEOUT_MS = 10000;
  const FETCH_CACHE_MAX_ENTRIES = 64;
  const FETCH_CACHE_MAX_BYTES = 8 * 1024 * 1024;
  const PARSED_FIX_CACHE_MAX = 64;
  const TAB_NATIVE_DARK_MAX = 64;
  const VALID_MIME_RE = /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/i;

  let darkSitesIndex = null;
  let detectorHintsText = null;
  let detectorHintsIndex = null;
  let dynamicFixesText = null;
  let dynamicFixesIndex = null;
  let commonDynamicFix = null;
  let assetsLoadPromise = null;

  const parsedDynamicBlockCache = new Map();
  const parsedHintBlockCache = new Map();
  const fetchCache = new Map();
  let fetchCacheBytes = 0;
  // Tracks top-level tabs where the heuristic detector confirmed a native dark theme
  // so cross-origin iframes in the same tab also skip darkening.
  const nativeDarkTabs = new Map();

  // MARK: - Canonical Host & Dark Reader URL Pattern Matcher

  function normalizeHost(rawHost) {
    if (!rawHost || typeof rawHost !== 'string') return '';
    let host = rawHost.trim().toLowerCase();
    while (host.endsWith('.')) host = host.slice(0, -1);
    if (!host) return '';
    if (host.startsWith('www.') && host.length > 4) {
      const rest = host.slice(4);
      if (rest.includes('.')) host = rest;
    }
    return host;
  }

  function prepareURL(url) {
    let parsed;
    try {
      parsed = new URL(url);
    } catch (_) {
      return null;
    }
    const hostname = parsed.hostname.toLowerCase();
    const hostParts = hostname.split('.').reverse();
    const pathParts = parsed.pathname.split('/').slice(1);
    if (pathParts.length > 0 && !pathParts[pathParts.length - 1]) {
      pathParts.pop();
    }
    return {
      href: parsed.href,
      origin: parsed.origin,
      hostname,
      hostParts,
      pathParts,
      port: parsed.port,
      protocol: parsed.protocol,
    };
  }

  function isRegExpPattern(pattern) {
    return pattern.startsWith('/') && pattern.endsWith('/') && pattern.length > 2;
  }

  const regexpCache = new Map();
  function getCachedRegExp(pattern) {
    if (regexpCache.has(pattern)) return regexpCache.get(pattern);
    let re = null;
    try {
      re = new RegExp(pattern.slice(1, -1));
    } catch (_) {
      re = null;
    }
    if (regexpCache.size > 512) regexpCache.clear();
    regexpCache.set(pattern, re);
    return re;
  }

  function preparePattern(rawPattern) {
    if (!rawPattern) return null;
    let pattern = rawPattern.trim();
    if (!pattern) return null;
    if (isRegExpPattern(pattern)) {
      return { isRegExp: true, raw: pattern };
    }
    const exactStart = pattern.startsWith('^');
    const exactEnd = pattern.endsWith('$');
    if (exactStart) pattern = pattern.slice(1);
    if (exactEnd) pattern = pattern.slice(0, -1);

    let protocol = '';
    const protocolIdx = pattern.indexOf('://');
    if (protocolIdx > 0) {
      protocol = pattern.slice(0, protocolIdx + 1).toLowerCase();
      pattern = pattern.slice(protocolIdx + 3);
    }

    const slashIdx = pattern.indexOf('/');
    const host = slashIdx < 0 ? pattern : pattern.slice(0, slashIdx);
    let hostName = host;
    let isIPv6 = false;
    let ipv6End = -1;
    if (host.startsWith('[')) {
      ipv6End = host.indexOf(']');
      if (ipv6End > 0) isIPv6 = true;
    }

    let port = '*';
    const portIdx = host.lastIndexOf(':');
    if (portIdx >= 0 && (!isIPv6 || ipv6End < portIdx)) {
      hostName = host.slice(0, portIdx);
      port = host.slice(portIdx + 1);
    }
    if (isIPv6) {
      try {
        hostName = new URL('http://' + hostName).hostname;
      } catch (_) {}
    }

    const hostParts = hostName.toLowerCase().split('.').reverse();
    const path = slashIdx < 0 ? '' : pattern.slice(slashIdx + 1);
    const pathParts = path ? path.split('/') : [];
    if (pathParts.length > 0 && !pathParts[pathParts.length - 1]) {
      pathParts.pop();
    }
    return {
      isRegExp: false,
      hostParts,
      pathParts,
      port,
      protocol,
      exactStart,
      exactEnd,
    };
  }

  function matchPreparedPattern(u, p) {
    if (!u || !p) return false;
    if (p.isRegExp) {
      const re = getCachedRegExp(p.raw);
      return re ? re.test(u.href) : false;
    }
    if (p.hostParts.length === 1 && p.hostParts[0] === '*' && p.pathParts.length === 0 && !p.protocol && p.port === '*') {
      return true;
    }
    if (
      p.hostParts.length > u.hostParts.length ||
      (p.exactStart && p.hostParts.length !== u.hostParts.length) ||
      (p.exactEnd && p.pathParts.length !== u.pathParts.length) ||
      (p.port !== '*' && p.port !== u.port) ||
      (p.protocol && p.protocol !== u.protocol)
    ) {
      return false;
    }
    for (let i = 0; i < p.hostParts.length; i++) {
      const ph = p.hostParts[i];
      if (ph !== '*' && ph !== u.hostParts[i]) return false;
    }
    if (
      p.hostParts.length >= 2 &&
      p.hostParts[p.hostParts.length - 1] !== '*' &&
      (
        p.hostParts.length < u.hostParts.length - 1 ||
        (p.hostParts.length === u.hostParts.length - 1 && u.hostParts[u.hostParts.length - 1] !== 'www')
      )
    ) {
      return false;
    }
    if (p.pathParts.length === 0) return true;
    if (p.pathParts.length > u.pathParts.length) return false;
    for (let i = 0; i < p.pathParts.length; i++) {
      const pp = p.pathParts[i];
      if (pp !== '*' && pp !== u.pathParts[i]) return false;
    }
    return true;
  }

  function createPatternIndex() {
    return {
      byLabel: new Map(),
      wildcards: [],
    };
  }

  function pickIndexLabel(p) {
    if (!p || p.isRegExp) return null;
    if (p.hostParts.length >= 2 && p.hostParts[1] && p.hostParts[1] !== '*') {
      return p.hostParts[1];
    }
    for (let i = p.hostParts.length - 1; i >= 0; i--) {
      if (p.hostParts[i] && p.hostParts[i] !== '*') return p.hostParts[i];
    }
    return null;
  }

  function addToPatternIndex(index, rawPattern, payload) {
    const prepared = preparePattern(rawPattern);
    if (!prepared) return;
    const entry = { prepared, payload };
    const label = pickIndexLabel(prepared);
    if (!label) {
      index.wildcards.push(entry);
      return;
    }
    let bucket = index.byLabel.get(label);
    if (!bucket) {
      bucket = [];
      index.byLabel.set(label, bucket);
    }
    bucket.push(entry);
  }

  function queryPatternIndex(index, u) {
    const results = [];
    const seen = new Set();
    const visit = (bucket) => {
      if (!bucket) return;
      for (let i = 0; i < bucket.length; i++) {
        const entry = bucket[i];
        if (seen.has(entry.payload)) continue;
        if (matchPreparedPattern(u, entry.prepared)) {
          seen.add(entry.payload);
          results.push(entry.payload);
        }
      }
    };
    visit(index.wildcards);
    const checkedLabels = new Set();
    for (let i = 0; i < u.hostParts.length; i++) {
      const label = u.hostParts[i];
      if (!label || checkedLabels.has(label)) continue;
      checkedLabels.add(label);
      visit(index.byLabel.get(label));
    }
    return results;
  }

  // MARK: - Dark Reader Config Parsers

  function parseArrayText(text) {
    return text.replace(/\r/g, '').split('\n').map((s) => s.trim()).filter((s) => s.length > 0 && !s.startsWith('#'));
  }

  function buildDarkSitesIndex(text) {
    const idx = createPatternIndex();
    const lines = parseArrayText(text);
    for (let i = 0; i < lines.length; i++) {
      addToPatternIndex(idx, lines[i], lines[i]);
    }
    return idx;
  }

  function indexDelimitedBlocks(text) {
    const clean = text.replace(/\r/g, '');
    const index = createPatternIndex();
    let commonBlock = null;
    const delimiterRe = /^\s*={2,}\s*$/gm;
    let start = 0;
    let match;

    const recordBlock = (blockStart, blockEnd) => {
      if (blockEnd <= blockStart) return;
      const block = clean.slice(blockStart, blockEnd);
      const lines = block.split('\n');
      let firstCommandIdx = -1;
      for (let i = 0; i < lines.length; i++) {
        if (/^[A-Z]+(\s[A-Z]+){0,2}$/.test(lines[i])) {
          firstCommandIdx = i;
          break;
        }
      }
      if (firstCommandIdx < 0) return;
      const urls = parseArrayText(lines.slice(0, firstCommandIdx).join('\n'));
      if (urls.length === 0) return;
      const sliceRange = { start: blockStart, end: blockEnd, isCommon: urls.length === 1 && urls[0] === '*' };
      if (sliceRange.isCommon) {
        commonBlock = sliceRange;
        return;
      }
      for (let i = 0; i < urls.length; i++) {
        addToPatternIndex(index, urls[i], sliceRange);
      }
    };

    while ((match = delimiterRe.exec(clean)) !== null) {
      recordBlock(start, match.index);
      start = match.index + match[0].length;
    }
    recordBlock(start, clean.length);
    return { clean, index, commonBlock };
  }

  function parseDynamicFixBlock(blockText) {
    const lines = blockText.split('\n');
    const cmdIndices = [];
    for (let i = 0; i < lines.length; i++) {
      if (/^[A-Z]+(\s[A-Z]+){0,2}$/.test(lines[i])) {
        cmdIndices.push(i);
      }
    }
    if (cmdIndices.length === 0) return null;
    const fix = {
      invert: [],
      css: '',
      ignoreInlineStyle: [],
      ignoreImageAnalysis: [],
      ignoreCSSUrl: [],
      noCommon: false,
    };
    for (let idx = 0; idx < cmdIndices.length; idx++) {
      const cmdLine = lines[cmdIndices[idx]].trim();
      const valEnd = idx + 1 < cmdIndices.length ? cmdIndices[idx + 1] : lines.length;
      const valText = lines.slice(cmdIndices[idx] + 1, valEnd).join('\n');
      switch (cmdLine) {
        case 'INVERT':
          fix.invert = parseArrayText(valText);
          break;
        case 'CSS':
          fix.css = valText.trim();
          break;
        case 'IGNORE INLINE STYLE':
          fix.ignoreInlineStyle = parseArrayText(valText);
          break;
        case 'IGNORE IMAGE ANALYSIS':
          fix.ignoreImageAnalysis = parseArrayText(valText);
          break;
        case 'IGNORE CSS URL':
          fix.ignoreCSSUrl = parseArrayText(valText);
          break;
        case 'NO COMMON':
          fix.noCommon = true;
          break;
        default:
          break;
      }
    }
    return fix;
  }

  function parseDetectorHintBlock(blockText) {
    const lines = blockText.split('\n');
    const cmdIndices = [];
    for (let i = 0; i < lines.length; i++) {
      if (/^[A-Z]+(\s[A-Z]+){0,2}$/.test(lines[i])) {
        cmdIndices.push(i);
      }
    }
    if (cmdIndices.length === 0) return null;
    const hint = {};
    for (let idx = 0; idx < cmdIndices.length; idx++) {
      const cmdLine = lines[cmdIndices[idx]].trim();
      const valEnd = idx + 1 < cmdIndices.length ? cmdIndices[idx + 1] : lines.length;
      const valText = lines.slice(cmdIndices[idx] + 1, valEnd).join('\n');
      switch (cmdLine) {
        case 'TARGET':
          hint.target = valText.trim();
          break;
        case 'MATCH':
          hint.match = parseArrayText(valText);
          break;
        case 'NO DARK THEME':
          hint.noDarkTheme = true;
          break;
        case 'SYSTEM THEME':
          hint.systemTheme = true;
          break;
        case 'IFRAME':
          hint.iframe = parseArrayText(valText);
          break;
        default:
          break;
      }
    }
    return hint;
  }

  async function ensureAssetsLoaded() {
    if (darkSitesIndex && detectorHintsIndex && dynamicFixesIndex) return;
    if (!assetsLoadPromise) {
      assetsLoadPromise = (async () => {
        const [darkSitesRaw, hintsRaw, fixesRaw] = await Promise.all([
          fetch(chrome.runtime.getURL('dark-sites.config')).then((r) => r.ok ? r.text() : ''),
          fetch(chrome.runtime.getURL('detector-hints.config')).then((r) => r.ok ? r.text() : ''),
          fetch(chrome.runtime.getURL('dynamic-theme-fixes.config')).then((r) => r.ok ? r.text() : ''),
        ]);
        darkSitesIndex = buildDarkSitesIndex(darkSitesRaw);
        const hintsBuilt = indexDelimitedBlocks(hintsRaw);
        detectorHintsText = hintsBuilt.clean;
        detectorHintsIndex = hintsBuilt.index;
        const fixesBuilt = indexDelimitedBlocks(fixesRaw);
        dynamicFixesText = fixesBuilt.clean;
        dynamicFixesIndex = fixesBuilt.index;
        if (fixesBuilt.commonBlock) {
          commonDynamicFix = parseDynamicFixBlock(
            dynamicFixesText.slice(fixesBuilt.commonBlock.start, fixesBuilt.commonBlock.end)
          );
        }
      })().catch((err) => {
        assetsLoadPromise = null;
        throw err;
      });
    }
    await assetsLoadPromise;
  }

  function getCachedParsedBlock(cache, range, text, parser) {
    const key = range.start + ':' + range.end;
    if (cache.has(key)) {
      const val = cache.get(key);
      cache.delete(key);
      cache.set(key, val);
      return val;
    }
    const parsed = parser(text.slice(range.start, range.end));
    cache.set(key, parsed);
    if (cache.size > PARSED_FIX_CACHE_MAX) {
      const oldest = cache.keys().next().value;
      if (oldest !== undefined) cache.delete(oldest);
    }
    return parsed;
  }

  function mergeDynamicFixes(ranges, isDarkScheme) {
    // Keep Dark Reader strictly inside the isolated world: disable MAIN-world
    // <script class="darkreader--proxy"> injection and prototype monkey-patching.
    const baseFlags = {
      disableStyleSheetsProxy: true,
      disableCustomElementRegistryProxy: true,
    };

    // Paper preset (mode: 0) is a warm light filter; skip dark-mode-only CSS overrides.
    if (!isDarkScheme) {
      return baseFlags;
    }

    const parsedList = [];
    let suppressCommon = false;
    for (let i = 0; i < ranges.length; i++) {
      const parsed = getCachedParsedBlock(parsedDynamicBlockCache, ranges[i], dynamicFixesText, parseDynamicFixBlock);
      if (!parsed) continue;
      if (parsed.noCommon) suppressCommon = true;
      parsedList.push(parsed);
    }

    const invert = [];
    const cssParts = [':root { color-scheme: dark !important; }'];
    const ignoreInlineStyle = [];
    const ignoreImageAnalysis = [];
    const ignoreCSSUrl = [];

    const sources = (!suppressCommon && commonDynamicFix)
      ? [commonDynamicFix, ...parsedList]
      : parsedList;

    for (let i = 0; i < sources.length; i++) {
      const src = sources[i];
      if (src.invert && src.invert.length) invert.push(...src.invert);
      if (src.css) cssParts.push(src.css);
      if (src.ignoreInlineStyle && src.ignoreInlineStyle.length) ignoreInlineStyle.push(...src.ignoreInlineStyle);
      if (src.ignoreImageAnalysis && src.ignoreImageAnalysis.length) ignoreImageAnalysis.push(...src.ignoreImageAnalysis);
      if (src.ignoreCSSUrl && src.ignoreCSSUrl.length) ignoreCSSUrl.push(...src.ignoreCSSUrl);
    }

    const merged = Object.assign({}, baseFlags);
    if (cssParts.length) merged.css = cssParts.join('\n');
    if (invert.length) merged.invert = invert;
    if (ignoreInlineStyle.length) merged.ignoreInlineStyle = ignoreInlineStyle;
    if (ignoreImageAnalysis.length) merged.ignoreImageAnalysis = ignoreImageAnalysis;
    if (ignoreCSSUrl.length) merged.ignoreCSSUrl = ignoreCSSUrl;
    return merged;
  }

  async function loadRuntimeConfig() {
    const resp = await fetch(chrome.runtime.getURL('runtime_config.json'), { cache: 'no-store' });
    if (!resp.ok) {
      throw new Error('Failed to load runtime_config.json: HTTP ' + resp.status);
    }
    return await resp.json();
  }

  function recordTabNativeDark(tabId, tabUrl, isNativeDark) {
    if (typeof tabId !== 'number' || tabId < 0) return;
    if (!isNativeDark) {
      nativeDarkTabs.delete(tabId);
      return;
    }
    nativeDarkTabs.set(tabId, tabUrl || '');
    while (nativeDarkTabs.size > TAB_NATIVE_DARK_MAX) {
      const oldest = nativeDarkTabs.keys().next().value;
      if (oldest === undefined) break;
      nativeDarkTabs.delete(oldest);
    }
  }

  async function handleInit(message, sender) {
    // Load lightweight runtime_config.json FIRST so OFF / inactive / excluded /
    // Store-extension states never parse or retain the 890 KB Dark Reader rule tables.
    const cfg = await loadRuntimeConfig();

    const frameUrl = typeof message.url === 'string' ? message.url : '';
    const frameU = prepareURL(frameUrl);
    if (!frameU || (frameU.protocol !== 'http:' && frameU.protocol !== 'https:')) {
      return { action: 'disable', revision: cfg.revision || 0 };
    }

    if (cfg.storeDarkReaderActive) {
      return { action: 'disable', reason: 'store_extension', revision: cfg.revision || 0 };
    }

    const isTopFrame = message.isTopFrame !== false;
    const senderTabId = (sender && sender.tab && typeof sender.tab.id === 'number') ? sender.tab.id : -1;
    const senderTabUrl = (sender && sender.tab && typeof sender.tab.url === 'string') ? sender.tab.url : '';
    // Cross-origin iframes inherit site exclusion, force-dark, and native-dark rules from
    // their controlling top-level tab URL.
    const siteU = (!isTopFrame && senderTabUrl) ? (prepareURL(senderTabUrl) || frameU) : frameU;
    if (isTopFrame && senderTabId >= 0) {
      // Fresh top-level evaluation clears prior heuristic native-dark flag for this tab.
      nativeDarkTabs.delete(senderTabId);
    }

    const canonicalSiteHost = normalizeHost(siteU.hostname);
    const forceLight = Array.isArray(cfg.forceLightHosts) && cfg.forceLightHosts.includes(canonicalSiteHost);
    const forceDark = Array.isArray(cfg.forceDarkHosts) && cfg.forceDarkHosts.includes(canonicalSiteHost);

    if (forceLight) {
      return { action: 'disable', reason: 'site_excluded', revision: cfg.revision || 0 };
    }

    const globallyActive = cfg.mode === 'on' || (cfg.mode === 'auto' && Boolean(cfg.effectiveDark));
    if (!forceDark && !globallyActive) {
      return { action: 'disable', reason: 'mode_inactive', revision: cfg.revision || 0 };
    }

    const isDarkScheme = cfg.isDarkScheme !== false;
    if (!forceDark && isDarkScheme && !isTopFrame && senderTabId >= 0) {
      if (nativeDarkTabs.has(senderTabId) && nativeDarkTabs.get(senderTabId) === siteU.href) {
        return { action: 'disable', reason: 'parent_native_dark', revision: cfg.revision || 0 };
      }
    }

    // Only now load the official Dark Reader rule tables lazily.
    await ensureAssetsLoaded();

    if (!forceDark && isDarkScheme) {
      const darkMatches = queryPatternIndex(darkSitesIndex, siteU);
      if (darkMatches.length > 0) {
        return { action: 'disable', reason: 'dark_sites_list', revision: cfg.revision || 0 };
      }
    }

    const fixRanges = isDarkScheme ? queryPatternIndex(dynamicFixesIndex, frameU) : [];
    const mergedFix = mergeDynamicFixes(fixRanges, isDarkScheme);
    const detectorHints = [];
    if (!forceDark && isDarkScheme && isTopFrame) {
      const hintRanges = queryPatternIndex(detectorHintsIndex, siteU);
      for (let i = 0; i < hintRanges.length; i++) {
        const parsed = getCachedParsedBlock(parsedHintBlockCache, hintRanges[i], detectorHintsText, parseDetectorHintBlock);
        if (parsed) detectorHints.push(parsed);
      }
    }

    return {
      action: 'enable',
      revision: cfg.revision || 0,
      forceDark,
      isDarkScheme,
      bgHex: cfg.bgHex || '#181a1b',
      theme: cfg.theme || { mode: 1, brightness: 100, contrast: 100, sepia: 0, grayscale: 0 },
      fix: mergedFix,
      detectorHints,
    };
  }

  // MARK: - SSRF-Hardened Cross-Origin Stylesheet Fetch

  function isPrivateIPv4Octets(a, b, c, d) {
    if (a < 0 || a > 255 || b < 0 || b > 255 || c < 0 || c > 255 || d < 0 || d > 255) return true;
    if (a === 0 || a === 10 || a === 127) return true;                    // 0.0.0.0/8, 10/8, 127/8
    if (a === 100 && b >= 64 && b <= 127) return true;                    // 100.64.0.0/10 (CGNAT / Tailscale)
    if (a === 169 && b === 254) return true;                              // 169.254.0.0/16 (Link-local / IMDS)
    if (a === 172 && b >= 16 && b <= 31) return true;                     // 172.16.0.0/12
    if (a === 192 && b === 0 && (c === 0 || c === 2)) return true;        // 192.0.0.0/24, 192.0.2.0/24
    if (a === 192 && b === 168) return true;                              // 192.168.0.0/16
    if (a === 198 && (b === 18 || b === 19)) return true;                 // 198.18.0.0/15 (Benchmark / Fake-IP)
    if (a === 198 && b === 51 && c === 100) return true;                  // 198.51.100.0/24
    if (a === 203 && b === 0 && c === 113) return true;                   // 203.0.113.0/24
    if (a >= 224) return true;                                            // Multicast & reserved
    return false;
  }

  function parseIPv6Hextets(addr) {
    let raw = addr;
    const zoneIdx = raw.indexOf('%');
    if (zoneIdx >= 0) raw = raw.slice(0, zoneIdx);

    // Handle trailing dotted IPv4 embedded in IPv6.
    const lastColon = raw.lastIndexOf(':');
    let embeddedHextets = null;
    if (lastColon >= 0 && raw.slice(lastColon + 1).includes('.')) {
      const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(raw.slice(lastColon + 1));
      if (!m) return null;
      const o = [Number(m[1]), Number(m[2]), Number(m[3]), Number(m[4])];
      if (o.some((v) => v > 255)) return null;
      embeddedHextets = [(o[0] << 8) | o[1], (o[2] << 8) | o[3]];
      raw = raw.slice(0, lastColon);
    }

    const halves = raw.split('::');
    if (halves.length > 2) return null;
    const parsePart = (part) => {
      if (!part) return [];
      const tokens = part.split(':');
      const out = [];
      for (let i = 0; i < tokens.length; i++) {
        if (!/^[0-9a-f]{1,4}$/i.test(tokens[i])) return null;
        out.push(parseInt(tokens[i], 16));
      }
      return out;
    };

    const left = parsePart(halves[0]);
    const right = halves.length === 2 ? parsePart(halves[1]) : [];
    if (!left || !right) return null;
    const targetLen = embeddedHextets ? 6 : 8;
    let groups;
    if (halves.length === 2) {
      const missing = targetLen - (left.length + right.length);
      if (missing < 1) return null;
      groups = left.concat(new Array(missing).fill(0), right);
    } else {
      if (left.length !== targetLen) return null;
      groups = left;
    }
    if (embeddedHextets) groups = groups.concat(embeddedHextets);
    return groups.length === 8 ? groups : null;
  }

  function isPrivateIPv6Hextets(g) {
    if (!g || g.length !== 8) return true;
    const firstSixZero = g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0;
    // ::/96 (unspecified ::, loopback ::1, and IPv4-compatible ::w.x.y.z)
    if (firstSixZero) return true;
    // ::ffff:0:0/96 (IPv4-mapped IPv6)
    if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0xffff) {
      return isPrivateIPv4Octets(g[6] >> 8, g[6] & 0xff, g[7] >> 8, g[7] & 0xff);
    }
    // ::ffff:0:0:0/96 (IPv4-translated / SIIT)
    if (g[0] === 0 && g[1] === 0 && g[2] === 0 && g[3] === 0 && g[4] === 0xffff && g[5] === 0) {
      return isPrivateIPv4Octets(g[6] >> 8, g[6] & 0xff, g[7] >> 8, g[7] & 0xff);
    }
    // 64:ff9b::/96 and 64:ff9b:1::/48 (NAT64 well-known & local-use)
    if (g[0] === 0x0064 && g[1] === 0xff9b) {
      if (g[2] === 0 && g[3] === 0 && g[4] === 0 && g[5] === 0) {
        return isPrivateIPv4Octets(g[6] >> 8, g[6] & 0xff, g[7] >> 8, g[7] & 0xff);
      }
      if (g[2] === 0x0001) return true;
    }
    // 100::/64 (Discard-Only)
    if (g[0] === 0x0100 && g[1] === 0 && g[2] === 0 && g[3] === 0) return true;
    // 2001:db8::/32 (Documentation)
    if (g[0] === 0x2001 && g[1] === 0x0db8) return true;
    // fc00::/7 (Unique Local)
    if ((g[0] & 0xfe00) === 0xfc00) return true;
    // fe80::/10 (Link-Local) & fec0::/10 (Deprecated Site-Local)
    if ((g[0] & 0xffc0) === 0xfe80 || (g[0] & 0xffc0) === 0xfec0) return true;
    // ff00::/8 (Multicast)
    if ((g[0] & 0xff00) === 0xff00) return true;
    return false;
  }

  function isPrivateOrLocalHost(hostname) {
    if (!hostname) return true;
    let h = hostname.toLowerCase();
    if (h.startsWith('[') && h.endsWith(']')) {
      h = h.slice(1, -1);
    }
    while (h.endsWith('.')) h = h.slice(0, -1);
    if (!h) return true;

    if (h === 'localhost' || h.endsWith('.localhost') || h.endsWith('.local') || h.endsWith('.internal')) {
      return true;
    }

    // Reject single-integer / hex / octal IPv4 forms (e.g. 2130706433, 0x7f000001).
    if (/^(0x[0-9a-f]+|0[0-7]+|[0-9]+)$/i.test(h)) {
      return true;
    }

    const ipv4 = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/.exec(h);
    if (ipv4) {
      return isPrivateIPv4Octets(Number(ipv4[1]), Number(ipv4[2]), Number(ipv4[3]), Number(ipv4[4]));
    }

    if (h.includes(':')) {
      const hextets = parseIPv6Hextets(h);
      return isPrivateIPv6Hextets(hextets);
    }

    return false;
  }

  function resolveVerifiedOrigin(sender) {
    if (sender && typeof sender.origin === 'string' && sender.origin && sender.origin !== 'null') {
      try {
        return new URL(sender.origin).origin;
      } catch (_) {}
    }
    if (sender && typeof sender.url === 'string' && sender.url) {
      try {
        return new URL(sender.url).origin;
      } catch (_) {}
    }
    return '';
  }

  function validateFetchTarget(urlString, verifiedOrigin) {
    let parsed;
    try {
      parsed = new URL(urlString);
    } catch (_) {
      throw new Error('Invalid stylesheet URL');
    }
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
      throw new Error('Unsupported URL scheme');
    }
    if (parsed.username || parsed.password) {
      throw new Error('Credentials in stylesheet URL are forbidden');
    }
    if (isPrivateOrLocalHost(parsed.hostname)) {
      // Require exact full origin match (scheme + host + port) from Chromium-verified sender.
      if (!verifiedOrigin || parsed.origin !== verifiedOrigin) {
        throw new Error('Blocked cross-origin fetch to private/loopback host');
      }
    }
    return parsed;
  }

  function cacheGet(key) {
    if (!fetchCache.has(key)) return null;
    const entry = fetchCache.get(key);
    fetchCache.delete(key);
    fetchCache.set(key, entry);
    return entry.value;
  }

  function cachePut(key, value) {
    const cost = value.length * 2;
    if (cost > MAX_TEXT_BYTES) return;
    if (fetchCache.has(key)) {
      fetchCacheBytes -= fetchCache.get(key).cost;
      fetchCache.delete(key);
    }
    fetchCache.set(key, { value, cost });
    fetchCacheBytes += cost;
    while (fetchCache.size > FETCH_CACHE_MAX_ENTRIES || fetchCacheBytes > FETCH_CACHE_MAX_BYTES) {
      const oldestKey = fetchCache.keys().next().value;
      if (oldestKey === undefined) break;
      fetchCacheBytes -= fetchCache.get(oldestKey).cost;
      fetchCache.delete(oldestKey);
    }
  }

  async function readBoundedBytes(response, maxBytes) {
    const contentLength = Number(response.headers.get('content-length') || '0');
    if (contentLength > maxBytes) {
      throw new Error('Resource exceeds byte limit');
    }
    if (!response.body || typeof response.body.getReader !== 'function') {
      const buf = await response.arrayBuffer();
      if (buf.byteLength > maxBytes) throw new Error('Resource exceeds byte limit');
      return new Uint8Array(buf);
    }
    const reader = response.body.getReader();
    const chunks = [];
    let total = 0;
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (value) {
        total += value.byteLength;
        if (total > maxBytes) {
          try { await reader.cancel(); } catch (_) {}
          throw new Error('Resource exceeds byte limit');
        }
        chunks.push(value);
      }
    }
    const merged = new Uint8Array(total);
    let offset = 0;
    for (let i = 0; i < chunks.length; i++) {
      merged.set(chunks[i], offset);
      offset += chunks[i].byteLength;
    }
    return merged;
  }

  function bytesToBase64(bytes) {
    let binary = '';
    const chunkSize = 0x8000;
    for (let i = 0; i < bytes.length; i += chunkSize) {
      const slice = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
      binary += String.fromCharCode.apply(null, slice);
    }
    return btoa(binary);
  }

  async function handleFetch(message, sender) {
    const url = message.url;
    const responseType = message.responseType === 'data-url' ? 'data-url' : 'text';
    const verifiedOrigin = resolveVerifiedOrigin(sender);
    const parsed = validateFetchTarget(url, verifiedOrigin);
    const cacheKey = responseType + ':' + parsed.href;
    const cached = cacheGet(cacheKey);
    if (cached !== null) {
      return { ok: true, data: cached };
    }

    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), FETCH_TIMEOUT_MS);
    try {
      // Fail closed on redirects so cross-origin sheets cannot 302-bounce into loopback/LAN.
      const response = await fetch(parsed.href, {
        credentials: 'omit',
        cache: 'force-cache',
        redirect: 'error',
        signal: controller.signal,
      });
      if (!response.ok) {
        throw new Error('HTTP ' + response.status);
      }
      const limit = responseType === 'data-url' ? MAX_DATA_URL_BYTES : MAX_TEXT_BYTES;
      const bytes = await readBoundedBytes(response, limit);
      let result;
      if (responseType === 'data-url') {
        const rawMime = message.mimeType || response.headers.get('content-type') || 'application/octet-stream';
        const candidateMime = rawMime.split(';')[0].trim();
        const cleanMime = VALID_MIME_RE.test(candidateMime) ? candidateMime : 'application/octet-stream';
        result = 'data:' + cleanMime + ';base64,' + bytesToBase64(bytes);
      } else {
        result = new TextDecoder('utf-8', { fatal: false }).decode(bytes);
      }
      cachePut(cacheKey, result);
      return { ok: true, data: result };
    } finally {
      clearTimeout(timeoutId);
    }
  }

  // Retroactively inject into HTTP(S) tabs that committed before extension install
  // (e.g. cold-launch restored tabs or tabs opened during profile hot-swap).
  async function injectIntoExistingTabs() {
    if (!chrome.tabs || !chrome.scripting || typeof chrome.scripting.executeScript !== 'function') {
      return;
    }
    let cfg;
    try {
      cfg = await loadRuntimeConfig();
    } catch (_) {
      return;
    }
    if (!cfg || cfg.storeDarkReaderActive) return;
    const globallyActive = cfg.mode === 'on' || (cfg.mode === 'auto' && Boolean(cfg.effectiveDark));
    const hasForceDark = Array.isArray(cfg.forceDarkHosts) && cfg.forceDarkHosts.length > 0;
    if (!globallyActive && !hasForceDark) return;

    let tabs = [];
    try {
      tabs = await chrome.tabs.query({});
    } catch (_) {
      return;
    }
    for (let i = 0; i < tabs.length; i++) {
      const tab = tabs[i];
      if (!tab || typeof tab.id !== 'number' || tab.id < 0) continue;
      const u = typeof tab.url === 'string' ? tab.url : '';
      if (!u.startsWith('http://') && !u.startsWith('https://')) continue;
      chrome.scripting.executeScript({
        target: { tabId: tab.id, allFrames: true },
        files: ['bootstrap_pre.js', 'darkreader.min.js', 'dark_mode_content.js'],
        world: 'ISOLATED',
      }).catch(() => {});
    }
  }

  if (chrome.tabs && chrome.tabs.onRemoved && typeof chrome.tabs.onRemoved.addListener === 'function') {
    chrome.tabs.onRemoved.addListener((tabId) => {
      nativeDarkTabs.delete(tabId);
    });
  }

  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender && chrome.runtime && chrome.runtime.id && sender.id && sender.id !== chrome.runtime.id) {
      return false;
    }
    if (!message || typeof message.type !== 'string') return false;
    if (message.type === 'CURIUM_DR_INIT') {
      handleInit(message, sender)
        .then((res) => sendResponse(res))
        .catch((err) => sendResponse({ action: 'disable', error: String(err && err.message || err) }));
      return true;
    }
    if (message.type === 'CURIUM_DR_FETCH') {
      handleFetch(message, sender)
        .then((res) => sendResponse(res))
        .catch((err) => sendResponse({ ok: false, error: String(err && err.message || err) }));
      return true;
    }
    if (message.type === 'CURIUM_DR_NATIVE_DARK') {
      if (sender && sender.tab && typeof sender.tab.id === 'number') {
        recordTabNativeDark(sender.tab.id, sender.tab.url || '', Boolean(message.isNativeDark));
      }
      sendResponse({ ok: true });
      return false;
    }
    return false;
  });

  if (chrome.runtime && chrome.runtime.onInstalled && typeof chrome.runtime.onInstalled.addListener === 'function') {
    chrome.runtime.onInstalled.addListener(() => {
      injectIntoExistingTabs();
    });
  }
  if (chrome.runtime && chrome.runtime.onStartup && typeof chrome.runtime.onStartup.addListener === 'function') {
    chrome.runtime.onStartup.addListener(() => {
      injectIntoExistingTabs();
    });
  }
  injectIntoExistingTabs();
})();
"""#

    /// Content script running in `world: "ISOLATED"` right after `darkreader.min.js`.
    /// Restores native `chrome.runtime` bindings, installs `DarkReader.Plugins.fetch`,
    /// drives Dark Reader's Dynamic Theme + official built-in dark-theme detector (with
    /// CSS Color 4 and complete-state re-check), and applies instant live re-theming on
    /// Swift-dispatched zero-payload ping events.
    static let contentScript: String = #"""
(() => {
  'use strict';

  const PRE_KEY = Symbol.for('com.appautomaton.curium.darkModePre');
  const GUARD_KEY = Symbol.for('com.appautomaton.curium.darkModeContent');
  if (globalThis[GUARD_KEY]) return;
  Object.defineProperty(globalThis, GUARD_KEY, {
    value: true,
    configurable: false,
    enumerable: false,
    writable: false,
  });

  const pre = globalThis[PRE_KEY];
  if (!pre || !pre.nativeSendMessage) return;

  // Restore Chromium's real Promise-returning sendMessage/onMessage after
  // darkreader.min.js's API shim wrapped them.
  try {
    if (typeof chrome !== 'undefined' && chrome.runtime) {
      chrome.runtime.sendMessage = pre.nativeSendMessage;
      if (chrome.runtime.onMessage && pre.nativeAddListener) {
        chrome.runtime.onMessage.addListener = pre.nativeAddListener;
      }
    }
  } catch (_) {}

  const DR = globalThis.DarkReader;
  if (!DR || typeof DR.enable !== 'function' || typeof DR.disable !== 'function') {
    return;
  }

  function sendToBG(payload) {
    return new Promise((resolve, reject) => {
      try {
        let settled = false;
        const finish = (err, res) => {
          if (settled) return;
          settled = true;
          if (err) reject(err); else resolve(res);
        };
        const ret = pre.nativeSendMessage(payload, (response) => {
          const err = chrome.runtime && chrome.runtime.lastError;
          if (err) {
            finish(new Error(err.message || 'Runtime messaging error'));
          } else {
            finish(null, response);
          }
        });
        if (ret && typeof ret.then === 'function') {
          ret.then((res) => finish(null, res), (err) => finish(err));
        }
      } catch (err) {
        reject(err);
      }
    });
  }

  async function curiumBgFetch(request) {
    const url = request && request.url;
    const responseType = (request && request.responseType === 'data-url') ? 'data-url' : 'text';
    if (!url || typeof url !== 'string') {
      throw new Error('Missing fetch URL');
    }
    let parsed;
    try {
      parsed = new URL(url, location.href);
    } catch (_) {
      throw new Error('Invalid fetch URL');
    }

    // Fast path: same-origin CSS reads directly from Blink's cache with zero SW IPC.
    if (responseType === 'text' && parsed.origin === location.origin) {
      try {
        const resp = await window.fetch(parsed.href, { credentials: 'same-origin', cache: 'force-cache' });
        if (resp.ok) {
          return await resp.text();
        }
      } catch (_) {
        // Fall through to service worker fetch.
      }
    }

    const res = await sendToBG({
      type: 'CURIUM_DR_FETCH',
      url: parsed.href,
      responseType,
      mimeType: request.mimeType || '',
    });
    if (!res || !res.ok || typeof res.data !== 'string') {
      throw new Error((res && res.error) || 'Cross-origin stylesheet fetch failed');
    }
    return res.data;
  }

  DR.Plugins = Object.assign({}, DR.Plugins || {}, { fetch: curiumBgFetch });

  // MARK: - Built-in Native Dark Theme Detector (adapted from Dark Reader 4.9.137 detector.ts)

  let detectorObserver = null;
  let detectorReadyListener = null;
  const hintObservers = [];

  function stopDetectors() {
    if (detectorObserver) {
      detectorObserver.disconnect();
      detectorObserver = null;
    }
    if (detectorReadyListener) {
      document.removeEventListener('readystatechange', detectorReadyListener);
      detectorReadyListener = null;
    }
    while (hintObservers.length > 0) {
      try { hintObservers.pop().disconnect(); } catch (_) {}
    }
  }

  function parseAlphaToken(tok) {
    if (tok === undefined || tok === null || tok === '') return 1;
    const v = tok.endsWith('%') ? parseFloat(tok) / 100 : parseFloat(tok);
    return Number.isFinite(v) ? Math.max(0, Math.min(1, v)) : 1;
  }

  /// Parses rgb()/rgba(), color(srgb ...), oklch(), oklab(), and lab() into { l, a }
  /// where l is perceptual/sRGB lightness in [0, 1] and a is alpha in [0, 1].
  function parseColorLightness(cssColor) {
    if (!cssColor || typeof cssColor !== 'string') return null;
    const s = cssColor.trim().toLowerCase();
    if (s === 'transparent') return { l: 0, a: 0 };

    // rgb() / rgba()
    const rgb = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:\s*[,\/]\s*([\d.]+%?))?\s*\)$/.exec(s);
    if (rgb) {
      const r = parseFloat(rgb[1]);
      const g = parseFloat(rgb[2]);
      const b = parseFloat(rgb[3]);
      return {
        l: (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255,
        a: parseAlphaToken(rgb[4]),
      };
    }

    // color(srgb r g b [/ a]) or color(display-p3 r g b [/ a])
    const colorFn = /^color\(\s*(?:srgb|srgb-linear|display-p3)\s+([\d.eE+-]+)\s+([\d.eE+-]+)\s+([\d.eE+-]+)(?:\s*\/\s*([\d.]+%?))?\s*\)$/.exec(s);
    if (colorFn) {
      const r = parseFloat(colorFn[1]);
      const g = parseFloat(colorFn[2]);
      const b = parseFloat(colorFn[3]);
      return {
        l: Math.max(0, Math.min(1, 0.2126 * r + 0.7152 * g + 0.0722 * b)),
        a: parseAlphaToken(colorFn[4]),
      };
    }

    // oklch(L C H [/ a]) or oklab(L a b [/ a]) — L is [0,1] or [0%,100%]
    const ok = /^ok(?:lch|lab)\(\s*([\d.]+%?)\s+[^\/)]+(?:\s*\/\s*([\d.]+%?))?\s*\)$/.exec(s);
    if (ok) {
      const rawL = ok[1];
      const l = rawL.endsWith('%') ? parseFloat(rawL) / 100 : parseFloat(rawL);
      if (Number.isFinite(l)) {
        return { l: Math.max(0, Math.min(1, l)), a: parseAlphaToken(ok[2]) };
      }
    }

    // lab(L a b [/ a]) or lch(L C H [/ a]) — L is [0,100] or [0%,100%]
    const cie = /^(?:lab|lch)\(\s*([\d.]+%?)\s+[^\/)]+(?:\s*\/\s*([\d.]+%?))?\s*\)$/.exec(s);
    if (cie) {
      const rawL = cie[1];
      const l = parseFloat(rawL) / 100;
      if (Number.isFinite(l)) {
        return { l: Math.max(0, Math.min(1, l)), a: parseAlphaToken(cie[2]) };
      }
    }

    return null;
  }

  function getDeclaredDarkTheme() {
    const meta = document.querySelector('meta[name="color-scheme"]');
    if (meta && meta.content) {
      const content = meta.content.trim().toLowerCase();
      if (content === 'dark' || content === 'only dark') return true;
      if (content === 'light' || content === 'only light') return false;
    }
    const root = document.documentElement;
    if (!root) return null;
    const rootDataTheme = (root.dataset && root.dataset.theme || '').toLowerCase();
    const rootColorMode = (root.dataset && root.dataset.colorMode || '').toLowerCase();
    const rootBsTheme = (root.dataset && root.dataset.bsTheme || '').toLowerCase();
    if (
      root.classList.contains('dark') ||
      (document.body && document.body.classList.contains('dark')) ||
      rootDataTheme === 'dark' ||
      rootColorMode === 'dark' ||
      rootBsTheme === 'dark'
    ) {
      return true;
    }
    return null;
  }

  function hasBuiltInDarkThemeHeuristic() {
    const root = document.documentElement;
    if (!root) return false;
    const rootStyle = getComputedStyle(root);
    if (rootStyle.filter.includes('invert(1)') || rootStyle.colorScheme === 'dark') {
      return true;
    }

    const winWidth = window.innerWidth;
    const winHeight = window.innerHeight;
    if (winWidth > 0 && winHeight > 0) {
      const CELL_SIZE = 256;
      const MAX_ROW_COUNT = 4;
      const stepX = Math.max(1, Math.floor(winWidth / Math.min(MAX_ROW_COUNT, Math.max(1, Math.ceil(winWidth / CELL_SIZE)))));
      const stepY = Math.max(1, Math.floor(winHeight / Math.min(MAX_ROW_COUNT, Math.max(1, Math.ceil(winHeight / CELL_SIZE)))));
      const processed = new Set();

      for (let y = Math.floor(stepY / 2); y < winHeight; y += stepY) {
        for (let x = Math.floor(stepX / 2); x < winWidth; x += stepX) {
          const el = document.elementFromPoint(x, y);
          if (!el || processed.has(el) || el.tagName.toLowerCase() === 'img') continue;
          processed.add(el);
          const style = el === root ? rootStyle : getComputedStyle(el);
          const bg = parseColorLightness(style.backgroundColor);
          if (!bg) return false;
          if (bg.a === 1) {
            if (bg.l > 0.6) return false;
          } else {
            const fg = parseColorLightness(style.color);
            if (!fg) return false;
            if (fg.l < 0.4) return false;
          }
        }
      }
    }

    const rootColor = parseColorLightness(rootStyle.backgroundColor);
    if (!rootColor) return false;
    const bodyColor = document.body
      ? parseColorLightness(getComputedStyle(document.body).backgroundColor)
      : { l: 0, a: 0 };
    if (!bodyColor) return false;

    if (rootColor.a === 0 && bodyColor.a === 0) {
      const rootText = parseColorLightness(rootStyle.color);
      if (rootText) {
        return rootText.l > 0.5;
      }
    }

    const rootL = (1 - rootColor.a) + rootColor.a * rootColor.l;
    const finalL = (1 - bodyColor.a) * rootL + bodyColor.a * bodyColor.l;
    return finalL < 0.5;
  }

  function hasSomeNonDarkReaderStyle() {
    if (document.querySelector('meta[name="color-scheme"]')) return true;
    if (document.documentElement.style.backgroundColor || (document.body && document.body.style.backgroundColor)) {
      return true;
    }
    for (const sheet of document.styleSheets) {
      const owner = sheet && sheet.ownerNode;
      if (owner && !(owner.classList && owner.classList.contains('darkreader'))) {
        return true;
      }
    }
    return false;
  }

  function canRunStyleCheck() {
    if (document.body && getDeclaredDarkTheme() != null) return true;
    if (!(
      document.body &&
      document.body.scrollHeight >= 32 &&
      document.body.clientHeight >= 32 &&
      document.body.childElementCount > 0 &&
      hasSomeNonDarkReaderStyle()
    )) {
      return false;
    }
    for (const child of document.body.children) {
      if (child.tagName !== 'SCRIPT' && child.tagName !== 'STYLE' && child.tagName !== 'LINK') {
        return true;
      }
    }
    return false;
  }

  function runHeuristicDarkCheck(callback) {
    const declared = getDeclaredDarkTheme();
    if (declared != null) {
      callback(declared);
      return;
    }

    const drSheets = [];
    for (const s of document.styleSheets) {
      const owner = s && s.ownerNode;
      if (owner && owner.classList && owner.classList.contains('darkreader') && !s.disabled) {
        drSheets.push(s);
        s.disabled = true;
      }
    }
    if (Array.isArray(document.adoptedStyleSheets)) {
      for (const s of document.adoptedStyleSheets) {
        try {
          const first = s.cssRules && s.cssRules[0];
          if (first && first.selectorText && first.selectorText.startsWith('#__darkreader') && !s.disabled) {
            drSheets.push(s);
            s.disabled = true;
          }
        } catch (_) {}
      }
    }

    let isNativeDark = false;
    try {
      isNativeDark = hasBuiltInDarkThemeHeuristic();
    } catch (_) {
      isNativeDark = false;
    }

    for (let i = 0; i < drSheets.length; i++) {
      drSheets[i].disabled = false;
    }
    callback(isNativeDark);
  }

  function elementMatchesHint(el, matchSelector) {
    try {
      if (el && typeof el.matches === 'function' && el.matches(matchSelector)) {
        return true;
      }
      // Support descendant MATCH rules such as TARGET: html, MATCH: link[href*=...].
      if (el && typeof el.querySelector === 'function' && el.querySelector(matchSelector)) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  function startDetectorWithHints(hints, onNativeDarkDetected) {
    let triggered = false;
    const fireOnce = () => {
      if (triggered) return;
      triggered = true;
      stopDetectors();
      onNativeDarkDetected();
    };

    for (let i = 0; i < hints.length; i++) {
      const hint = hints[i];
      if (!hint) continue;
      if (hint.noDarkTheme) return;
      if (hint.systemTheme) {
        if (typeof matchMedia === 'function' && matchMedia('(prefers-color-scheme: dark)').matches) {
          fireOnce();
          return;
        }
        continue;
      }
      if (!hint.target || !Array.isArray(hint.match) || hint.match.length === 0) continue;
      const matchSelector = hint.match.join(', ');

      const watchTarget = (el) => {
        if (elementMatchesHint(el, matchSelector)) {
          fireOnce();
          return;
        }
        const obs = new MutationObserver(() => {
          if (elementMatchesHint(el, matchSelector)) {
            fireOnce();
          }
        });
        obs.observe(el, { attributes: true, childList: true, subtree: true });
        hintObservers.push(obs);
      };

      const existing = (() => {
        try { return document.querySelector(hint.target); } catch (_) { return null; }
      })();
      if (existing) {
        watchTarget(existing);
        if (triggered) return;
      } else if (document.documentElement) {
        const targetObs = new MutationObserver(() => {
          try {
            const found = document.querySelector(hint.target);
            if (found) {
              targetObs.disconnect();
              watchTarget(found);
            }
          } catch (_) {}
        });
        targetObs.observe(document.documentElement, { childList: true, subtree: true });
        hintObservers.push(targetObs);
      }
    }
  }

  function startNativeDarkDetector(hints, onNativeDarkDetected) {
    stopDetectors();
    if (!pre.isTopFrame) return;

    if (Array.isArray(hints) && hints.length > 0) {
      startDetectorWithHints(hints, onNativeDarkDetected);
      return;
    }

    const triggerCheck = () => {
      runHeuristicDarkCheck((isNativeDark) => {
        if (isNativeDark) {
          stopDetectors();
          onNativeDarkDetected();
        }
      });
    };

    // Early check once initial DOM + styles appear; keep readystatechange active until
    // 'complete' so late-arriving external stylesheets or hydrated .dark classes are caught.
    if (canRunStyleCheck()) {
      triggerCheck();
    } else if (document.documentElement) {
      detectorObserver = new MutationObserver(() => {
        if (canRunStyleCheck()) {
          if (detectorObserver) {
            detectorObserver.disconnect();
            detectorObserver = null;
          }
          triggerCheck();
        }
      });
      detectorObserver.observe(document.documentElement, { childList: true, subtree: true });
    }

    if (document.readyState !== 'complete') {
      detectorReadyListener = () => {
        if (document.readyState === 'complete') {
          stopDetectors();
          triggerCheck();
        }
      };
      document.addEventListener('readystatechange', detectorReadyListener);
    }
  }

  // MARK: - Main Lifecycle & Live Update Controller

  let applyGeneration = 0;
  let lastAppliedURL = location.href;

  function syncInjectedThemeColor(bgHex) {
    if (!pre.isTopFrame || !bgHex) return;
    try {
      const existing = document.querySelector('meta[name="theme-color"]:not([data-curium-dr])');
      if (existing) return;
      let meta = document.querySelector('meta[name="theme-color"][data-curium-dr="1"]');
      if (!meta) {
        const head = document.head || document.documentElement;
        if (!head) return;
        meta = document.createElement('meta');
        meta.name = 'theme-color';
        meta.setAttribute('data-curium-dr', '1');
        head.appendChild(meta);
      }
      if (meta.content !== bgHex) {
        meta.content = bgHex;
      }
    } catch (_) {}
  }

  function removeInjectedThemeColor() {
    if (!pre.isTopFrame) return;
    try {
      const meta = document.querySelector('meta[name="theme-color"][data-curium-dr="1"]');
      if (meta) meta.remove();
    } catch (_) {}
  }

  function disableAll() {
    stopDetectors();
    removeInjectedThemeColor();
    try {
      if (DR.isEnabled()) {
        DR.disable();
      }
    } catch (_) {}
  }

  async function applyConfig() {
    const gen = ++applyGeneration;
    lastAppliedURL = location.href;

    if (location.protocol !== 'http:' && location.protocol !== 'https:') {
      disableAll();
      return;
    }

    let plan;
    try {
      plan = await sendToBG({
        type: 'CURIUM_DR_INIT',
        url: location.href,
        isTopFrame: pre.isTopFrame,
      });
    } catch (_) {
      return;
    }

    if (gen !== applyGeneration) return;

    if (!plan || plan.action !== 'enable') {
      disableAll();
      return;
    }

    if (!plan.forceDark && document.querySelector('meta[name="darkreader-lock"]')) {
      disableAll();
      return;
    }

    stopDetectors();

    try {
      DR.enable(plan.theme, plan.fix || null);
      syncInjectedThemeColor(plan.bgHex);
    } catch (_) {
      return;
    }

    // Auto-yield to sites with native dark themes unless explicitly forced dark or using Paper preset.
    if (!plan.forceDark && plan.isDarkScheme) {
      const capturedGen = gen;
      startNativeDarkDetector(plan.detectorHints, () => {
        if (capturedGen !== applyGeneration) return;
        disableAll();
        sendToBG({ type: 'CURIUM_DR_NATIVE_DARK', isNativeDark: true }).catch(() => {});
      });
    }
  }

  // Live zero-reload updates triggered by Swift UI via the private per-profile event channel.
  // Calling preventDefault() signals back to the Swift caller (via C++ blink::Event) that
  // the content script is mounted in this document, without touching DOM attributes.
  document.addEventListener(pre.pingEventName, (ev) => {
    try { ev.preventDefault(); } catch (_) {}
    applyConfig();
  });

  // Track SPA path changes (popstate / hashchange) in case URL-specific rules change.
  const handleNavigationHint = () => {
    if (location.href !== lastAppliedURL) {
      applyConfig();
    }
  };
  window.addEventListener('popstate', handleNavigationHint);
  window.addEventListener('hashchange', handleNavigationHint);

  applyConfig();
})();
"""#

    // MARK: - Disk Materialization & Live Config Sync

    struct MaterializeResult: Sendable {
        let directory: URL
        let pingEventName: String
        let didRebuildStaticFiles: Bool
    }

    static func bundleResourceURL(name: String, ext: String, bundle: Bundle = .main) -> URL? {
        if let direct = bundle.url(forResource: name, withExtension: ext) {
            return direct
        }
        return bundle.url(forResource: name, withExtension: ext, subdirectory: "DarkReader")
    }

    static func computeStaticSignature(
        pingEventName: String,
        resourceURLs: [URL]
    ) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(manifestVersion.utf8))
        hasher.update(data: Data(darkReaderVersion.utf8))
        hasher.update(data: Data(pingEventName.utf8))
        hasher.update(data: Data(manifestJSON.utf8))
        hasher.update(data: Data(makeBootstrapPreScript(pingEventName: pingEventName).utf8))
        hasher.update(data: Data(backgroundServiceWorkerScript.utf8))
        hasher.update(data: Data(contentScript.utf8))
        for url in resourceURLs {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                hasher.update(data: Data("\(url.lastPathComponent):\(size.int64Value)".utf8))
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func materialize(
        into trustedUnpackedRoot: URL,
        snapshot: CuriumDarkModeRuntimeSnapshot,
        bundle: Bundle = .main
    ) throws -> MaterializeResult {
        let fm = FileManager.default
        try fm.createDirectory(at: trustedUnpackedRoot, withIntermediateDirectories: true)

        let targetDir = trustedUnpackedRoot.appending(path: directoryName, directoryHint: .isDirectory)
        let pingURL = targetDir.appending(path: pingChannelFileName, directoryHint: .notDirectory)

        let pingEventName: String
        if let existingPing = try? String(contentsOf: pingURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           isValidPingEventName(existingPing) {
            pingEventName = existingPing
        } else {
            pingEventName = generatePingEventName()
        }

        var resolvedResources: [(filename: String, url: URL)] = []
        for item in bundledResourceFiles {
            guard let url = bundleResourceURL(name: item.name, ext: item.ext, bundle: bundle) else {
                throw CocoaError(
                    .fileNoSuchFile,
                    userInfo: [NSLocalizedDescriptionKey: "Missing bundled Dark Reader resource: \(item.name).\(item.ext)"]
                )
            }
            resolvedResources.append((filename: "\(item.name).\(item.ext)", url: url))
        }

        let signature = computeStaticSignature(
            pingEventName: pingEventName,
            resourceURLs: resolvedResources.map(\.url)
        )
        let stampURL = targetDir.appending(path: versionStampFileName, directoryHint: .notDirectory)
        let manifestURL = targetDir.appending(path: "manifest.json", directoryHint: .notDirectory)
        let bgURL = targetDir.appending(path: "bg.js", directoryHint: .notDirectory)
        let contentURL = targetDir.appending(path: "dark_mode_content.js", directoryHint: .notDirectory)
        let preURL = targetDir.appending(path: "bootstrap_pre.js", directoryHint: .notDirectory)

        let staticUpToDate = fm.fileExists(atPath: manifestURL.path)
            && fm.fileExists(atPath: bgURL.path)
            && fm.fileExists(atPath: contentURL.path)
            && fm.fileExists(atPath: preURL.path)
            && resolvedResources.allSatisfy {
                fm.fileExists(atPath: targetDir.appending(path: $0.filename, directoryHint: .notDirectory).path)
            }
            && (try? String(contentsOf: stampURL, encoding: .utf8)) == signature

        if staticUpToDate {
            try writeRuntimeConfig(snapshot, intoExtensionDirectory: targetDir)
            return MaterializeResult(
                directory: targetDir,
                pingEventName: pingEventName,
                didRebuildStaticFiles: false
            )
        }

        let stagingDir = trustedUnpackedRoot.appending(
            path: ".\(directoryName).staging-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? fm.removeItem(at: stagingDir) }

        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try Data(manifestJSON.utf8).write(
            to: stagingDir.appending(path: "manifest.json", directoryHint: .notDirectory),
            options: .atomic
        )
        let preScript = makeBootstrapPreScript(pingEventName: pingEventName)
        try Data(preScript.utf8).write(
            to: stagingDir.appending(path: "bootstrap_pre.js", directoryHint: .notDirectory),
            options: .atomic
        )
        try Data(backgroundServiceWorkerScript.utf8).write(
            to: stagingDir.appending(path: "bg.js", directoryHint: .notDirectory),
            options: .atomic
        )
        try Data(contentScript.utf8).write(
            to: stagingDir.appending(path: "dark_mode_content.js", directoryHint: .notDirectory),
            options: .atomic
        )
        for item in resolvedResources {
            let dst = stagingDir.appending(path: item.filename, directoryHint: .notDirectory)
            try fm.copyItem(at: item.url, to: dst)
        }
        try writeRuntimeConfig(snapshot, intoExtensionDirectory: stagingDir)
        try Data(pingEventName.utf8).write(
            to: stagingDir.appending(path: pingChannelFileName, directoryHint: .notDirectory),
            options: .atomic
        )
        try Data(signature.utf8).write(
            to: stagingDir.appending(path: versionStampFileName, directoryHint: .notDirectory),
            options: .atomic
        )

        if fm.fileExists(atPath: targetDir.path) {
            _ = try fm.replaceItemAt(targetDir, withItemAt: stagingDir)
        } else {
            try fm.moveItem(at: stagingDir, to: targetDir)
        }

        return MaterializeResult(
            directory: targetDir,
            pingEventName: pingEventName,
            didRebuildStaticFiles: true
        )
    }

    static func writeRuntimeConfig(
        _ snapshot: CuriumDarkModeRuntimeSnapshot,
        intoExtensionDirectory extensionDir: URL
    ) throws {
        let data = try snapshot.jsonData()
        let configURL = extensionDir.appending(path: runtimeConfigFileName, directoryHint: .notDirectory)
        if (try? Data(contentsOf: configURL)) == data {
            return
        }
        try data.write(to: configURL, options: .atomic)
    }

    // MARK: - Profile-Aware Runtime Bootstrap & Live Sync

    private struct TrustedInstallOutcome: Sendable {
        let id: String?
        let isEnabled: Bool
        let error: NSError?
    }

    private struct InstalledRootInfo: Sendable {
        let canonicalRoot: String
        let directory: URL
        let pingEventName: String
    }

    /// Tracks verified, live-loaded installations keyed by canonical `TrustedUnpackedExtensions`
    /// root path. Always invalidated on `CuriumExtensionStore.shutdown()` (profile hot-swap
    /// teardown) and verified against `manager.extensions()` before trusting a cached hit.
    @MainActor private static var installedRoots: [String: (directory: URL, pingEventName: String)] = [:]
    @MainActor private static var inFlightRootTasks: [String: Task<InstalledRootInfo?, Never>] = [:]
    @MainActor private static var activeRootPath: String?

    @MainActor
    static var activePingEventName: String? {
        guard let activeRootPath else { return nil }
        return installedRoots[activeRootPath]?.pingEventName
    }

    /// Clears cached registration state when an outgoing BrowserContext shuts down
    /// (e.g. during zero-restart `switchToProfile` A -> B -> A).
    @MainActor
    static func invalidateInstalledState() {
        installedRoots.removeAll()
        activeRootPath = nil
    }

    @MainActor
    private static func isLoadedAndEnabled(
        in manager: any CrIOSExtensionManagingV1
    ) -> Bool {
        guard let list = try? manager.extensions() else { return false }
        return list.contains { entry in
            (entry["id"] as? String) == extensionID
                && (entry["version"] as? String) == manifestVersion
                && (entry["enabled"] as? Bool) == true
        }
    }

    @MainActor
    private static func syncStoreDarkReaderCoexistence(
        from manager: any CrIOSExtensionManagingV1,
        store: CuriumDarkModeStore
    ) {
        guard let list = try? manager.extensions() else { return }
        let storeEnabled = list.contains { entry in
            (entry["id"] as? String) == CuriumDarkModeStore.storeDarkReaderExtensionID
                && (entry["enabled"] as? Bool) == true
        }
        store.setStoreDarkReaderActive(storeEnabled)
    }

    @MainActor
    static func ensureInstalled(
        using manager: any CrIOSExtensionManagingV1,
        store: CuriumDarkModeStore = .shared,
        onInstalled: (@MainActor () -> Void)? = nil
    ) async {
        var dirError: NSError?
        if let rootPath = CuriumTrustedUnpackedExtensionsDirectory(manager, &dirError),
           !rootPath.isEmpty {
            let canonical = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL.path
            if let installed = installedRoots[canonical], isLoadedAndEnabled(in: manager) {
                activeRootPath = canonical
                syncStoreDarkReaderCoexistence(from: manager, store: store)
                try? writeRuntimeConfig(store.runtimeSnapshot, intoExtensionDirectory: installed.directory)
                onInstalled?()
                return
            }
            // Stale entry (e.g. context was torn down or reloaded): evict and reinstall.
            installedRoots.removeValue(forKey: canonical)

            let outcome: InstalledRootInfo?
            if let existingTask = inFlightRootTasks[canonical] {
                outcome = await existingTask.value
            } else {
                let task = Task<InstalledRootInfo?, Never> { @MainActor in
                    let result = await installWithRetry(using: manager, store: store)
                    if let result {
                        installedRoots[result.canonicalRoot] = (result.directory, result.pingEventName)
                        activeRootPath = result.canonicalRoot
                    }
                    return result
                }
                inFlightRootTasks[canonical] = task
                outcome = await task.value
                inFlightRootTasks.removeValue(forKey: canonical)
            }
            if outcome != nil {
                onInstalled?()
            }
            return
        }

        // Manager not ready yet during early boot: retry with backoff.
        let bootstrapKey = "__pending_bootstrap__"
        let outcome: InstalledRootInfo?
        if let existingTask = inFlightRootTasks[bootstrapKey] {
            outcome = await existingTask.value
        } else {
            let task = Task<InstalledRootInfo?, Never> { @MainActor in
                let result = await installWithRetry(using: manager, store: store)
                if let result {
                    installedRoots[result.canonicalRoot] = (result.directory, result.pingEventName)
                    activeRootPath = result.canonicalRoot
                }
                return result
            }
            inFlightRootTasks[bootstrapKey] = task
            outcome = await task.value
            inFlightRootTasks.removeValue(forKey: bootstrapKey)
        }
        if outcome != nil {
            onInstalled?()
        }
    }

    /// Writes the latest `runtime_config.json` into the active profile's extension directory
    /// and notifies all live tabs via the unguessable per-profile event channel.
    /// Never populates `installedRoots` (which only tracks verified live installations).
    @MainActor
    static func syncRuntimeConfig(
        _ snapshot: CuriumDarkModeRuntimeSnapshot,
        using manager: (any CrIOSExtensionManagingV1)?,
        liveTabs: [CuriumTabModel],
        reloadUnmountedActiveTabs: Bool = false
    ) {
        var dir: URL?
        var pingEventName: String?

        if let manager,
           let rootPath = CuriumTrustedUnpackedExtensionsDirectory(manager, nil),
           !rootPath.isEmpty {
            let canonical = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL.path
            if let entry = installedRoots[canonical] {
                dir = entry.directory
                pingEventName = entry.pingEventName
            } else {
                let candidateDir = URL(fileURLWithPath: canonical, isDirectory: true)
                    .appending(path: directoryName, directoryHint: .isDirectory)
                if FileManager.default.fileExists(atPath: candidateDir.path) {
                    dir = candidateDir
                }
            }
        } else if let activeRootPath, let entry = installedRoots[activeRootPath] {
            dir = entry.directory
            pingEventName = entry.pingEventName
        }

        if let dir {
            do {
                try writeRuntimeConfig(snapshot, intoExtensionDirectory: dir)
            } catch {
                log.error("Failed to write Dark Mode runtime_config.json: \(error.localizedDescription, privacy: .public)")
            }
        }

        guard let pingEventName, isValidPingEventName(pingEventName) else { return }
        broadcastLiveUpdate(
            pingEventName: pingEventName,
            to: liveTabs,
            reloadUnmountedTabsForSnapshot: reloadUnmountedActiveTabs ? snapshot : nil
        )
    }

    @MainActor
    static func broadcastLiveUpdate(
        pingEventName: String,
        to tabs: [CuriumTabModel],
        reloadUnmountedTabsForSnapshot snapshot: CuriumDarkModeRuntimeSnapshot? = nil
    ) {
        guard isValidPingEventName(pingEventName) else { return }
        let script = "(() => { const ev = new Event('\(pingEventName)', { cancelable: true }); return !document.dispatchEvent(ev); })();"
        for tab in tabs {
            guard tab.engine != nil, let url = tab.url ?? tab.engine?.currentURL, !tab.isShowingPDF else { continue }
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
            let shouldReloadIfUnmounted: Bool = {
                guard let snapshot, !snapshot.storeDarkReaderActive else { return false }
                guard let host = CuriumDarkModeHostNormalizer.normalizedHost(from: url) else { return false }
                if snapshot.forceLightHosts.contains(host) { return false }
                if snapshot.forceDarkHosts.contains(host) { return true }
                return snapshot.isGloballyActive
            }()
            Task { @MainActor in
                let results = try? await tab.evaluateJavaScriptInIsolatedWorld(script, allFrames: true)
                guard shouldReloadIfUnmounted else { return }
                let mainFrame = results?.first { $0.isMainFrame }
                let handled: Bool = {
                    if let mainFrame, case .bool(let value) = mainFrame.result {
                        return value
                    }
                    return false
                }()
                if !handled {
                    log.notice("CuriumDarkMode reloading pre-install tab \(tab.id, privacy: .public) url=\(url.host() ?? "-", privacy: .public)")
                    tab.engine?.reload()
                }
            }
        }
    }

    @MainActor
    private static func installWithRetry(
        using manager: any CrIOSExtensionManagingV1,
        store: CuriumDarkModeStore
    ) async -> InstalledRootInfo? {
        let totalAttempts = retryBackoffs.count + 1
        for attempt in 0..<totalAttempts {
            var dirError: NSError?
            let rootPath = CuriumTrustedUnpackedExtensionsDirectory(manager, &dirError)
            guard let rootPath, !rootPath.isEmpty else {
                let err = dirError ?? NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
                if err.domain == NSCocoaErrorDomain && err.code == NSFeatureUnsupportedError {
                    return nil
                }
                if isTransientStartupError(err), attempt < retryBackoffs.count {
                    try? await Task.sleep(for: retryBackoffs[attempt])
                    continue
                }
                log.error("CuriumDarkMode trusted root failed: \(err.localizedDescription, privacy: .public)")
                return nil
            }

            // Wait if 0076 RestoreSignedImports is still restoring Store extensions so
            // our coexistence check observes the real restored extension list.
            var extListError: NSError?
            let currentExtensions: [[String: Any]]?
            do {
                currentExtensions = try manager.extensions()
            } catch {
                extListError = error as NSError
                currentExtensions = nil
            }
            if let extListError, isTransientStartupError(extListError), attempt < retryBackoffs.count {
                try? await Task.sleep(for: retryBackoffs[attempt])
                continue
            }
            if let currentExtensions {
                let storeEnabled = currentExtensions.contains { entry in
                    (entry["id"] as? String) == CuriumDarkModeStore.storeDarkReaderExtensionID
                        && (entry["enabled"] as? Bool) == true
                }
                store.setStoreDarkReaderActive(storeEnabled)
            }

            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
            let materialized: MaterializeResult
            do {
                materialized = try materialize(into: rootURL, snapshot: store.runtimeSnapshot)
            } catch {
                log.error("CuriumDarkMode materialize failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }

            if !materialized.didRebuildStaticFiles,
               let existing = currentExtensions?.first(where: { ($0["id"] as? String) == extensionID }),
               (existing["version"] as? String) == manifestVersion {
                if (existing["enabled"] as? Bool) != true {
                    try? manager.setExtensionWithID(extensionID, enabled: true)
                }
                log.notice("CuriumDarkMode already installed (id=\(extensionID, privacy: .public))")
                return InstalledRootInfo(
                    canonicalRoot: rootURL.path,
                    directory: materialized.directory,
                    pingEventName: materialized.pingEventName
                )
            }

            let outcome = await installTrustedDirectory(materialized.directory.path, using: manager)
            if outcome.error == nil {
                let installedID = outcome.id ?? extensionID
                if !outcome.isEnabled {
                    try? manager.setExtensionWithID(installedID, enabled: true)
                }
                // Re-sync Store Dark Reader coexistence in case it finished restoring concurrently.
                syncStoreDarkReaderCoexistence(from: manager, store: store)
                try? writeRuntimeConfig(store.runtimeSnapshot, intoExtensionDirectory: materialized.directory)
                log.notice("CuriumDarkMode installed cleanly (id=\(installedID, privacy: .public))")
                return InstalledRootInfo(
                    canonicalRoot: rootURL.path,
                    directory: materialized.directory,
                    pingEventName: materialized.pingEventName
                )
            }

            let nsError = outcome.error ?? NSError(
                domain: "CuriumDarkModeExtension",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Trusted extension install returned no result."]
            )
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFeatureUnsupportedError {
                return nil
            }
            if !materialized.didRebuildStaticFiles,
               let existing = (try? manager.extensions())?.first(where: { ($0["id"] as? String) == extensionID }) {
                if (existing["enabled"] as? Bool) != true {
                    try? manager.setExtensionWithID(extensionID, enabled: true)
                }
                return InstalledRootInfo(
                    canonicalRoot: rootURL.path,
                    directory: materialized.directory,
                    pingEventName: materialized.pingEventName
                )
            }
            if isTransientStartupError(nsError), attempt < retryBackoffs.count {
                try? await Task.sleep(for: retryBackoffs[attempt])
                continue
            }
            log.error("CuriumDarkMode install failed: \(nsError.localizedDescription, privacy: .public)")
            return nil
        }
        return nil
    }

    @MainActor
    private static func installTrustedDirectory(
        _ path: String,
        using manager: any CrIOSExtensionManagingV1
    ) async -> TrustedInstallOutcome {
        await withCheckedContinuation { continuation in
            CuriumInstallTrustedUnpackedExtension(manager, path) { result, error in
                let id = result?["id"] as? String
                let isEnabled = (result?["enabled"] as? Bool) ?? false
                let nsError = error as NSError?
                continuation.resume(returning: TrustedInstallOutcome(id: id, isEnabled: isEnabled, error: nsError))
            }
        }
    }

    private static func isTransientStartupError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFeatureUnsupportedError {
            return false
        }
        let desc = error.localizedDescription.lowercased()
        if desc.contains("restoring installed extensions")
            || desc.contains("not ready")
            || desc.contains("not initialized")
            || desc.contains("no valid non-otr")
            || desc.contains("already in progress") {
            return true
        }
        if error.domain == "CrIOSExtensionManagerErrorDomain" {
            return error.code == 3 || error.code == 5
        }
        return false
    }
}
