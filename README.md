# flutter_neutts

On-device [NeuTTS Mini 1](https://github.com/neuphonic/neutts) text-to-speech
for Flutter, via FFI. Nine languages including Chinese, streaming PCM output,
24 kHz mono float32.

## Architecture

- **Native libraries are prebuilt, never compiled by app builds.**
  GitHub Actions in this repo builds `libneutts` for every platform and
  architecture in the table below from a pinned upstream commit
  (`neuphonic/neutts` v2.1.0, `dfd1c3c88297c190f69ca6b7f7b3431373a211fa`)
  and publishes tarballs + `SHA256SUMS` to this repo's Releases.
  The plugin's platform build scripts (Gradle / CocoaPods / CMake) download
  the matching tarball at app build time and verify its SHA256; any download
  or checksum failure fails the build with a clear error.
- **Model files are not in this repo and not in the app package.**
  The app downloads them at runtime (about 80 MB) and passes file paths to
  the plugin, same pattern as Whisper/TinyASR model downloads.
- **Text front-end data** (`neutts-data`) ships inside the prebuilt tarballs.
  `NeuTts.bundledDataDir()` resolves it per platform (Android: extracted
  from app assets on first use; desktop: beside the executable; Apple:
  inside `NeuTTS.xcframework`).
- **Architecture support:**

  | Platform | Architectures | Notes |
  |---|---|---|
  | Android | arm64-v8a, x86_64 | x86_64 is for emulators |
  | iOS | arm64 (+ arm64 simulator) | upstream `build_apple.sh` is arm64-only |
  | macOS | arm64 | Apple silicon; no Intel slice upstream |
  | Windows | x64, arm64 | |
  | Linux | x64, arm64 | |
  | Web | WASM (SIMD) | see "Web" below |

  The platform build scripts pick the tarball matching the target
  architecture automatically (Android ABI / `CMAKE_SYSTEM_PROCESSOR`).

- **Telemetry is off.** The plugin always opens models with
  `telemetry = 0`, and CI builds carry no reporting endpoint.

## Usage

```yaml
dependencies:
  flutter_neutts:
    git:
      url: https://github.com/aiyakuaile/flutter_neutts.git
      ref: v0.2.0
```

```dart
import 'package:flutter_neutts/flutter_neutts.dart';

final tts = NeuTts.open(
  backbonePath: '$modelDir/neutts-backbone-q8_0.gguf',
  decoderPath: '$modelDir/neutts-decoder-q8_0.gguf',
  dataDir: await NeuTts.bundledDataDir(),
);
tts.voiceOpen(
  name: 'lin',
  voicePath: '$modelDir/voices/lin.mtv',
  transcript: '<transcript of the voice recording>',
  language: 'zh',
);

// Whole utterance (blocking; prefer the async APIs below on a UI
// isolate):
final pcm = tts.synthesize('你好，我是 V仔。', voice: 'lin', language: 'zh');

// Or streaming chunks (worker isolate, UI stays free):
await for (final chunk in tts.synthesizeStream(
  '你好，我是 V仔，今天想看点什么？',
  voicePath: '$modelDir/voices/lin.mtv',
  voiceTranscript: '<transcript of the voice recording>',
  language: 'zh',
)) {
  // play chunk (Float32List, 24 kHz mono)
}

tts.close();
```

One call speaks at most 30 seconds; split longer text at sentences.

**Non-blocking use (recommended in apps):** `NeuTts.openAsync(...)`
opens the model on a dedicated worker isolate that owns the model and
voice handles; `voiceOpenAsync`, `synthesizeAsync`,
`synthesizeStreamByVoice`, `synthesizeWithWordsAsync` and
`createVoiceAsync` then never block the UI isolate. Cancelling a
stream subscription stops synthesis (the worker restarts lazily and
voices reopen). The synchronous APIs above remain for worker-isolate
or CLI use and throw on an `openAsync` instance.

### Word timings

`synthesizeWithWords` (native, blocking) / `synthesizeWithWordsAsync`
(both platforms) return PCM plus per-word timings for highlighting;
`synthesizeStreamWithWords` streams PCM and reports each word via
`onWord` as soon as its timing is final:

```dart
final result = await tts.synthesizeWithWordsAsync('你好，我是 V仔。',
    voice: 'lin', language: 'zh');
for (final w in result.words) {
  print('${w.text} ${w.start}s..${w.end}s');
}
```

### Voice cloning

Clone a voice from a 5–8 s recording (mono float32 PCM, exact
transcript). Only clone a voice you have the right to use. Creating a
voice additionally needs `neutts-voice-encoder-q8_0.gguf` (~49 MB,
read for that call only); the cloned `.mtv` then opens like a built-in
voice with the same transcript/language, no encoder needed:

```dart
final warnings = tts.createVoice(
  name: 'mine',
  encoderPath: '$modelDir/neutts-voice-encoder-q8_0.gguf',
  samples: recordedPcm, // Float32List in [-1, 1]
  sampleRate: 16000,
  transcript: '<every word spoken in the recording>',
  language: 'zh',
  outVoicePath: '$modelDir/voices/mine.mtv',
);
// warnings: VoiceCloneWarning bits, e.g. noisy/short recording;
// VoiceCloneWarning.describe(warnings) for display. The voice is
// registered and ready for synthesize() either way.
```
Built-in Chinese voices: `wei` (male), `lin` (female), `jun` (male).
Each voice file needs the transcript of its recording (see `voices.json`
in the upstream repo / model mirror).

## Try the example

The `example/` app exercises every plugin feature: a demo home page
plus a dedicated Downloads page (per-file description/size/progress,
resumable native downloads with source fallback and SHA256
verification), model download with
progress and SHA256 verification, voice/language selection, whole-utterance
and streaming synthesis with timing metrics, word-timing highlight during
playback, voice cloning (record 5–8 s, download the ~49 MB encoder,
clone, speak in the cloned voice), language-support query, and
stop/interrupt. Platform folders for Android, iOS, macOS, Windows,
Linux and Web are included, with microphone permission entries already
declared: Android `RECORD_AUDIO` (+ `INTERNET` for the model download),
iOS `NSMicrophoneUsageDescription`, macOS usage description plus the
`com.apple.security.device.audio-input` entitlement (and network client
entitlement for the model download). Windows and Linux need no manifest
permission; the `record` package uses the system audio stack there. On
Web the microphone goes through `getUserMedia`, which requires HTTPS or
localhost. The app asks for microphone permission when you first tap
Record; if you denied it, enable microphone access for the app in
system settings and tap Record again.

```bash
cd example
flutter run          # Android, iOS, macOS, Windows, Linux, or: flutter run -d chrome
```

Tap **Download model** first (about 80 MB from a community mirror, verified
against pinned SHA256 digests; GGUF files try ModelScope first, then
hf-mirror/huggingface.co on native and huggingface.co on web — see the
CORS note under "Web"), then
pick a voice and synthesize. Note the example collects streamed chunks and
plays them at the end while showing first-chunk latency; a production app
would feed chunks into a PCM stream player as they arrive.

## Web

Web runs the same runtime compiled to WebAssembly (Emscripten; bridge in
`web/native/`, built by CI into `neutts-web.mjs/.wasm` plus a
multi-threaded `neutts-web-mt` pair, published as individual Release
assets). There are no file paths in a browser, so web uses URL/bytes
variants of the API; everything else (voices, streaming, PCM format) is
the same:

```dart
final tts = await NeuTts.openWeb(
  backboneUrl: 'https://…/neutts-backbone-q8_0.gguf',
  decoderUrl: 'https://…/neutts-decoder-q8_0.gguf',
  onProgress: (fraction, label) {
    // fraction is the 0..1 progress of the single file named by
    // label ('engine' | 'backbone' | 'decoder'), never an aggregate
  },
);
await tts.voiceOpenWeb(
  name: 'wei',
  voiceUrl: 'https://…/voices/wei.mtv',
  transcript: '<transcript of the voice recording>',
  language: 'zh',
);
final pcm = await tts.synthesizeAsync('你好，我是 V仔。',
    voice: 'wei', language: 'zh');
// or streaming: tts.synthesizeStreamByVoice(...)
```

- **First visit downloads ~80 MB** (model) plus the WASM engine; both are
  stored in the browser Cache API, so later visits start from cache.
  Downloads are whole-file with one automatic retry (the Cache API has
  no partial state, so web cannot byte-range resume); a response is
  cached only after its full body matches Content-Length, and a corrupt
  cache entry is evicted and re-fetched instead of bricking later
  visits. `NeuTts.cacheWebFile(url, onProgress: …)` pre-downloads a
  file (e.g. the cloning encoder) into the cache.
  The text front-end data (including Chinese) is embedded in the WASM
  module. Japanese is not in the web build (107 MB dictionary).
- **The engine runs in a Web Worker** (`tts.threaded == true`), so
  opening, synthesis and cloning never block the page; cancelling a
  stream terminates and lazily restarts the worker. The
  single-threaded engine build runs inside the worker (the
  multi-threaded pair would need COOP/COEP plus cross-origin pthread
  workers). If Workers are unavailable (strict CSP), the engine falls
  back to the main thread and synthesis blocks the page.
- **WASM SIMD is required** (all modern browsers).
- **Downloads need CORS.** Browsers only fetch cross-origin files from
  hosts sending `Access-Control-Allow-Origin`. huggingface.co (and its
  CDN) and GitHub Pages do; **hf-mirror and GitHub Release assets do
  not** — pointing web downloads at either fails with
  `TypeError: Failed to fetch`. So on web, download the model from
  huggingface.co, not via hf-mirror. ModelScope
  (`oddmeta/neutts-mini-1-q8-0`, the three GGUF files, hashes identical
  to the HF mirror; no voice files) is fast in mainland China, but its
  large-file responses were observed without CORS headers, so the
  the example uses the original huggingface.co URLs on web, no mirrors;
  voices always come from huggingface.co. The engine
  files default to this repo's GitHub Pages mirror of the Release
  assets (`https://aiyakuaile.github.io/flutter_neutts/v<version>/`,
  first shipped in v0.2.0). Pass `wasmBaseUrl` to `openWeb` to self-host
  `neutts-web*.mjs/.wasm` next to your app instead — recommended if your
  COEP policy blocks cross-origin fetches.
- On web, `NeuTts.open`/`voiceOpen`/`synthesize` (path/sync variants)
  throw `UnsupportedError`; on native, `openWeb`/`voiceOpenWeb` throw.
  `synthesizeAsync` and `synthesizeStreamByVoice` work on both.
- Voice cloning and word timings on web (`createVoiceWeb`,
  `synthesizeWithWordsAsync`, `synthesizeStreamWithWords`) need a WASM
  engine built with the `nw_clone`/`nw_speak_words` bridge — that lands
  in the next release after v0.2.0. With an older engine they throw
  `UnsupportedError` (`tts.supportsCloneAndWords` checks up front);
  self-host a newer engine via `wasmBaseUrl` to use them sooner.
  `createVoiceWeb` returns the cloned `.mtv` bytes so the app can
  persist them and reopen with `voiceOpenWeb`.


## Downloading the model at runtime

Upstream model files are in a gated Hugging Face repo
(`neuphonic/neutts-mini-1`, account + terms + token). Community ungated
mirrors carry byte-identical files and can be downloaded without a token,
for example:

- `https://huggingface.co/exoplanet/neutts-mini-1`
- `https://huggingface.co/Kiyowwu/neuvoice-models`
- `https://huggingface.co/lunahr/neutts-mini-1-ungated`
- `https://modelscope.cn/models/oddmeta/neutts-mini-1-q8-0` (GGUF files
  only, no voices; fast in mainland China)

Files needed for synthesis with built-in voices:

- `neutts-backbone-q8_0.gguf` (~54 MB)
- `neutts-decoder-q8_0.gguf` (~24 MB)
- `voices/<name>.mtv` + its transcript

Voice cloning additionally needs `neutts-voice-encoder-q8_0.gguf` (~49 MB).
For mainland-China users on native platforms, route Hugging Face downloads
through a mirror (e.g. hf-mirror) with fallback to the official host, and
verify SHA256 against the mirror's `SHA256SUMS` where provided. On web,
use huggingface.co directly (hf-mirror sends no CORS headers).

## Releasing prebuilt libraries

1. Bump `prebuilt_version.txt` and the podspec/pubspec versions.
2. Push a tag `v<version>` (or run the workflow manually with a version).
3. CI builds all platforms/architectures and publishes the Release.
4. To upgrade the upstream runtime, change `NEUTTS_REF` in
   `.github/workflows/build-prebuilt.yml`, then repeat the above.

Normal pushes only run `flutter analyze`; native builds never run on push.

## Licensing

- This plugin's own code: MIT (see `LICENSE`).
- NeuTTS model and runtime: **NeuTTS Open License 1.1** — free for
  personal use and for companies under the license's annual-revenue
  threshold (USD 1M at the time of writing); above it a commercial license
  from Neuphonic is required. Generated audio is covered by the same terms.
  Read the `LICENSE` shipped in each prebuilt tarball before shipping.
- Built-in voice recordings have their own attribution requirements
  (see `VOICES.md` upstream).
