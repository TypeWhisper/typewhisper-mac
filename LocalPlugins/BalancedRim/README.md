# Balanced Rim — native local plugin

Experimental screen-edge dictation indicator for the direct-distribution TypeWhisper 1.8.3 on Apple Silicon. This is the plugin workaround, separate from the full application modification on `feature/balanced-rim`. It uses the installed TypeWhisperPluginSDK framework and does not modify or re-sign the host application.

## Install the prebuilt plugin

1. Download `dist/BalancedRimPlugin-arm64.zip` and `dist/SHA256SUMS.txt` from this branch. Verify the ZIP with `shasum -a 256 -c SHA256SUMS.txt` in its download folder.
2. Quit TypeWhisper, extract the ZIP with Archive Utility, and place `BalancedRimPlugin.bundle` in `~/Library/Application Support/TypeWhisper/Plugins/`. Do not replace a running plugin; quit the host first.
3. Relaunch TypeWhisper, enable Balanced Rim in the plugin settings, and enable the **authenticated** local API server in Settings → Advanced. The plugin uses the local discovery file and loopback-only status endpoint to stop the meter on cancellation. Do not disable API authentication.
4. Open Balanced Rim in Settings, or use Integrations → Balanced Rim → Preview Balanced Rim. Optionally set Appearance → Indicator → Visibility to Never to remove the original pill. This also affects Recorder visibility. Restore the original visibility if disabling the plugin.

The archive is the ad-hoc-signed local development build tested with TypeWhisper 1.8.3. It is not notarized; macOS may refuse to load a downloaded bundle. If so, prefer building locally from reviewed source, not disabling system security. Other host versions and Intel Macs are untested.

## Build without full Xcode

Requires Apple Silicon, the matching installed TypeWhisper 1.8.3 application, Swift 6.4 Command Line Tools, Python 3 and the upstream `v1.8.3` Git tag. No network dependencies or model downloads are used by the build. From this directory, run `./build.sh`. The script creates an archive in `build/`, verifies its signature, and tests loading against the installed framework. It does not install or change preferences. If needed, fetch the upstream tag before going offline.

## Behavior and limits

- 9-point solid rim, 0.7-point Gaussian blur, 18-point corner radius; thickness and radius sliders, preview controls and reset.
- Speaking/silence from a level-only second microphone meter (can be disabled); the meter starts only during dictation and does not save or send audio. A separate input session may conflict with particular audio devices.
- Success/error via host events; cue amplitude envelopes from existing sound selections. Exact audio-device latency and end-to-end spoken insertion are not fully validated. The local API watchdog handles no-speech and cancellation paths.
- The plugin uses the host's existing display preferences. The host retains its own original indicator controls; no Appearance picker injection is attempted.

To uninstall, disable the plugin, quit TypeWhisper, remove the bundle from Plugins, restore the previous Appearance indicator visibility and optionally restore the previous API-server preference. No model or history data is included in this repository directory.
