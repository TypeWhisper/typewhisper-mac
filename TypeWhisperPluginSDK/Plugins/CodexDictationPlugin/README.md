# Codex Dictation

An independent cloud transcription plugin for the direct-download edition of TypeWhisper 1.8.3 or later on macOS 14 or later. It uses a file-backed Codex sign-in with ChatGPT; no separate API key, server, or local speech model is needed.

1. Sign in to Codex with ChatGPT and use file-backed credential storage. The plugin reads `$CODEX_HOME/auth.json` if set, otherwise `~/.codex/auth.json`. It does not manage or refresh the sign-in.
2. In TypeWhisper, open **Codex Dictation** settings and select **Check Sign-in**. The check is local; it does not send audio or verify remote account access.
3. Enable **Allow TypeWhisper to send audio to ChatGPT**, choose **Use as engine**, and use your usual dictation hotkey. Turn the setting off or switch engines to stop using the plugin.

The plugin sends the recorded audio directly to ChatGPT only after recording ends and only when uploads are enabled. The request does not include a language hint, model ID, or prompt. Logs record status and timing, not audio, transcripts, or credentials. Streaming and translation are not supported.

Run `swift test --package-path TypeWhisperPluginSDK --filter CodexDictationPluginTests` from the TypeWhisper repository to test request formatting, credential parsing, and response handling without sending audio.
