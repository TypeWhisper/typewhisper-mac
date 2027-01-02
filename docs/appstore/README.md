# TypeWhisper for the Mac App Store

The Mac App Store edition ships the regular TypeWhisper app through the Mac App
Store. Instead of a separate reimplementation, it compiles the same app sources
with the `APPSTORE` compilation condition, the App Sandbox and a fixed set of
first-party plugins. The direct-distribution app (`TypeWhisper.xcodeproj`) is
unaffected by `APPSTORE` code.

## Decisions

| Topic | Decision |
|---|---|
| Code base | One repository for both editions. App Store differences live in `AppStore/` and in small `#if APPSTORE` blocks in shared files; keep them minimal and explain why in a comment. |
| Store record | Universal purchase with the iOS app: bundle ID `com.typewhisper.typewhisper-app`, App Store Connect app `6759319267`. |
| Business model | Free download with Premium in-app purchases shared with iOS (`com.typewhisper.premium.individual.monthly`, `com.typewhisper.premium.individual.lifetime`, subscription group "TypeWhisper Premium"). |
| Text insertion | The text is copied and the user presses Cmd+V. With Premium, a macOS service inserts it directly (see [Direct insertion](#direct-insertion)). App Review rejected pasting through `CGEvent.post` (TCC "PostEvent", listed under Accessibility) for 1.9.0 under guideline 2.4.5, after approving it in 1.8. The binary contains no code that posts keys or uses the Accessibility API. |
| Architectures | Universal. Plugins that need Apple silicon (MLX, Core ML, ONNX) are built for arm64 only and hidden on Intel Macs. The ONNX Runtime framework that only the ONNX plugins load is arm64-only too. |
| Plugins | First-party plugins are signed into `Contents/PlugIns`. Nothing is downloaded or loaded from outside the app bundle (guideline 2.5.2). |

## Layout

| Path | Purpose |
|---|---|
| `appstore-project.yml` | XcodeGen spec for `TypeWhisperAppStore.xcodeproj` (generated, not committed). |
| `AppStore/Config/AppStore.xcconfig` | Bundle ID, app group, versions. Local overrides go into `AppStore.local.xcconfig`. |
| `AppStore/Resources/` | Info.plist, entitlements, bundled plugin catalog, StoreKit configuration for local testing (not copied into the app). |
| `AppStore/Sources/` | Swift code that only exists in the App Store edition. |
| `AppStore/Tests/` | `TypeWhisperAppStoreTests`, unit tests hosted by the App Store app. |
| `scripts/appstore/` | Project generation, plugin catalog, audit and release scripts. |

## Build

All helpers live in `scripts/appstore/` and work from any checkout or worktree;
output goes to that checkout's `build/` folder.

```sh
# Build, sign with your Apple Development identity and launch the sandboxed app
scripts/appstore/build-dev.sh --run

# Same with fresh privacy permissions, in German, with Parakeet installed
scripts/appstore/build-dev.sh --run --reset-permissions --language de \
  --install-plugin com.typewhisper.parakeet

# Relaunch the last build without building
scripts/appstore/build-dev.sh --relaunch

# Fast unsigned compile check
scripts/appstore/build-dev.sh --check

# Universal Release build and App Store audit (what TestFlight runs)
scripts/appstore/release-audit.sh

# Archive, sign and export for TestFlight on this Mac; --upload sends it
scripts/appstore/testflight-local.sh [--upload]
```

Local Debug builds are a separate variant, **TypeWhisper App Store Dev**
(`com.typewhisper.typewhisper-app.dev`), with their own privacy permissions,
container and keychain items. Release builds are **TypeWhisper**
(`com.typewhisper.typewhisper-app`).

`build-dev.sh` signs without a provisioning profile and therefore uses
`TypeWhisperAppStore-Local.entitlements`: iCloud, Sign in with Apple and real
purchases need a TestFlight build. Every worktree builds the same bundle ID, so
launching quits any running App Store Dev build first. `--language` and
`--install-plugin` apply to that launch only.

Run the unit tests in Xcode or with `xcodebuild ... test` on the generated
`TypeWhisperAppStore.xcodeproj`. Xcode registers every build with macOS, and its
insertion keys then take F keys on your Mac. `build-dev.sh` and `release-audit.sh`
undo that. After building or testing in Xcode or with `xcodebuild`, run
`scripts/appstore/unregister_builds.sh [folder with the build output]`.

After changing the plugin set in
`appstore-project.yml`, refresh the marketplace metadata with
`scripts/appstore/update_plugin_catalog.py`.

The audit checks bundle ID, Info.plist keys, bundled components against
`AppStorePluginCatalog.json`, linked frameworks (including a single ONNX
Runtime), architectures and, for signed builds, entitlements. Process-launch
imports fail in plugins and plugin-only frameworks and are reported as warnings
for the host app.

## Release

The `appstore` job in `.github/workflows/build.yml` compiles the edition (Debug,
arm64, unsigned) for every pull request, so changes that break the `APPSTORE`
build fail in the pull request that introduces them. The universal Release
binary and the audit run in the TestFlight workflow and in `release-audit.sh`.

`.github/workflows/appstore-testflight.yml` (manual or nightly at 02:30 UTC, `main` only; a manual run can build a release tag on `main`) archives with
manual signing, audits the signed archive, exports a `.pkg` and uploads it to
App Store Connect app `6759319267` when `confirm_upload` is set. Nightly runs upload
to the internal TestFlight group whenever `main` changed since the last nightly
upload; TestFlight thus replaces the direct app's daily and release-candidate
channels (internal group: daily, external group: release candidates). It needs
these secrets in the `app-store` environment:

| Secret | Content |
|---|---|
| `MACOS_SIGNING_P12` | Base64 `.p12` with the Apple Distribution and Mac Installer Distribution identities |
| `MACOS_SIGNING_PASSWORD` | Password of that `.p12` |
| `APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_API_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY_P8` | App Store Connect API key (App Manager) |
| `PREMIUM_MAC_DEPLOY_KEY` | Read-only deploy key for the app modules |

The workflow replaces the stub at `Packages/TypeWhisperModules` with the module
commit in `.github/premium-mac.ref`, and the audit (`--require-modules`) fails if
the stub is still linked. Pull requests and local builds use the stub. If the
archive fails, `print_archive_errors.sh` prints the errors outside the modules and
counts the ones inside, because the workflow log is public. A local upload needs
the modules at `Packages/TypeWhisperModules` too.

Both the workflow and `scripts/appstore/testflight-local.sh` create
`MAC_APP_STORE` profiles for the app, the widget and the Finder action with
`scripts/appstore/create_app_store_profile.rb`. Active profiles are reused.
A capability change on the App ID, also one for the iOS app, makes its profiles
invalid, and the script replaces them. Recreate active profiles
(`recreate_profiles` input or `--recreate-profiles`) only when needed, because
that revokes them for every other signer.

Both editions ship every release under the same version, built from the same
commit. The direct app's version lives in `TypeWhisper.xcodeproj`, the App Store
edition's in `AppStore/Config/AppStore.xcconfig`; bump both in one pull request.
`scripts/check_app_version_sync.py` fails CI when they differ, and the direct
release workflow refuses a tag that names another version. A release goes like this:

1. Pick the release commit on `main`, run `scripts/appstore/release-audit.sh` and
   tag it as a release candidate (`git tag v1.8.0-rc1 <commit>`, then push the tag).
   Sparkle ships it on the release-candidate channel.
   Sparkle reads `docs/release-notes/<version>.md` at the tag; App Store updates
   take their "What's New" text from `fastlane/appstore-metadata/<locale>/release_notes.txt`.
2. Run the TestFlight workflow on `main` with `release_tag: v1.8.0-rc1` and
   `confirm_upload`. It builds the tag, which must be on `main`, and checks the
   version again. Submit that build with manual release.
   The tag needs `.github/premium-mac.ref`; the workflow cannot build tags from
   before 1.9.1.
3. If App Review needs code changes, tag the fix commit as the next candidate
   (`v1.8.0-rc2`) and repeat step 2. The App Store version stays 1.8.0.
4. After approval, tag the approved commit `v1.8.0` for the stable Sparkle release
   and release the App Store version the same day. Release notes that change after
   the candidate go into a draft GitHub release for that tag before pushing it.
5. Start the next development line on `main` right after the stable tag: bump
   both editions in one pull request. App Store Connect accepts no more builds
   for an approved version, so nightly TestFlight runs skip with a warning until
   `main` carries a version without a stable tag.

An urgent direct fix can skip the wait: tag it stable right away and submit the
same commit to App Review afterwards.

The localized store text of the macOS version (description, keywords,
promotional text, URLs) and the App Review notes live in
`fastlane/appstore-metadata/`. Upload and verify them with
`ASC_API_KEY_PATH=<key.json> bundle exec fastlane mac appstore_metadata_upload version:<version>`
(`appstore_metadata_verify` only compares). Name, subtitle and privacy URL are
shared with the iOS app and are maintained in the iOS repository.

Screenshots come from the App Store edition in screenshot mode and are rendered
into store images by TypeWhisper Studio, the private tool that also renders the
iOS and Google Play screenshots, so all listings share one look:

```sh
bundle exec fastlane mac appstore_screenshots languages:en-US,de-DE
# in the typewhisper-demo-studio checkout, once per locale:
npm run render:mac-stills -- --input <mac>/fastlane/screenshots/appstore/<locale> \
  --locale <locale> --headlines templates/mac-app-store-stills/typewhisper-mac.headlines.json \
  --output <mac>/fastlane/screenshots/appstore/store
ASC_API_KEY_PATH=<key.json> bundle exec fastlane mac appstore_screenshots_upload version:<version>
```

The first lane writes raw window captures without the window shadow to
`fastlane/screenshots/appstore/<locale>/`. Studio places each capture under a
headline on the dark TypeWhisper backdrop and writes opaque 2880 x 1800 images
named `NN-<state>.png` to `fastlane/screenshots/appstore/store/<locale>/`. The
headlines and their order live in Studio and must match
`APPSTORE_STORE_SCREENSHOT_STATES`. The upload lane checks names, size and
opacity, replaces the desktop screenshots of en-US and de-DE and reads them back
(`appstore_screenshots_verify` only compares). Apple accepts screenshot changes
only before submission or after a rejection, not while waiting for review. French,
Italian and Spanish show the en-US screenshots because the app is not localized
into those languages.

The en-US store images are also kept at 1600 x 1000 in
`.github/screenshots/app-store/`; the README header shows the first one.
Refresh them after a new render:

```sh
for image in fastlane/screenshots/appstore/store/en-US/*.png; do
  sips -Z 1600 "$image" --out .github/screenshots/app-store/
done
```

## Plugins

The marketplace lists the bundled plugins from
`AppStore/Resources/AppStorePluginCatalog.json`. Installing a plugin marks it as
installed and loads the bundled copy; plugins that are not installed are never
loaded. Apple Speech is installed on first launch, as in the direct app.
Speaker Detection belongs to the Premium speaker feature: it is always loaded,
is managed on the Speakers page and is not listed in the marketplace.

| Status | Plugins |
|---|---|
| Bundled | AssemblyAI, Cartesia, Cerebras, Claude, Cohere, Deepgram, ElevenLabs, Fireworks, Fish Audio, Gemini, Gladia, Google Cloud STT, Groq, Meta, Microsoft AI, OpenAI, OpenAI Compatible, OpenRouter, Smallest AI, Soniox, Speechify, Speechmatics, Vercel AI Gateway, xAI, Zoom Scribe, WhisperKit, Parakeet, Cohere Transcribe (Local), Speaker Detection, Apple Speech, Qwen3, Local LLM, GigaAM, Supertonic, System TTS, Filler Words, Language Detection, Live Transcript, File Memory, OpenAI Vector Memory, Webhook, Linear, Obsidian, MCP Client, Mistral AI, Cloudflare ASR, Reson8 |
| Not included by policy | Community plugins (MemPalace, R2T2), SaluteSpeech (sanctions) and the niche local models Canary, Granite, Voxtral and SOV-Transcribe (each adds its own MLX copy, about 46 MB; SOV-Transcribe also needs 32 GB of memory) |
| Not possible | Authenticated CLI, Script, File Job Script, Web Link, R2T2, Local LLM (llama.cpp): they run external programs or downloaded binaries |

GigaAM and Supertonic share one ONNX Runtime. The `onnxruntime` package is a
static library, so each plugin linking it would carry its own copy of about
32 MB, and two loaded copies would register the same Objective-C classes. The
`TypeWhisperONNXRuntime` framework target links it once and is embedded in
`Contents/Frameworks`; both plugins link that framework and use the package
only for its module. The app does not link the framework, so the runtime is
loaded with the first installed ONNX plugin, and like those plugins it is
arm64-only. The audit fails if ONNX Runtime ends up in more than one binary.
The direct-distribution plugins keep their own copy, because each one is
downloaded and installed on its own.

Some bundled plugins are reduced in the App Store edition (`#if APPSTORE`):

| Plugin | App Store edition |
|---|---|
| OpenAI | API key only. The ChatGPT login, which receives its callback on a local port, is not compiled in. |
| Cohere Transcribe (Local) | Runs Cohere Transcribe 2 in the app with the CrispASR library in `Vendor/CrispASRCohere` instead of a downloaded CrispASR server. The older 03-2026 models are left out. |
| System TTS | Speaks in-process with `NSSpeechSynthesizer` instead of launching `/usr/bin/say`. |
| Obsidian | The vault is picked in an open panel and kept as a security-scoped bookmark; no auto-detection from Obsidian's config. |
| MCP Client | Streamable HTTP servers only; the stdio transport is not compiled in. |

`update_plugin_catalog.py` overrides the marketplace text of OpenAI, MCP Client and
Cohere Transcribe (Local) accordingly.

## Premium

`AppStorePremiumService` sells and restores Premium with StoreKit 2 and is the
single source of truth for Premium access in this edition. Access comes from an
active App Store purchase or from a verified entitlement of the signed-in
TypeWhisper account, and is mirrored into `LicenseService`, so all commercial
gates (meeting automation, learning from corrections, automatic fallback,
commercial term packs) and cloud sync follow it.

- Buying and restoring need only the Apple Account (guideline 5.1.1(v)). Sign in
  with Apple is optional and connects devices for cloud sync.
- An active lifetime purchase always wins over a subscription, so an expired or
  refunded subscription never removes lifetime access.
- While signed in, production transactions are linked to the account with
  `POST /v1/entitlements/storekit/sync` with `"app": "ios"`, the shared App
  Store record, and the `X-TypeWhisper-Platform: macos` header. Sandbox and Xcode
  transactions are not sent.
- The License page, license key entry, supporter tiers, the Discord claim, the
  welcome and post-update license prompts and the work-usage card are not part
  of this edition (guideline 3.1.1). Purchases happen on the Premium page.
- **Connect Existing TypeWhisper License** on the Premium page (shown without
  Premium access and during an App Store trial or subscription, enabled only
  while signed in with Apple) links a Polar
  license through the account, as in the iOS app (guideline 3.1.3(b): the same
  Premium features are also sold in the app). The app starts
  `POST /v1/entitlements/polar/web/start` with a PKCE challenge and the device
  name `Mac`, opens the returned `app.typewhisper.com/premium/polar/link` page
  in `ASWebAuthenticationSession` and exchanges the
  `typewhisper://premium-license/callback` code with
  `POST /v1/entitlements/polar/web/exchange`. The key is entered only on that
  page and never reaches the app; the Mac uses one device slot of the license.
  The account entitlement then unlocks Premium without a restart. The wording
  stays about connecting an existing license: no prices, checkout links or
  hints to buy outside the App Store. The server must accept the `macos`
  platform for this flow (`POLAR_WEB_FLOW_PLATFORMS` in `app.typewhisper.com`).
  Code: `AppStoreLicenseLink`, `PremiumAccountService.connectExistingLicense()`.
- **Redeem Code** on the Premium page (macOS 15 and later, shown without
  Premium access) opens Apple's offer code sheet. macOS 27 returns the redeemed
  transaction, macOS 15 to 26 post it to `Transaction.updates`. After the sheet
  closes the app also reads StoreKit back, because in StoreKit Testing the
  returned transaction failed device verification and no update arrived. If
  an unverified redemption still leaves Premium locked, the page says that the
  transaction could not be verified. macOS 14 has no sheet; codes redeemed in the App Store app still arrive
  through `Transaction.updates`.
- The scheme uses `AppStore/Resources/TypeWhisperAppStore.storekit` for local
  StoreKit testing in Xcode. It includes the offer code `Free Month Code` for
  the monthly subscription; Debug > StoreKit > Manage Transactions deletes the
  redeemed transaction for another run.

## Host app differences

| Area | App Store edition |
|---|---|
| Updates | No Sparkle; updates come from the App Store. |
| Media pause | MediaRemote is private API and stays disabled (`MediaPlaybackService`). |
| CLI | Not shipped; the local HTTP API stays available (`network.server`). |
| Keychain | Own service names (`com.typewhisper.typewhisper-app.*`), never the direct app's items. API key sync uses the access group `2D8ALY3LCL.com.typewhisper.writing-services` itself (`keychain-access-groups` in `TypeWhisperAppStore.entitlements`), shared with TypeWhisper for iOS and the direct app's iCloud bridge. Builds from `build-dev.sh` lack the entitlement and show the switch as unavailable. |
| Licensing | StoreKit Premium instead of license key entry and supporter tiers. An existing Polar license connects through the TypeWhisper account web page. |
| iCloud | The app uses the iCloud container directly instead of the iCloud bridge XPC service. |
| Browser URL | No AppleScript or `osascript`: browsers report no URL and no open tabs, so the Website workflow trigger is hidden and meeting detection relies on native apps. |

## Input and permissions

The app uses one TCC service for input (`AppStoreInputAccess`): ListenEvent
(`CGRequestListenEventAccess`), listed under Input Monitoring in System Settings. It covers Fn,
modifier-only, double-tap and mouse-button shortcuts, Esc and push-to-talk interruption in other
apps. It is optional: shortcuts with a regular key (with or without modifiers) are Carbon hotkeys
and need no permission.

The app never posts keyboard events and never asks for Accessibility. The settings that only
matter for pasting are hidden. The code that posts events is left out with `#if !APPSTORE`.
Shared code still names Accessibility functions; `AppStoreAccessibilityStubs.swift` hides the
system functions with stand-ins that answer like a denied access. The audit fails when a binary
in the bundle imports one of these functions. When shared code starts to use another
Accessibility function, add a stand-in for it there.

Differences to the direct app, which uses the Accessibility API and an event-suppressing tap:

| Feature | App Store edition |
|---|---|
| Insertion | Except for the macOS service below, the text stays on the clipboard and a notice asks for Cmd+V, also for Paste Last Transcription and the recent transcriptions. "Preserve clipboard content", "Terminal Apps" and Auto Enter are hidden. |
| Selected text | Prompt palette and text workflows use the text on the clipboard, so the user copies the selection first. |
| Hotkey events | Not suppressed: Fn, modifier-only, double-tap and mouse-button presses also reach the frontmost app. Set "Press 🌐 key to" to "Do Nothing" when using Fn. Shortcuts with a regular key are Carbon hotkeys and are consumed. |
| Esc | Cancels as configured, but also reaches the frontmost app. Outside TypeWhisper it needs Input Monitoring. |
| Live transcript in the text field, correction learning, undo/restore of the last dictation, caret-relative indicator placement, Speechify's "Send the text around the cursor" | Unavailable; they read or write other apps' text fields through Accessibility. |
| Hotkey recorder | Records only while the settings window is active (no global key monitor). |

### Direct insertion

macOS hands the shortcut of a service (`NSServices`) to the frontmost app, which asks the service
for text and inserts the answer itself. That needs no permission, posts no events and leaves the
clipboard alone. The direct app has no such service.

macOS reads the shortcut from the Info.plist of the app that offers the service, and a sandboxed app
cannot change it. The edition therefore brings one small app per key in
`Contents/Library/InsertionKeys` and starts only the one the user chose. The user has nothing to set
up in System Settings.

- `AppStore/InsertionKeys/InsertionKeys.json` lists the keys. `generate_insertion_keys.py`, run by
  `generate_project.sh`, writes a target and an Info.plist for each. All of them compile the same
  `main.swift`. Keys with `offered: false` are missing from the list on the Hotkeys page, because
  macOS or an external display may use them, but work when the user can record them. Letters are
  left out: their position depends on the keyboard layout, and apps use most combinations. Option-Space
  is left out too: Chrome does not ask for it, and Electron apps also insert the space.
- The app of a key has no interface, runs in its own sandbox with only the app group, passes requests
  to TypeWhisper over a `CFMessagePort` and quits when that port closes, also after a crash. NSWorkspace
  does not report the end of an app while an app it started still runs. If macOS starts the app of a key
  while TypeWhisper is closed, it answers with nothing and quits.
- The sandbox and an app group that starts with the team ID need no provisioning profile, so the
  key apps have no App IDs and are not in the export options.
- `NSUpdateDynamicServices()` does nothing in the sandbox. Launching the app of a key makes macOS
  read its service, in tests after 5 seconds on average and 11 at most. `DirectInsertionShortcut` asks
  for the service with `NSPerformService` until it answers. Until then the Hotkeys page says that the
  key is being prepared, and dictations are copied.
- Apps keep a list of the services. In tests they read it at the first key press after their launch,
  and again when the user opens the Services menu or right-clicks a text field, not when the user
  switches apps. TypeWhisper cannot see that and goes by the launch. For an app that was open before
  macOS had the key, the shortcut stays a Carbon hotkey, the text is copied, and the message asks for
  one restart of that app. Everywhere else the shortcut is not registered with Carbon, so the frontmost app gets it.
- macOS keeps a key it has read, also across updates of TypeWhisper and after the user chose
  another one. Neither quitting the key's app nor `LSRegisterURL` (error -10819 in the sandbox)
  takes it back. The old key then does nothing in text fields, and the Hotkeys page says that macOS keeps it reserved.
- A menu shortcut of the frontmost app wins over the service.
- Any other shortcut, such as Fn, a mouse button or one from an earlier version, keeps recording,
  and the text is copied. The Hotkeys page offers the list of keys.
- Without Premium no key app starts, the shortcut stays a Carbon hotkey, and the text is copied.
- The frontmost app ignores the keyboard until its request is answered. A short press is therefore
  answered with nothing at once, and the next press stops the dictation and gets the text. Only a
  held shortcut keeps its request open. Without Input Monitoring, `DictationTextService` asks macOS
  whether the key is still down. If macOS did not say so, a held shortcut without modifiers would
  copy its text. After the stop the app waits at most
  30 seconds for the text, and `NSTimeout` limits the whole request to 120 seconds. Later text
  goes to the clipboard.
- While TypeWhisper shows a modal dialog, such as a file panel, requests are answered with nothing
  and start or stop no dictation.
- Chromium browsers may ask twice for one press. A request right after the previous one counts as the
  same press (`DictationTextService.isHandedOverTwice`).
- Apps ask only for a focused text field. Without Input Monitoring the shortcut does nothing outside
  of one. With Input Monitoring the listen-only tap starts and stops the dictation everywhere, and
  the request only fetches the text (`HotkeyService.onServiceHotkeyPress`). Any other dictation
  shortcut stops the dictation too.
- A local build that ran with Premium leaves its key with macOS, and the next press starts it again.
  Quit it and run `scripts/appstore/unregister_builds.sh` afterwards.

## Open work

1. Test text insertion, hotkeys and permissions in a sandboxed build ([checklist](manual-test-checklist.md)).
2. Test purchase, restore, trial and refund in Sandbox and TestFlight, including the account sync of Mac transactions with `app.typewhisper.com` and connecting an existing license.
3. Test iCloud sync, the widget and the Finder action with a provisioned build.
4. First signed TestFlight upload (workflow, audit and universal Release build are in place).
5. App size: each MLX plugin links its own copy of MLX.

## Before submission

- Premium devices: a signed-in Mac registers with its own device ID and the
  `macos` platform and counts as one of the three Premium devices, like an iPad.
  Update the device wording in the App Review notes of both apps (iOS:
  `docs/app-store/premium-sync-review-notes.md`, "up to three iPhone or iPad
  activations") and the in-app purchase descriptions to include the Mac.
- Confirm that the contributor agreement covers all code compiled into the App Store edition. The public repository is GPLv3; the App Store build is distributed under the commercial license.
- Ask Apple about the "identifier configuration" issue that currently keeps the iOS app off Apple silicon Macs.
