# Protocol, version 1

The helper reads requests from standard input and writes answers to standard
output. It opens no network connection and only the files a request names.

- A request is one JSON object on one line. A request with `samples` is followed
  by that many samples as raw 32-bit little-endian floats, 16 kHz mono, at most
  ten minutes at once.
- An answer is one JSON object on one line.
- Right after its start the helper writes
  `{"protocol": 1, "helper": "0.2.0", "library": 10}`.
- The helper exits when its standard input ends, also in the middle of a
  recognition. It exits with status 2 when it cannot understand a request.

Every request except `close` has an `id`, a number the client never uses twice,
and gets one answer with this `id`. The `id` of a request that opens something is
its handle in later requests, once the answer arrived.

| Request | Fields | Answer |
|---|---|---|
| `load` | `model`, `vad` (paths), `threads` | `languages`: the codes of the model |
| `loadDetector` | `model`, `vad` (paths), `threads` | `languages`: the codes it knows |
| `open` | `model` (handle), `language`, `mode`: `live` or `file`, optional `terms` | `opened` |
| `push` | `session` (handle), `samples` | `events` (live) or `words` (file) |
| `finish` | `session` | the last `events` or `words`; the session is over |
| `speech` | `detector` (handle), `samples` | `speech`: seconds of speech |
| `detect` | `detector`, `candidates` (codes), `samples` | `detected`: `language` and `probability`, or `null` |
| `close` | `handle` | none; open requests of a closed session get none either |

An answer has `error` with a `code` and a `message` instead when a request fails.
The codes are `load`, `language` and `handle`.

`terms` are words or phrases to prefer where the audio leaves a choice, such as names.
The answer may write them in another case ("Typewhisper"), so the client restores their
spelling. Up to 64 are all used. Of more, the helper chooses again and again the 64 that
resemble what it hears; a `file` session then takes about twice the time. Terms the model
has a single token for have no effect.

`words` are the new final words: `text`, `start` and `end` in seconds, and `join`
if the word follows without a space. `events` change the words of a live session:

- `commit`: `words` that are final now.
- `replace`: `words` replace all final ones.
- `partial`: `open` and `tail`, words that can still change. They replace the ones
  of the `partial` before.

Sessions work at the same time. The requests of one session are answered in order.

```
> {"op":"load","id":1,"model":"/models/fr-de.tzf","vad":"/models/silero_vad.onnx","threads":4}
< {"id":1,"languages":["fr","de"]}
> {"op":"open","id":2,"model":1,"language":"de","mode":"file"}
< {"id":2,"opened":true}
> {"op":"push","id":3,"session":2,"samples":48000}   (followed by 192000 bytes)
< {"id":3,"words":[]}
> {"op":"finish","id":4,"session":2}
< {"id":4,"words":[{"text":"Guten","start":0.4,"end":0.7},{"text":"Tag.","start":0.7,"end":1.1}]}
```
