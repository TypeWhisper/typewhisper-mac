# GigaAM v4: Apple Silicon acceleration

The initial spike used the same source tree as upstream `22e4629a`
and left the installed app and its model defaults unchanged. The later
[branch implementation](#branch-implementation-native-adaptive-core-ml)
adds an opt-in batch backend without importing the CPU streaming branch.

## Measurements on an M3 Pro

macOS 27.2.1, 18 GiB, ONNX Runtime 1.23.2 Python wheel. This is a development
probe, not a result for the bundled Swift ONNX Runtime 1.24.2. The probe used the
existing INT8 V4 encoder at revision `9ae7c36c`, production frontend, and CPU
RNNT Advance decoder with E2E head readout. Two synthetic speech fixtures (RU
and EN, PCM16 mono at 16 kHz) were clipped at 1, 3 and up to 7 seconds. These
are single-utterance batch tests, not live microphone/UI latency or a WER test.

Seven warmed runs per input; median waveform-to-token latency in ms, excluding
model initialization. Separate ORT profile run checked provider assignment.

| Input | CPU | Core ML EP: CPU + NE, NeuralNetwork |
| --- | ---: | ---: |
| RU, 1 s | 30.0 | 57.8 |
| RU, 3 s | 61.1 | 114.9 |
| RU, 6.95 s | 128.2 | 242.5 |
| EN, 1 s | 30.8 | 64.7 |
| EN, 3 s | 63.4 | 112.7 |
| EN, 6.72 s | 121.9 | 226.4 |

CPU + NE matched the CPU E2E tokens on all six inputs but took 1.8–2.1 times
as long. Encoder initialization in this run was 575 ms on CPU and 3,893 ms
with this provider. ORT reported 254 Core ML partitions and numerous CPU
operations. That establishes fragmentation, not time actually spent on the
Neural Engine. NeuralNetwork with CPU + GPU or ALL failed prediction. All
three MLProgram configurations tested (CPU + GPU, CPU + NE, ALL) failed at
the attention reshape. Do not enable this configuration by default.

## Public references and their limits

- [GigaAM v4 upstream](https://github.com/salute-developers/GigaAM) defines the
  reference architecture and real streaming contexts. Batch acceleration here
  is separate from changing chunk sizes or implementing streaming.
- [GigaAM Liquid](https://github.com/dubr1k/GigaAMGUI/blob/main/src/core/asr/zapformer_onnx.py)
  also documents the INT8 attention reshape problem with MLProgram. Its
  NeuralNetwork workaround does not establish GPU compatibility for our build.
- [Independent V4 Core ML model](https://huggingface.co/ilsvls/gigaam-v4-coreml)
  is a FP16 native encoder candidate with a separate decoder contract. Its
  published 1,024-mel-frame profile is roughly 10 s; padding is a real cost
  for short dictation. The published M3 Pro figures are quality, not latency
  versus TypeWhisper. The [Core AI port](https://huggingface.co/ilsvls/gigaam-v4-coreai)
  is an optional macOS 27+ experiment, not a replacement for macOS 14 support.
- [V4 MLX demo and benchmark](https://huggingface.co/zvasil/GigaAM-v4-e2e-rnnt-mlx/blob/main/README.en.md)
  reports 1.99–2.32 times faster end-to-end file processing on **M4 Pro** versus
  official PyTorch CPU for two long recordings. This does not predict speed
  versus Swift/ONNX INT8 on 1–7 s clips. MLX Swift would target GPU, not ANE.
- [gigastt ANE implementation](https://github.com/ekhodzitsky/gigastt/blob/main/docs/ane-backend.md)
  is useful for its fixed-shape bucketing design, but its documented direct ANE
  packages are for V3 RNNT, not V4 E2E. [FluidAudio](https://github.com/FluidInference/FluidAudio)
  is a Swift/Core ML integration and measurement reference, not a GigaAM runtime.

## Initial spike: recommended next experiment

Benchmark a contiguous native FP16 Core ML V4 encoder first, with short fixed
profiles (for example 128/256/512/1024 mel frames, after proving masks and
padding are numerically safe). Try the existing 1024 release as a compatibility
control, then convert smaller profiles; pin the source and verify checksums.
Keep the frontend and greedily decoded E2E output comparable. The published
native encoder returns unprojected features, so it is not drop-in for the
current dual-head ONNX Advance graph: use matching E2E projection and decoder
weights, or export the equivalent projected output and validate token parity.

Compare CPU, CPU + GPU, and CPU + NE separately with identical profiles, then
test ALL only if justified. Use an Instruments trace or a Core ML compute plan
to check placement; a selected mode is not proof of actual device execution.
Measure end-to-end p50/p95 before and after warm-up, encoder/decoder time, RAM,
and output quality on the same RU/EN corpus. Preserve a safe CPU fallback.
Only port the encoder to MLX Swift if native Core ML fails latency or quality
targets. No Python runtime, new default model, or UI change in this spike.

## Branch implementation: native Adaptive Core ML

This optional backend is limited to GigaAM v4 RNN-T on Apple Silicon and macOS
15 or newer in the direct distribution. The plugin still loads the ordinary
ONNX model first. v3, Multilingual v2, macOS 14 and the Mac App Store edition
use the existing ONNX path. The accelerator does not change model IDs, add
a window setting or enable live streaming.

### Choosing a backend

Install and select the regular **GigaAM v4** model first. You can dictate on
the CPU immediately. On supported Macs, GigaAM settings then offer
**Download Core ML acceleration** (484 MB). The plugin never downloads this
package on launch, restore, model selection or first use. The download is
optional and separate from the ONNX model. A compatible manual installation
is recognized locally without another download.

**Speech recognition** and the Neural Engine recommendation appear only
after the package passes verification. **CPU** uses only ONNX and never
starts a Core ML warm-up. **Neural Engine** keeps the branch's previous
preference: use Core ML for the v4 encoder if available, with ONNX as the
fallback. Core ML chooses the actual device with `.cpuAndNeuralEngine`; the
frontend and decoder run on the CPU. The label describes readiness for the
next request, not the hardware used by a previous one. Unsupported models
and builds show neither the download button nor the selector.

The preference persists independently of the idle timer. Switching to CPU
cancels pending preparation and drops the plugin's reference to the Core ML
graphs without unloading ONNX. A transcription already in progress keeps its
own backend for all chunks. Switching back prepares the loaded v4 model again;
this also retries a failed preparation. Switching modes never downloads a model.

In Neural Engine mode, after v4 loads, the plugin checks for an explicitly installed
[Adaptive Core ML asset](https://huggingface.co/ilsvls/gigaam-v4-adaptive-coreml/tree/3b72964e23eeddb149db128a3b7c90d08d307ffd).
It checks the pinned SHA-256 digests of the files it uses, compiles the encoder
to a persistent cache, then loads and primes the short and main functions off
the host inference gate. Both must be ready before requests take the Core ML
path. A compiled graph that fails to load or warm is replaced from the validated
source once; failure of that retry leaves local ONNX active. Invalid encoder
shapes and non-finite values in active frames count as inference errors, not
silence. Inference errors can fall back to ONNX while no nonempty progress
has been delivered. Batch calls without a progress observer can retry the
full recording on ONNX. Unloading the model invalidates pending preparation
but preserves the compiled disk cache.

### Model residency

**Model auto-unload** is independent of the accelerator. Supported hosts
show it for all GigaAM models, even before a download. It defaults to **Follow TypeWhisper**
(10 minutes of inactivity unless changed). **Never unload GigaAM** overrides
only the idle timer for this plugin, including the host's immediate policy.
Changing back re-arms the host timer. Older hosts without this capability hide
the control. The setting does not affect the other transcription or LLM plugins.

When GigaAM is the selected engine, opting in also restores the last loaded
model from local files at launch or when enabled. No background downloads or
periodic predictions are needed. In Neural Engine mode, both v4 Core ML functions
warm once per model load if the asset is installed. A request that arrives before preparation
finishes still uses ONNX. Pinning does not block explicit unload, deletion,
model replacement or plugin deactivation.

**Unload** releases the current model without deleting the local files or
forgetting which model to restore. The next dictation can load it offline.
To delete a base model, expand the downloaded models in the plugin settings
and confirm **Remove**. Removing v4 leaves the separate accelerator and its
compiled cache in place for reuse. Unloading does not change the retention preference.

In one isolated M3 Pro test host, the whole process with both ONNX and the
warmed Core ML model resident used 308 MiB of physical footprint after 15 s
of idle time (658 MiB RSS, a different metric). That is not the extra
memory charged to the full TypeWhisper app or a guarantee on other Macs.
Choose **Neural Engine** with **Never unload GigaAM** for frequent dictation,
or **Follow TypeWhisper** if reclaiming idle memory matters more.

The accelerator uses a single pass whenever the recording fits one of the
two profiles. A full 10-second preview produces 999 mel frames and fits the
1,024-frame profile. For longer recordings that do not fit, the accelerator
preserves the whole input and cuts at quiet points in the second half of
each 9.8-second window (4.9–9.8 s). Each chunk uses the smallest function
that fits its actual feature count. GigaAM v4 E2E decoding uses compatible
FP32 head weights and a native Swift frontend/decoder with Accelerate. VAD,
larger encoder profiles and GPU execution are not enabled in the plugin.

### Live preview and text insertion

GigaAM v4 does not support streaming recognition in either mode. With GigaAM as the preview
engine, TypeWhisper can re-transcribe up to the most recent 10 seconds of
speech at roughly three-second intervals while recording. A partial can change
as it gains context. Your dictation engine produces the final text. If that
engine is GigaAM, it transcribes the full recording after you stop.

**Appearance → Indicator → Show live transcript preview** controls the
overlay. **Advanced → Recording → Show live transcript in the active text
field** is independent: when enabled, it also writes partial text into the
active field. To see the draft without putting it
in the editor, turn off the active-field option and leave preview enabled.
If the preview switch is not shown, choose an indicator style that displays
text. To see no drafts at all, turn off both switches. The active-field
switch is unavailable in the App Store build. Neither setting changes the
backend or prevents the final transcription after you stop.

### Install and remove the optional accelerator

Use a direct-distribution build with the GigaAM v4 Core ML support described
above. The stable release that predates this change cannot use the accelerator.
The App Store edition uses ONNX only.

**In the app:** Choose **Download Core ML acceleration**. The plugin checks
the host's download policy and reserves disk space before connecting to
Hugging Face. It downloads only the seven runtime files and `LICENSE` from the
pinned revision above, without sending your Hugging Face token. It checks each
file's size and SHA-256 before replacing the local package. Allow additional
disk space for temporary files and the compiled cache (about 455 MiB on the
test Mac). Recognition stays on ONNX while the package downloads and Core ML
warms up. A saved CPU preference stays in effect.

Choose **Cancel** to stop a download or **Retry** after an error. Switching
models or disabling the plugin also cancels the download. An interrupted
transfer is not resumed automatically; the next explicit attempt clears its
staging area and starts over. Missing or damaged files bring back the download
button. If the files are valid but Core ML fails, switch to **CPU** and back
to **Neural Engine** to retry preparation without downloading the package.

**Manual alternative:** Keep the existing ONNX v4 model. Obtain the exact revision linked above
(the independent conversion and source checkpoint include MIT license notices)
and keep the downloaded asset’s license with it. Quit the app before copying
files. Choose the accelerator directory for **one** installation:

- Release: `~/Library/Application Support/TypeWhisper/PluginData/com.typewhisper.gigaam/accelerators/`
- Dev: `~/Library/Application Support/TypeWhisper-Dev/PluginData/com.typewhisper.gigaam/accelerators/`

The example below targets Dev. For Release, set `app=TypeWhisper` instead.
The unpacked directory must contain `runtime.json` and `encoder-shared`
directly. Do not copy the compiled cache or commit model files to Git.

```bash
asset=/path/to/gigaam-v4-adaptive-coreml
app=TypeWhisper-Dev
accelerators="$HOME/Library/Application Support/$app/PluginData/com.typewhisper.gigaam/accelerators"
destination="$accelerators/gigaam-v4-coreml-v1"
test -f "$asset/runtime.json" && test -d "$asset/encoder-shared" && test ! -e "$destination" &&
  mkdir -p "$accelerators" && ditto "$asset" "$destination"
```

Launch that build, select GigaAM v4 and choose **Neural Engine**.
Choose **CPU** to disable acceleration without deleting anything.

**Removal:** To reclaim disk space, quit the app and open the appropriate
`accelerators` directory above. Move only `gigaam-v4-coreml-v1` and its
sibling `compiled-v1` to the Trash. This also works after removing the base
model. Do not remove the plugin’s `models` directory.
To recover a stale compiled cache, quit the app and move only `compiled-v1`
to the Trash before retrying.

### Verification contract

- `bash scripts/ci-checks.sh` and `scripts/pr-preflight.sh upstream/main`.
- `swift test --package-path TypeWhisperPluginSDK --filter GigaAM` covers the
  cut/shape selection, cancellation, fallback and obsolete preparation. For
  real-model tests set `GIGAAM_COREML_MODEL_DIR`, `GIGAAM_MODEL_DIR` (the ONNX v4
  snapshot) and `GIGAAM_AUDIO` (a short command in a mono 16 kHz 16-bit PCM WAV file). Set
  `GIGAAM_MODEL=v4_rnnt`. For the transcript parity test also set
  `GIGAAM_COREML_CORPUS` to the path of a JSON file containing an array of entries like
  `{"path": "/absolute/clip.wav", "text": "reference transcript"}`.
- After building the host, time hotkey release to confirmed TextEdit insertion:
  first use, warm use, after unload, and with a parallel Recorder transcription.
  Core ML recognition-only timings and direct plugin tests do not measure that
  host/UI latency. Use separate Dev data; do not capture real dictation contents.

### Ten-second preview measurements on M3 Pro

The Release plugin processed the last ten seconds of 101 Russian and English
speech recordings four times each, with Core ML ready. The table shows
percentiles across the per-recording medians. A separate progress check
confirmed that a ten-second preview used one chunk rather than two.

| Core ML preview | p50 | p95 |
| --- | ---: | ---: |
| 9.8-second limit | 29.84 ms | 30.96 ms |
| Single pass when the recording fits | 19.68 ms | 20.54 ms |

These are ready-audio-to-text times, not the preview polling interval or
the delay before text appears in another app. On the same 272-recording
benchmark, all 125 inputs too long for one pass kept their previous cuts.

### Earlier release-mode plugin measurements on M3 Pro

macOS 27.2.1, Swift 6, the app's SDK and the plugin's locked ONNX Runtime
1.24.2. The real-model test restores the CPU model from local files, runs a
short 16 kHz Russian command through the plugin, primes the real Core ML
graphs, repeats the same command, and checks that automatic unload clears
both engines without discarding the user's saved model choice.

| Input | CPU ONNX | Adaptive Core ML |
| --- | ---: | ---: |
| 0.97 s Russian command, plugin call, median of seven warm requests | 33.78 ms | 10.19 ms |

Both paths returned the same text and language for the command. The new
native runtime matched the benchmark transcripts on all 34 recordings,
including short, long, noisy and mixed-language material. That checks parity
with the selected Core ML configurations, not universal parity with CPU ONNX
for differently segmented long recordings. Cold preparation was about
16 seconds; re-opening the already compiled package was under one second in
the isolated runtime test. Neither figure measures hotkey-to-insertion.

The repository preflight completed: 1,640 XCTest cases reported, 22 skipped,
zero failures. A focused release-mode package run using the real ONNX and
Core ML assets passed all 20 GigaAM tests without skips. The direct Debug
app and the GigaAM bundle for both Xcode projects compiled. The direct app
also opened a fixture window without modifying installed app preferences
(`scripts/check_test_host_preferences.py screenshot-run <Dev.app> general`).
The App Store bundle check was unsigned; it did not test a signed archive
or distribution. Live dictation insertion and Recorder contention are
manual acceptance checks, not results from this run.
