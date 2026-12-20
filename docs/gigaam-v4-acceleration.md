# GigaAM v4: optional Core ML acceleration

The direct-download edition can use Core ML for the GigaAM v4 RNN-T encoder
on Apple silicon with macOS 15 or later. Audio preparation and decoding still
use the CPU. GigaAM v3, Multilingual v2, macOS 14 and the App Store edition
use ONNX only. Both editions show help for the live preview.

### Settings shortcuts

The warm-up tip links to **Advanced → Recording → Auto-unload model**. For frequent
dictation, **Never** avoids a new warm-up after an idle period but keeps local models
in memory. A finite timeout is also supported. Preview links open **Appearance →
Indicator** and, in the direct edition, **Advanced → Recording → Show live transcript
in the active text field**. If the indicator style cannot show text, the first link
takes you to its style picker. None of these links changes a setting.

For compatibility with min-host 1.8, the first-party plugin discovers three
optional, no-argument, main-thread selectors on its *own host object*:
`openTypeWhisperModelAutoUnloadSetting`, `openTypeWhisperIndicatorPreviewSetting`,
and `openTypeWhisperLiveFieldSetting` (direct only). Each only opens its named
control in the current app instance. Older hosts show text directions instead.
The plugin does not depend on a new SDK symbol or open a system URL.

## Install, switch or remove

1. Download and select GigaAM v4 in the plugin settings. It works offline on
   the CPU without the accelerator.
   If a v4 file is damaged, choose **Repair** in the plugin settings. It
   only fetches files that fail verification and preserves the old download
   if you cancel or the download fails. Automatic restore never repairs or
   redownloads damaged files.
2. Choose **Download Core ML acceleration** (484 MB). Allow additional space
   for staging and a compiled cache (about 455 MiB on an M3 Pro). The plugin
   checks the host's download policy, downloads without a Hugging Face token
   and verifies the size and SHA-256 of each file before installation.
   **Cancel** stops the transfer. **Retry** starts a fresh attempt.
3. After installation, select **Neural Engine** or **CPU**. Neural Engine
   requests Core ML with CPU and Neural Engine allowed, not guaranteed device
   placement. ONNX handles requests while the Core ML profiles load.
   Switching to CPU stops preparation and retains the download. Switch back
   to retry a failed preparation.

**Remove** in the downloaded models list deletes the v4 model, its optional
package and the compiled cache. The plugin's **Unload** button also deletes
the files, as before. Neither action removes other models or follows links
to external packages. To remove just the accelerator, quit TypeWhisper and
remove only `gigaam-v4-coreml-v1`, `compiled-v1`, and the hidden
`.gigaam-v4-coreml-v1.download` staging directory if present, under
`~/Library/Application Support/TypeWhisper/PluginData/com.typewhisper.gigaam/accelerators/`.
In Finder, press Command-Shift-. to show hidden files. For a Debug build use
`TypeWhisper-Dev` instead of `TypeWhisper`.

## Memory and dictation

**Advanced → Recording → Auto-unload model** applies to all local engines.
Automatic unload frees the model without deleting files. **Never** avoids
preparing the model again after idle periods at the cost of higher memory
use. No periodic inference is needed.

GigaAM does not stream. When used for preview it reprocesses up to the last
10 seconds roughly every three seconds. The dictation engine processes the
full recording when you stop. The indicator preview is independent of
inserting drafts in the active text field (direct edition only).

Core ML uses the smallest profile that fits (512, 1,024, 2,048, or
3,072 mel frames). A recording up to about 30.74 seconds fits one pass.
For longer recordings the encoder uses windows of up to about 20.5 seconds.
It chooses evenly spaced, frame-aligned boundaries.
Neighboring windows see 1.28 seconds of extra audio on either side of each
boundary. The decoder sees each frame once and keeps its state across
boundaries. Ordinary long recordings still use Core ML.

If a Core ML inference error occurs, ONNX can retry. If a progress observer
already received text, ONNX continues from the unprocessed samples instead of
replaying the prefix or the extra context. Cancellation never starts a retry.

## Source and verification

The [independent MIT conversion by ilsvls](https://huggingface.co/ilsvls/gigaam-v4-adaptive-coreml/tree/3b72964e23eeddb149db128a3b7c90d08d307ffd)
uses the [GigaAM v4 checkpoint](https://huggingface.co/ai-sage/GigaAM-v4/tree/9fe3ebf50c9e0cce5eed60d546938632238b6a96).
The snapshot does not contain a conversion script. The installer uses only
the seven runtime files and `LICENSE` listed in `GigaAMAdaptiveAssets.files`.

```sh
bash scripts/pr-preflight.sh
swift test --package-path TypeWhisperPluginSDK --filter GigaAM
bash scripts/appstore/build-dev.sh --check
```

Preflight compares with `origin/main` by default. If your PR targets a
branch on a different remote, fetch it and pass that existing Git ref as
the first argument to `scripts/pr-preflight.sh`.

For real-model tests set `GIGAAM_MODEL=v4_rnnt`, `GIGAAM_MODEL_DIR` to an ONNX
snapshot, `GIGAAM_COREML_MODEL_DIR` to the package containing `runtime.json`
and `GIGAAM_AUDIO` to a mono 16 kHz 16-bit PCM WAV file with Russian speech.
For a short controlled command, also set `GIGAAM_HOST_EXPECTED_TEXT` to its
exact expected transcript (including punctuation and case) to check both
backends against that text. Without a reference, the host lifecycle test
checks each backend against itself across fallback or reload, not against
the other backend. For Core ML reference transcripts, set `GIGAAM_COREML_CORPUS` to the path of a JSON file with entries
like `[{"path": "/absolute/clip.wav", "text": "expected transcript"}]`.
Use disposable copies for manual removal tests.
