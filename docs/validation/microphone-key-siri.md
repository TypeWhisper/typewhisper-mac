# Microphone key: Toggle and Siri (experiment, Direct edition)

In **Settings → Hotkeys**, choose **Toggle** for the microphone key, then turn on
**Hold for Siri (experimental)**. The switch is off by default. It changes no macOS
preferences. Hybrid, Push-to-Talk, other shortcuts, and the App Store edition are
unchanged.

- Tap and release the microphone key to start or stop TypeWhisper. Starting on
  release is intentional: until then the app cannot distinguish a tap from a hold.
- When the system Siri panel is detected, the original microphone-key press,
  repeats and release are consumed. They never reach Apple Dictation. Dismiss Siri
  using its normal controls or click outside, then use a **new press** for TypeWhisper.
  The observed Siri accessibility group exposes no addressable cancel or close action;
  never replay a key, click arbitrary screen coordinates, or send global Escape.
  On macOS 27.3 the public Accessibility tree exposes a `SiriWindow` group in
  Notification Center. A running Siri process or an ordinary notification is not a
  match. Apple does not guarantee this interface on every macOS version. A press
  during an unconfirmed Siri launch is also consumed. If the panel never appears,
  a fresh idle snapshot after the launch watchdog restores TypeWhisper. If its status
  is unavailable, the key remains unavailable for this experimental mode until a
  new hidden snapshot is confirmed; switch off Hold for Siri to use just dictation.
  A press never automatically starts dictation when a later snapshot shows dismissal.
- Hold for at least 500 ms when idle to request Siri. This is **TypeWhisper's**
  threshold. Apple documents [holding the microphone key or clicking the Siri
  menu icon](https://support.apple.com/guide/mac-help/turn-on-and-activate-siri-mchlb66b4ad6/mac),
  but does not publish an exact keyboard hold time.
- Siri must already be on and its menu-bar icon available. The app asks the actual
  system menu item to perform its [public Accessibility press action](https://developer.apple.com/documentation/applicationservices/1462091-axuielementperformaction).
  It does not replay keys, type a shortcut, change the user's input mode, or send
  any audio to Siri itself. Siri's interface and voice/text mode are up to macOS.
- No trusted menu item, no action. A hold never falls back to starting or stopping
  dictation. While TypeWhisper is recording, a short release can still stop ordinary
  dictation; holding the key does not open Siri or interrupt the recording.
- After stopping dictation, completed feedback (including no speech, recovery, error, and successful insertion) does not reserve the microphone key.
  If speech recognition or delivery to the original text field (including Auto Enter) is
  still finishing, keep holding the key. An accepted hold opens Siri once delivery is
  safe, without waiting for the banner to disappear. Releasing a waiting hold cancels
  the request: Siri does not pop up later.

## Physical-key acceptance check

Use only the experimental build, with no second app handling the microphone key.
Grant Accessibility access only if you intend to use this feature. On some systems, the
event tap will omit key-down/up until Input Monitoring is also granted and the app
is restarted. Check that tap delivery actually works; no permission or native
Dictation preference is changed automatically.

1. With the experiment **off**, verify that Toggle starts immediately on key-down.
2. With the experiment **on**, tap twice. Check for start/stop on release and no
   Apple Dictation overlay. Hold while recording: no Siri, no stop; tap to stop.
3. When idle, press and hold, without saying anything first. Confirm Siri appears
   **before releasing**, TypeWhisper stays idle, and release does not toggle either
   app. If desired, ask Siri a harmless question to distinguish voice input from
   **Type to Siri**.
4. With Siri listening, processing and displaying a response, tap or hold the microphone
   key repeatedly. Verify neither TypeWhisper nor Apple Dictation starts. Dismiss Siri
   through its normal controls or by clicking outside; once dismissal is confirmed,
   a new tap starts TypeWhisper. Repeat after opening Siri with its menu icon. Try with
   Apple Dictation enabled and disabled, restoring the original setting after testing.
5. Verify Fn + the microphone key sends ordinary F5 on a default function-row layout.
   Switch to Hybrid and Push-to-Talk to confirm their normal behavior.
6. With a trusted hidden Siri snapshot but no menu icon, a short press still starts
   TypeWhisper and a hold does not start dictation. With an unavailable snapshot,
   verify that neither Siri nor TypeWhisper nor Apple Dictation is inadvertently
   invoked. Re-enable permission or turn the experiment off to recover ordinary
   microphone dictation. With an unavailable event tap, the OS may handle events itself;
   TypeWhisper cannot suppress a gesture that macOS never delivers to it.
7. Stop a dictation in a separate text field. Hold the microphone key while the final
   result is still visible. The dictated text (and optional Auto Enter) should reach the
   original field once; Siri can open without waiting for the banner to dismiss. With
   slower final processing, release the hold before the text is delivered and confirm
   Siri does not open later. Leave existing system privacy permissions unchanged.

8. Check no-speech and permission-error banners, recovery audio, hovered final feedback,
   workflow/selection palettes, clipboard delivery and simultaneous audio recorder/live
   subtitles: Siri is never activated before real work ends, but completed feedback
   does not delay a held request.
