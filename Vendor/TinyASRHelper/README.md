# tinyasr-helper

Runs [tinyasr](https://github.com/dkaraush/tinyasr) in a process of its own:
speech recognition for files and for live audio, and the detection of the spoken
language, on the CPU. A program starts the helper and talks to it over standard
input and output. [PROTOCOL.md](PROTOCOL.md) describes how, so any program can use
it.

The TinyASR plugin of TypeWhisper for Mac contains a build of it. The helper
contains no models: the plugin downloads them from
[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR).

## Build

macOS on Apple silicon, Rust 1.101.0:

```sh
./build.sh tinyasr-helper
```

`Cargo.toml` names the revision of tinyasr, `Cargo.lock` the ones of all other
libraries. In the repository of the app, write the result to
`TypeWhisperPluginSDK/Plugins/TinyASRPlugin/Helpers/tinyasr-helper`.

## License

GNU General Public License, version 3 or later, like tinyasr and its models. See
[LICENSE](LICENSE) and [THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt).
This is not an official project of the tinyasr authors.
