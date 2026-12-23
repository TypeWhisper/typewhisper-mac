# CrispASRCohere

CrispASR's `cohere_v2` backend for Cohere Transcribe 2 and Transcribe 2 Nano with
the GGML it needs, as a static library for macOS arm64 (deployment target 14.0).
Only the Mac App Store edition links it, in `CohereLocalPlugin`: the App Sandbox
does not let the plugin launch the CrispASR server that the direct-distribution
plugin downloads. Both come from the same release, and the library returns the
same text and word times as the server.

Built from CrispASR `v0.8.57` (`328e046a018610c4ac0354b1cc0d6fe2a9694f8e`,
submodules `ggml` at `1c9bc9943061adb75142f0b1385f779c76379539` and
`third_party/c2pa-audio` at `e40329b83f16f67bb5ddc7bb13ae18de0a9376fc`):

```sh
git clone --branch v0.8.57 https://github.com/CrispStrobe/CrispASR.git
git -C CrispASR submodule update --init ggml third_party/c2pa-audio
scripts/appstore/build-crispasr-cohere-xcframework.sh CrispASR <output-dir>
```

Copy `<output-dir>/CrispASRCohere.xcframework` and `<output-dir>/Metal` here.

- The Metal kernels are precompiled and ship as resources of the plugin bundle,
  where GGML looks them up by name: `Metal/default.metallib` and
  `Metal/ggml-tensor.metallib` (tensor API, macOS 26 on M5 and later).
- `scripts/appstore/crispasr-ggml-appstore.patch` adds the BF16 kernels and the
  tensor API kernels of `conv.metal`, which the precompiled build of this GGML
  fork leaves out, and removes the code that launches a debugger after an abort.
- All objects are linked into one relocatable object that exports only the
  `cohere_v2_*` C API, so GGML stays private to the plugin. The build script
  fails if the library could launch a process.
- `CrispASR-LICENSES.txt` ships in the plugin bundle.

SHA-256:

- `CrispASRCohere.xcframework/macos-arm64/libCrispASRCohere.a`:
  `1c9be900a1b2442e2323cd68c81e5b2063a32edcf01af11712cd75170c157f79`
- `Metal/default.metallib`:
  `dc3ee476fa4f531c06754c5205dd0afe20185916c3a9b5edd526c6785b4a10db`
- `Metal/ggml-tensor.metallib`:
  `ec1ccd9c9f604d3600cae70235586680c52d4a9c0d6d38b76a72ddf2f42b25b2`
