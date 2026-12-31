# tinyasr-helper

Runs [tinyasr](https://github.com/dkaraush/tinyasr) in a process of its own:
speech recognition for files and for live audio, and the detection of the spoken
language, on the CPU. A program starts the helper and talks to it over standard
input and output. [PROTOCOL.md](PROTOCOL.md) describes how, so any program can use
it.

In its own process, a crash of the recognition does not end the program that uses it,
and the memory is free again as soon as the helper ends.

The TinyASR plugin of TypeWhisper for Mac contains a build of it. The helper
contains no models: the plugin downloads them from
[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR).

## Build

The program needs Rust 1.101.0 and nothing from the system beyond the standard
library, so it builds on any platform tinyasr supports:

```sh
cargo build --release --locked
```

For the plugin of the Mac app, commit the sources first, then run

```sh
./build.sh ../../TypeWhisperPluginSDK/Plugins/TinyASRPlugin
```

It writes `Helpers/tinyasr-helper` and `HELPER-SOURCE.txt`, the link to the commit it
was built from. `Cargo.toml` names the revision of tinyasr, `Cargo.lock` the ones of
all other libraries.

## Changes

The protocol version only changes when an old client would stop working. New optional
fields raise the version of the helper, which it reports when it starts.

- 0.2.1: Recordings that start right with speech no longer come back empty. A `file`
  session puts half a second of silence before the audio. A `live` session that found no
  words is recognized once more that way when it finishes. Times still count from the
  client's first sample.
- 0.2.0: `open` takes `terms`, words the recognition should prefer, such as the entries
  of a dictionary. The client restores their spelling, see [PROTOCOL.md](PROTOCOL.md).
- 0.1.0: First version.

## License

The helper is licensed under the GNU General Public License, version 3 or later, see
[LICENSE](LICENSE). tinyasr and its models are licensed under the Apache License 2.0,
see [THIRD-PARTY-LICENSES.txt](THIRD-PARTY-LICENSES.txt).
This is not an official project of the tinyasr authors.
