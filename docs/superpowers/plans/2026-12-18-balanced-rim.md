# Balanced Rim Implementation Plan

Goal: add a selectable full-display dictation indicator while retaining the official app and all other styles.

- Geometry: 9 logical points, 18-point radius on all four corners, 0.7-point solid-rim blur, independent near/far halo, full `NSScreen.frame` above menu bar. Passive, never captures clicks.
- State policy: speaking blue, silent yellow, confirmed insertion green, error red. Asymmetric 80/350 ms speech debounce; immediate cue-driven feedback; 140/190/230 ms entrance/crossfade/exit, reduced motion bypasses decorative movement. Keep last recording colour during processing. Do not change existing sound playback or delay input.
- Settings: Appearance style tile, persisted 1–18 thickness and 0–40 radius, existing display and capture policies. Recorder controls, warnings and actionable feedback retain overlay fallback.
- Test-first pure Swift geometry/state policy, compile/typecheck native drawing in isolation, parse edited Swift and lint project. Full Xcode test/build required before native acceptance; currently unavailable.
- Install: existing Debug identity, separate app, no changes to production installation.
