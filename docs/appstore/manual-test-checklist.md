# Manual test checklist: input and permissions

Start with a sandbox-signed build and fresh privacy permissions:
`scripts/appstore/build-dev.sh --run --reset-permissions`.

1. Setup wizard shows the optional Input Monitoring card and no Accessibility card; setup completes without granting anything but the microphone. Neither macOS nor TypeWhisper asks for Accessibility at any point of this list.
2. Dictate into TextEdit with a ⌥⌘ shortcut: the text lands on the clipboard, the "Press ⌘V to paste" notice appears without a settings button, and ⌘V pastes the text.
3. Turn TypeWhisper on under Accessibility in System Settings, as an update from 1.8 may find it, restart it and repeat step 2: the text still only lands on the clipboard.
4. Set the shortcut to Fn: the dashboard asks for Input Monitoring. After granting it, Fn works in other apps within about 2 s (otherwise retry after a restart). Note what the globe-key system action does.
5. Repeat for right Option, a double-tap shortcut, push-to-talk with release and mouse button 4.
6. A bare F-key shortcut works with Input Monitoring off and does not reach the frontmost app.
7. Esc during recording in another app cancels (with Input Monitoring) and also reaches that app. Without Input Monitoring, Esc only cancels while TypeWhisper is focused.
8. Settings show neither "Preserve clipboard content" nor "Terminal Apps", and a workflow's advanced settings show no Enter option. A workflow saved with Auto Enter "Always" copies its text and presses nothing. One saved with "When I say “press enter”" keeps those words in the text.
9. Prompt palette with text on the clipboard: the palette shows it under "Text from the clipboard", a workflow hotkey opens the palette instead of running right away, and the result lands on the clipboard.
10. Paste-last and the recent-transcriptions palette copy the text and show the notice.
11. Website workflows do not match; calendar meeting auto-start still works for Zoom and Teams.
12. Exported diagnostics contain `inputMonitoringGranted`.
13. Direct insertion with Premium: local builds cannot buy or sign in, so install the TestFlight build and buy Premium there. TestFlight purchases are free. Before the next step, open an app and type a few characters into its text field, which makes it read the list of services. Then choose F13 under **Settings > Hotkeys**. "Getting F13 ready…" disappears by itself. In the app that was already open, the text is copied and the message asks for one restart of that app. Then dictate in TextEdit, Safari, Chrome, an Electron app and Terminal, each opened after that: press F13 twice around a sentence, then hold it while speaking. The text appears in the field and the clipboard keeps its content. Repeat with ⇧⌘Space and ⌃⌥⌘Space, with and without Input Monitoring. No press may start or stop twice.
    Hold F13 alone with Input Monitoring off, speak and release it: the text has to appear in the field, not on the clipboard.
14. The same without Premium: the text lands on the clipboard with the "Press ⌘V to paste" notice.
15. Without Input Monitoring, start with ⇧⌘Space in a text field, click the desktop and stop with **Stop Dictation** in the menu bar or another dictation shortcut: the text lands on the clipboard. With Input Monitoring, ⇧⌘Space stops it there too.
16. Record Fn: it keeps recording and the text is copied. The Hotkeys page offers **Choose Key**. Choose F14 after F13: "F13 no longer dictates" shows up, and F13 does nothing in text fields.
17. Quit TypeWhisper, and in a second run kill it: no app from `Contents/Library/InsertionKeys` keeps running.
