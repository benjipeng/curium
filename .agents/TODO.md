# Curium TODO

The single ledger of open work. Check an entry against git before acting on it, and
update this file in the same change that starts, finishes, or reshapes the work.
Entries follow the [iteration lifecycle](../AGENTS.md#iteration-lifecycle): fix on
the pinned engine first, translate to `patches/` once proven.

## Pinned

- **Repository:** `benjipeng/curium` (single branch `main`).
- **Kernel:** `Kernel 45` (`Kernel.lock` → branch `feat/m160-beta-trim` commit `b1559f4`, CI run `47452500564`, artifact `15903119476`, IPA SHA-256 `6eac0a0ff59fbec67c9ededfcc98a360c1f6e816f54a4f7c94e78fd75c263531`, Chromium `160.0.8195.7`), patches `0001`–`0116` (105 active patches, Lottie dropped), `EngineContract` v4.
- **App Release:** `0.1.21` build `36` (`Curium-0.1.21-b36-arm64.ipa`, `sdk 27.2`, built-in Dark Reader `4.9.137` native dark mode + independent App Appearance; prior GitHub Release tag `curium-v0.1.21-b34`).

## Open Work

- [ ] **Verify smaller initial Wasm reservations on TXM (`ac_duo`, `0001`).**
  `0001` targets at most 8 MiB for a module's first reservation (Simulator verified `256` JS ↔ Wasm calls under `Native MAP_JIT`). On physical `ac_duo`, compare a large module and repeated tab/worker loads against Kernel 40 before resizing the 64 MiB pool. This V8 pin requires global jitless for DrumBrake; crossing its committed-code cap is fatal.
- [ ] **Pure-Swift MPEG-DASH (`.mpd`) downloader (deferred from Kernel 44).**
  Standalone app-side PR gated upfront on `avc1`/`hvc1` + `mp4a` fMP4 codecs (rejecting VP9/AV1+Opus incompatible with `AVAssetExportPresetPassthrough`).
- [ ] **`extensions/tabs.json` schema expansion (next engine wave).**
  Deferred from Kernel 44 to avoid `ios_api_json_strings` codegen churn; batch into the next engine wave.
- [ ] **Track `UIWindow` appearance override in `0021-ios-sideload-dark-mode.patch` (landed for Kernel 46, pending `Kernel.lock` repin).**
  Updated `OsSettingsProviderIOS` to resolve active `UIWindow.overrideUserInterfaceStyle` / `traitCollection.userInterfaceStyle` and observe window trait changes alongside `UIWindowScene`.
- [ ] **Stamp `com.apple.runningboard.can-suspend-locked` in Chromium storage layers on `IS_IOS` (landed in `0117` for Kernel 46, pending `Kernel.lock` repin).**
  Stamps `com.apple.runningboard.can-suspend-locked` (read-before-write to avoid APFS metadata churn) in `base/files/file_posix.cc` (`CallFcntlFlock`, covering `base::File::Lock` and LevelDB `ChromiumEnv::LockFile` → `FilesystemImpl::LockFileLocal`) and `sql/vfs_wrapper.{h,cc}` (`Open` + `ShmMap` for DB/`-wal`/`-shm`/`-journal`). Exit condition: retire the downstream background `(dev_t, ino_t)`-cached inode scan bridge in `CuriumFingerprintProfileStorage.stampChromiumSuspendLockedAttributes` once `Kernel.lock` repins to Kernel 46.
- [x] **Bound generated code cache & evaluate disabling Chromium `History` SQLite (landed in `0117` for Kernel 46).**
  Capped `IOSContentBrowserClient::GetGeneratedCodeCacheSettings` at `64 MiB` (`0117`). Kept `prefs::kSavingBrowserHistoryDisabled = false` after tracing M160.43 upstream: `FaviconServiceImpl` unconditionally opens `History` SQLite (`CHECK(history_service_)`), and `ExpireHistoryBackend` only prunes `ON_VISIT` favicons written by `WebFaviconDriver` when expiring `HistoryDatabase` rows, so disabling history writes would leave `Favicons` SQLite growing unboundedly without avoiding the `History` DB open.

## Live Hooks

Permanent shell-side runtime guards in `Curium/Engine/CuriumRuntime.m` (all temporary Kernel 35 and Kernel 40 workarounds are retired).

| Hook | Effect | Exit |
| --- | --- | --- |
| `CrIOSEngineBootstrap` launch, hot-swap & policy bridge | Probes `EngineContract` v4 capabilities, configures bounded launch JSON (schema v1..3; `EngineContract` v4 accepts 1..4) before `ChromeMain` (failing closed on rejection), drives hot runtime privacy policy (`policySchemaVersion: 1`, `applyRuntimePolicyJSON:error:`) and zero-restart `switchToProfile`. | Permanent shell ↔ engine contract. |
| `-[NSProcessInfo arguments]` | Adds launch switches: Google features off, `--disable-sync`, bounded caches (`--disk-cache-size=104857600`, `--media-cache-size=67108864`), `--disable-breakpad`, `--disable-metrics`, `--disable-metrics-reporting`, JIT mode, Skia Graphite off on Simulator, desktop zero-touch macOS switches (`--touch-events=disabled`, `--disable-blink-features=TouchEventFeatureDetection`, `--enable-blink-features=KeyboardLock`, `--js-flags=--max-old-space-size=2048`), and legacy Kernel 39–42 fallbacks. | Permanent channel. |
| `V8IOSJitPrepareForProcess` pre-`ChromeMain` probe | Prepares V8's iOS TXM / Simulator JIT pool before Crashpad installs exception handlers. | Permanent: shell-controlled JIT preference. |
| `+[MetricsMediator logLaunchMetricsWithStartupInformation:connectedScenes:]` | No-op. Launch metrics walk Chrome's tab model for uploads Curium never makes. | None planned. |

## Environment

- The `iPhone Duo` simulator device type has `PiPOverlay` and `PiPPinned` set to `true` (original saved as `capabilities.plist.orig`). Xcode updates overwrite it.
- Simulator PiP fails with `-1003` when its renderer produces no frame; verify PiP playback on `ac_duo`.
- Simulator SpringBoard shows no Now Playing island for in-simulator audio; use `tools/simulator/island-probe` to widen `.occlusion`.
