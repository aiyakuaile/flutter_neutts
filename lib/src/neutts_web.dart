// Web implementation: NeuTTS Mini 1 compiled to WebAssembly.
//
// The WASM engine (neutts-web.mjs/.wasm) is published as individual
// assets on this repo's GitHub Releases and mirrored to GitHub Pages
// (Release assets send no CORS headers, so browsers cannot fetch them
// cross-origin; Pages sends Access-Control-Allow-Origin: *). Model
// files come from caller-supplied URLs or bytes and are cached in the
// browser Cache API so the ~80 MB download happens once. The text
// front-end data (neutts-data, incl. Chinese) is embedded in the WASM
// module at /data, so no separate data download is needed.
//
// The engine runs in a Web Worker: model opening, voice opening,
// synthesis and cloning never block the page's main thread, so the UI
// stays interactive and a stream can be cancelled (the worker is
// terminated and lazily restarted, voices reopen from retained bytes).
// The single-threaded engine build is used inside the worker; the
// multi-threaded build would need COOP/COEP plus cross-origin pthread
// workers, which the Pages mirror cannot provide. If Worker creation
// fails (strict CSP), the engine falls back to the main thread and
// synthesis blocks the page, as before.
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'neutts_common.dart';

class NeuTts {
  NeuTts._();

  static const int sampleRate = 24000;

  /// Release whose assets carry the WASM engine. The web assets first
  /// ship in v0.2.0; pass `wasmBaseUrl` to self-host them instead.
  static const String webAssetVersion = '0.2.0';
  static const String _defaultWasmBase =
      'https://aiyakuaile.github.io/flutter_neutts/v$webAssetVersion/';

  static const _languageCodes = [
    'zh', 'en', 'fr', 'de', 'es', 'pt', 'it', 'ko', 'ja'
  ];

  /// True when synthesis runs off the main thread (Web Worker). The
  /// engine itself is the single-threaded build either way.
  bool get threaded => _engine is _WorkerEngine;

  _Engine? _engine;
  bool _closed = false;
  int _nextId = 1;
  String _version = '';
  bool _supportsClone = false;
  final Map<String, bool> _supports = {};
  final Map<String, int> _voices = {};
  final Map<String, ({Uint8List bytes, String transcript, String language})>
      _voiceRegistry = {};
  final Map<int, Completer<int>> _pending = {};
  final Map<int, void Function(Float32List)> _audioSinks = {};
  final Map<int, void Function(WordTiming)> _wordSinks = {};
  final Map<int, Completer<({int status, int warnings, Uint8List? voiceBytes})>>
      _clonePending = {};

  // Retained for worker restart after a cancel: engine + model bytes
  // (voices live in _voiceRegistry). ~100 MB worst case, held only
  // while the instance is open.
  String _mjsUrl = '';
  Uint8List? _mjsBytes;
  Uint8List? _wasmBytes;
  Uint8List? _backboneBytes;
  Uint8List? _decoderBytes;
  Future<void>? _restarting;

  /// True when the loaded WASM engine supports voice cloning and word
  /// timings (engines before v0.3.0 do not; self-host a newer engine
  /// via `wasmBaseUrl` or wait for the next release).
  bool get supportsCloneAndWords => _supportsClone;

  void _requireCloneAndWords() {
    if (!supportsCloneAndWords) {
      throw UnsupportedError(
          'this WASM engine predates voice cloning / word timings; '
          'use an engine from v0.3.0+ (wasmBaseUrl) once released');
    }
  }

  static String get version => throw UnsupportedError(
      'NeuTts.version needs an open model on web; see versionOf()');

  /// Native library version string, e.g. "2.1.0".
  String versionOf() => _version;

  static Future<String> bundledDataDir() async => '/data';

  static NeuTts open({
    required String backbonePath,
    required String decoderPath,
    String? dataDir,
    int nThreads = 0,
  }) =>
      throw UnsupportedError(
          'NeuTts.open (file paths) is not available on web; use openWeb');

  /// Native only: opens a model on a worker isolate. Throws on web;
  /// use [openWeb] (which already runs in a Web Worker).
  static Future<NeuTts> openAsync({
    required String backbonePath,
    required String decoderPath,
    String? dataDir,
    int nThreads = 0,
  }) =>
      throw UnsupportedError(
          'NeuTts.openAsync (file paths) is not available on web; use openWeb');

  /// Opens a model on web. Backbone/decoder come from URLs (downloaded
  /// once, then served from the Cache API) or raw bytes. [wasmBaseUrl]
  /// points at a folder containing neutts-web.mjs/.wasm; defaults to
  /// this repo's GitHub Pages mirror of the Release assets
  /// (CORS-enabled). The engine runs in a Web Worker so opening and
  /// synthesis never block the page.
  static Future<NeuTts> openWeb({
    String? backboneUrl,
    Uint8List? backboneBytes,
    String? decoderUrl,
    Uint8List? decoderBytes,
    String? wasmBaseUrl,
    NeuTtsDownloadProgress? onProgress,
  }) async {
    if ((backboneUrl == null) == (backboneBytes == null) ||
        (decoderUrl == null) == (decoderBytes == null)) {
      throw ArgumentError(
          'pass exactly one of backboneUrl/backboneBytes and decoderUrl/decoderBytes');
    }
    final base = wasmBaseUrl ?? _defaultWasmBase;

    // Fetch sequentially so each label's fraction is that file's own
    // progress and only moves forward.
    Future<Uint8List> fetch(String url, String label) =>
        _fetchCached(url, onBytes: (received, length) {
          onProgress?.call(
              length == 0 ? 0 : (received / length).clamp(0.0, 1.0), label);
        });

    final engineUrls = ['${base}neutts-web.mjs', '${base}neutts-web.wasm'];
    final modelUrls = [
      if (backboneUrl != null) backboneUrl,
      if (decoderUrl != null) decoderUrl,
    ];
    try {
      final mjsBytes = await fetch(engineUrls[0], 'engine');
      final wasmBytes = await fetch(engineUrls[1], 'engine');
      final backbone = backboneBytes ?? await fetch(backboneUrl!, 'backbone');
      final decoder = decoderBytes ?? await fetch(decoderUrl!, 'decoder');

      final tts = NeuTts._()
        .._mjsUrl = engineUrls[0]
        .._mjsBytes = mjsBytes
        .._wasmBytes = wasmBytes
        .._backboneBytes = backbone
        .._decoderBytes = decoder;
      await tts._startEngine();
      return tts;
    } catch (_) {
      // A corrupt/truncated cache entry must not brick every future
      // visit: evict what we may have cached so a retry re-downloads.
      await _evictCache([...engineUrls, ...modelUrls]);
      rethrow;
    }
  }

  Future<void> _startEngine() async {
    _Engine engine;
    try {
      engine = await _WorkerEngine.start(this);
    } catch (_) {
      // Worker unavailable (CSP, old browser): main-thread fallback.
      engine = await _InlineEngine.start(this);
    }
    _engine = engine;
    _version = engine.version;
    _supportsClone = engine.supportsClone;
    _supports
      ..clear()
      ..addAll(engine.supports);
    // Reopen registered voices (worker restart after cancel).
    for (final e in _voiceRegistry.entries) {
      final handle = await _openVoiceInEngine(
          e.value.bytes, e.value.transcript, e.value.language);
      _voices[e.key] = handle;
    }
  }

  /// Terminates the worker (the only way to interrupt a synchronous
  /// WASM synthesis) and lazily restarts it on next use.
  void _killEngine() {
    final engine = _engine;
    _engine = null;
    _voices.clear();
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(NeuTtsException(-1, 'synthesis stopped'));
      }
    }
    _pending.clear();
    for (final c in _clonePending.values) {
      if (!c.isCompleted) {
        c.completeError(NeuTtsException(-1, 'synthesis stopped'));
      }
    }
    _clonePending.clear();
    engine?.dispose();
  }

  Future<_Engine> _ensureEngine() async {
    _checkOpen();
    if (_engine != null) return _engine!;
    await (_restarting ??= _startEngine().whenComplete(() {
      _restarting = null;
    }));
    return _engine!;
  }

  /// Downloads [url] into the Cache API without opening anything, so
  /// an app can pre-fetch e.g. the cloning encoder with its own
  /// progress row. Whole-file retry only: the Cache API has no
  /// resumable partial state.
  static Future<void> cacheWebFile(String url,
      {NeuTtsDownloadProgress? onProgress}) async {
    await _fetchCached(url, onBytes: (received, length) {
      onProgress?.call(
          length == 0 ? 0 : (received / length).clamp(0.0, 1.0), 'file');
    });
  }

  static Future<void> _evictCache(List<String> urls) async {
    try {
      final cache = await web.window.caches.open('flutter-neutts-v1').toDart;
      for (final url in urls) {
        await cache.delete(url.toJS).toDart;
      }
    } catch (_) {
      // Best effort: eviction failure must not mask the real error.
    }
  }

  bool supportsLanguage(String language) {
    _checkOpen();
    return _supports[language] ?? false;
  }

  Future<bool> supportsLanguageAsync(String language) async =>
      supportsLanguage(language);

  void voiceOpen({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) =>
      throw UnsupportedError(
          'voiceOpen (file path) is not available on web; use voiceOpenWeb');

  /// Native only. Throws on web; use [voiceOpenWeb].
  Future<void> voiceOpenAsync({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) =>
      throw UnsupportedError(
          'voiceOpenAsync (file path) is not available on web; use voiceOpenWeb');

  Future<int> _openVoiceInEngine(
      Uint8List bytes, String transcript, String language) async {
    final engine = _engine!;
    final id = _nextId++;
    final done = Completer<int>();
    _pending[id] = done;
    engine.voice(id, bytes, transcript, language);
    final handle = await done.future;
    if (handle < 0) {
      throw NeuTtsException(-handle, engine.lastError);
    }
    return handle;
  }

  /// Opens a voice from a URL (cached) or raw .mtv bytes. Runs in the
  /// Web Worker; the page stays interactive.
  Future<void> voiceOpenWeb({
    required String name,
    String? voiceUrl,
    Uint8List? voiceBytes,
    required String transcript,
    required String language,
    NeuTtsDownloadProgress? onProgress,
  }) async {
    _checkOpen();
    if ((voiceUrl == null) == (voiceBytes == null)) {
      throw ArgumentError('pass exactly one of voiceUrl/voiceBytes');
    }
    final bytes = voiceBytes ??
        await _fetchCached(voiceUrl!, onBytes: (received, length) {
          onProgress?.call(
              length == 0 ? 0 : (received / length).clamp(0.0, 1.0), 'voice');
        });
    await _ensureEngine();
    final handle = await _openVoiceInEngine(bytes, transcript, language);
    final old = _voices[name];
    if (old != null) _engine?.voiceClose(old);
    _voices[name] = handle;
    _voiceRegistry[name] =
        (bytes: bytes, transcript: transcript, language: language);
  }

  Float32List synthesize(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError(
          'synthesize is async on web; use synthesizeAsync or synthesizeStreamByVoice');

  Future<Float32List> synthesizeAsync(String text,
      {required String voice, required String language, int seed = 0}) async {
    final chunks = <Float32List>[];
    await for (final chunk in synthesizeStreamByVoice(text,
        voice: voice, language: language, seed: seed)) {
      chunks.add(chunk);
    }
    final total = chunks.fold<int>(0, (a, c) => a + c.length);
    final pcm = Float32List(total);
    var offset = 0;
    for (final c in chunks) {
      pcm.setRange(offset, offset + c.length, c);
      offset += c.length;
    }
    return pcm;
  }

  Stream<Float32List> synthesizeStream(String text,
          {required String voicePath,
          required String voiceTranscript,
          required String language,
          int seed = 0}) =>
      throw UnsupportedError(
          'synthesizeStream (file path) is not available on web; '
          'use synthesizeStreamByVoice');

  Stream<Float32List> synthesizeStreamByVoice(String text,
      {required String voice, required String language, int seed = 0}) =>
      _speakStream(text, voice: voice, language: language, seed: seed);

  Stream<Float32List> _speakStream(String text,
      {required String voice,
      required String language,
      required int seed,
      bool withWords = false,
      void Function(WordTiming)? onWord}) {
    _checkOpen();
    if (!_voiceRegistry.containsKey(voice)) {
      throw NeuTtsException(-1, 'voice "$voice" is not open');
    }
    late StreamController<Float32List> controller;
    var cancelled = false;
    controller = StreamController<Float32List>(
      onListen: () async {
        try {
          final engine = await _ensureEngine();
          if (cancelled) return;
          final handle = _voices[voice];
          if (handle == null) {
            throw NeuTtsException(-1, 'voice "$voice" is not open');
          }
          final id = _nextId++;
          _audioSinks[id] = (chunk) {
            if (!controller.isClosed) controller.add(chunk);
          };
          if (onWord != null) _wordSinks[id] = onWord;
          final done = Completer<int>();
          _pending[id] = done;
          if (withWords) {
            engine.speakWords(id, handle, text, language, seed);
          } else {
            engine.speak(id, handle, text, language, seed);
          }
          final status = await done.future;
          _audioSinks.remove(id);
          _wordSinks.remove(id);
          if (status != 0) {
            throw NeuTtsException(status, engine.lastError);
          }
          if (!controller.isClosed) await controller.close();
        } catch (e) {
          if (!cancelled && !controller.isClosed) {
            controller.addError(e);
            await controller.close();
          }
        }
      },
      onCancel: () {
        // A synchronous WASM call cannot read a stop message; killing
        // the worker is the stop. It restarts lazily, voices reopen.
        cancelled = true;
        _killEngine();
      },
    );
    return controller.stream;
  }

  int createVoice({
    required String name,
    required String encoderPath,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    required String outVoicePath,
  }) =>
      throw UnsupportedError(
          'createVoice (file paths) is not available on web; use createVoiceWeb');

  /// Native only. Throws on web; use [createVoiceWeb].
  Future<int> createVoiceAsync({
    required String name,
    required String encoderPath,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    required String outVoicePath,
  }) =>
      throw UnsupportedError(
          'createVoiceAsync (file paths) is not available on web; use createVoiceWeb');

  /// Clones a voice from a recording and registers it under [name].
  /// The encoder (~49 MB) comes from a URL (cached) or bytes; [samples]
  /// is mono float32 PCM in [-1, 1] at [sampleRate] Hz, 5–8 s of one
  /// person works best, [transcript] is every word spoken. Only clone
  /// a voice you have the right to use. Runs in the Web Worker.
  ///
  /// Returns warning bits (see [VoiceCloneWarning]) and the cloned
  /// voice's .mtv bytes — persist them and reopen later with
  /// [voiceOpenWeb] (same transcript/language) without the encoder.
  Future<({int warnings, Uint8List voiceBytes})> createVoiceWeb({
    required String name,
    String? encoderUrl,
    Uint8List? encoderBytes,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    NeuTtsDownloadProgress? onProgress,
  }) async {
    _checkOpen();
    _requireCloneAndWords();
    if ((encoderUrl == null) == (encoderBytes == null)) {
      throw ArgumentError('pass exactly one of encoderUrl/encoderBytes');
    }
    final bytes = encoderBytes ??
        await _fetchCached(encoderUrl!, onBytes: (received, total) {
          onProgress?.call(
              total == 0 ? 0 : (received / total).clamp(0.0, 1.0), 'encoder');
        });
    final engine = await _ensureEngine();
    final id = _nextId++;
    final done =
        Completer<({int status, int warnings, Uint8List? voiceBytes})>();
    _clonePending[id] = done;
    engine.clone(id, bytes, samples, sampleRate, transcript, language);
    final result = await done.future;
    if (result.status != 0 || result.voiceBytes == null) {
      throw NeuTtsException(result.status, engine.lastError);
    }
    await voiceOpenWeb(
        name: name,
        voiceBytes: result.voiceBytes,
        transcript: transcript,
        language: language);
    return (warnings: result.warnings, voiceBytes: result.voiceBytes!);
  }

  SynthesisResult synthesizeWithWords(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError(
          'synthesizeWithWords is async on web; use synthesizeWithWordsAsync');

  /// Whole-utterance synthesis with per-word timings.
  Future<SynthesisResult> synthesizeWithWordsAsync(String text,
      {required String voice, required String language, int seed = 0}) async {
    _requireCloneAndWords();
    final words = <WordTiming>[];
    final chunks = <Float32List>[];
    await for (final chunk in synthesizeStreamWithWords(text,
        voice: voice, language: language, seed: seed, onWord: words.add)) {
      chunks.add(chunk);
    }
    final total = chunks.fold<int>(0, (a, c) => a + c.length);
    final pcm = Float32List(total);
    var offset = 0;
    for (final c in chunks) {
      pcm.setRange(offset, offset + c.length, c);
      offset += c.length;
    }
    words.sort((a, b) => a.start.compareTo(b.start));
    return SynthesisResult(pcm, words);
  }

  /// Streaming synthesis with per-word timings via [onWord].
  Stream<Float32List> synthesizeStreamWithWords(String text,
      {required String voice,
      required String language,
      int seed = 0,
      required void Function(WordTiming) onWord}) {
    _requireCloneAndWords();
    return _speakStream(text,
        voice: voice, language: language, seed: seed,
        withWords: true, onWord: onWord);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _killEngine();
    _voiceRegistry.clear();
    _mjsBytes = _wasmBytes = _backboneBytes = _decoderBytes = null;
  }

  void _checkOpen() {
    if (_closed) throw NeuTtsException(-1, 'NeuTts instance is closed');
  }

  // ---- engine callbacks (worker or inline) ----

  void _onDone(int id, int status, String error) {
    if (status != 0) _engine?.lastError = error;
    _pending.remove(id)?.complete(status);
  }

  void _onVoice(int id, int handle, String error) {
    if (handle < 0) _engine?.lastError = error;
    _pending.remove(id)?.complete(handle);
  }

  void _onAudio(int id, Float32List pcm) => _audioSinks[id]?.call(pcm);

  void _onWord(int id, WordTiming word) => _wordSinks[id]?.call(word);

  void _onClone(int id, int status, int warnings, Uint8List? voiceBytes,
      String error) {
    if (status != 0) _engine?.lastError = error;
    _clonePending
        .remove(id)
        ?.complete((status: status, warnings: warnings, voiceBytes: voiceBytes));
  }
}

/// Transport to the WASM engine: a Web Worker (normal) or the main
/// thread (fallback). Callbacks land on [NeuTts] either way.
abstract class _Engine {
  String version = '';
  bool supportsClone = false;
  Map<String, bool> supports = {};
  String lastError = '';

  void voice(int id, Uint8List bytes, String transcript, String language);
  void voiceClose(int handle);
  void speak(int id, int handle, String text, String language, int seed);
  void speakWords(int id, int handle, String text, String language, int seed);
  void clone(int id, Uint8List encoderBytes, Float32List samples,
      int sampleRate, String transcript, String language);
  void dispose();
}

const _workerScript = r'''
let Module = null;
const enc = new TextEncoder();
function cstr(s) { return Module.stringToNewUTF8(s); }
function lastError() {
  const p = Module._nw_last_error();
  return p ? Module.UTF8ToString(p) : 'unknown error';
}
self.onmessage = async (e) => {
  const m = e.data;
  try {
    if (m.type === 'init') {
      const factory = (await import(m.mjsUrl)).default;
      const options = {
        wasmBinary: new Uint8Array(m.wasm),
        mainScriptUrlOrBlob: m.mjsUrl,
        locateFile: (path) => path,
        onDone: (id, status) => {
          if (id === 0) {
            if (status !== 0) {
              self.postMessage({type: 'fatal', status, error: lastError()});
            } else {
              const supports = {};
              for (const lang of m.languages) {
                const p = cstr(lang);
                supports[lang] = Module._nw_supports(p) !== 0;
                Module._free(p);
              }
              self.postMessage({
                type: 'ready',
                version: Module.UTF8ToString(Module._nw_version()),
                supportsClone: !!Module._nw_clone && !!Module._nw_speak_words,
                supports,
              });
            }
          } else {
            self.postMessage({type: 'done', id, status,
              error: status !== 0 ? lastError() : ''});
          }
        },
        onVoice: (id, handle) => self.postMessage(
          {type: 'voice', id, handle, error: handle < 0 ? lastError() : ''}),
        onAudio: (id, ptr, n) => {
          const pcm = Module.HEAPF32.slice(ptr / 4, ptr / 4 + n);
          Module._free(ptr);
          self.postMessage({type: 'audio', id, pcm}, [pcm.buffer]);
        },
        onWord: (id, index, textPtr, start, end) => {
          const text = Module.UTF8ToString(textPtr);
          Module._free(textPtr);
          self.postMessage({type: 'word', id, text, start, end});
        },
        onClone: (id, status, warnings) => {
          let voiceBytes = null;
          if (status === 0) {
            voiceBytes = Module.FS.readFile('/voices/cloned.mtv');
          }
          const msg = {type: 'clone', id, status, warnings,
            error: status !== 0 ? lastError() : '', voiceBytes};
          self.postMessage(msg, voiceBytes ? [voiceBytes.buffer] : []);
        },
      };
      Module = await factory(options);
      Module.FS.mkdirTree('/model');
      Module.FS.writeFile('/model/backbone.gguf', new Uint8Array(m.backbone));
      Module.FS.writeFile('/model/decoder.gguf', new Uint8Array(m.decoder));
      Module._nw_open(0, cstr('/model/backbone.gguf'),
        cstr('/model/decoder.gguf'));
    } else if (m.type === 'voice') {
      Module.FS.mkdirTree('/voices');
      const path = '/voices/v' + m.id + '.mtv';
      Module.FS.writeFile(path, new Uint8Array(m.bytes));
      Module._nw_voice(m.id, cstr(path), cstr(m.transcript), cstr(m.language));
    } else if (m.type === 'voiceClose') {
      Module._nw_voice_close(m.handle);
    } else if (m.type === 'speak') {
      Module._nw_speak(m.id, m.handle, cstr(m.text), cstr(m.language), m.seed);
    } else if (m.type === 'speakWords') {
      Module._nw_speak_words(m.id, m.handle, cstr(m.text), cstr(m.language),
        m.seed);
    } else if (m.type === 'clone') {
      Module.FS.mkdirTree('/voices');
      Module.FS.writeFile('/model/encoder.gguf', new Uint8Array(m.encoder));
      const samples = new Float32Array(m.samples);
      const ptr = Module._malloc(samples.length * 4);
      Module.HEAPF32.set(samples, ptr / 4);
      Module._nw_clone(m.id, cstr('/model/encoder.gguf'), ptr, samples.length,
        m.sampleRate, cstr(m.transcript), cstr(m.language),
        cstr('/voices/cloned.mtv'));
      Module._free(ptr);
    } else if (m.type === 'close') {
      Module._nw_close();
    }
  } catch (err) {
    self.postMessage({type: 'fatal', status: -1, error: String(err)});
  }
};
''';

class _WorkerEngine extends _Engine {
  _WorkerEngine._(this._worker);

  final web.Worker _worker;

  static Future<_WorkerEngine> start(NeuTts tts) async {
    final blob = web.Blob([_workerScript.toJS].toJS,
        web.BlobPropertyBag(type: 'text/javascript'));
    final url = web.URL.createObjectURL(blob);
    final worker = web.Worker(url.toJS, web.WorkerOptions(type: 'module'));
    final engine = _WorkerEngine._(worker);
    final ready = Completer<void>();
    worker.onmessage = ((web.MessageEvent event) {
      final data = event.data as JSObject;
      final type = data.getProperty<JSString>('type'.toJS).toDart;
      switch (type) {
        case 'ready':
          engine.version =
              data.getProperty<JSString>('version'.toJS).toDart;
          engine.supportsClone =
              data.getProperty<JSBoolean>('supportsClone'.toJS).toDart;
          final supports = data.getProperty<JSObject>('supports'.toJS);
          engine.supports = {
            for (final lang in NeuTts._languageCodes)
              lang: supports.getProperty<JSBoolean?>(lang.toJS)?.toDart ?? false,
          };
          if (!ready.isCompleted) ready.complete();
        case 'fatal':
          final status = data.getProperty<JSNumber>('status'.toJS).toDartInt;
          final error = data.getProperty<JSString>('error'.toJS).toDart;
          if (!ready.isCompleted) {
            ready.completeError(NeuTtsException(status, error));
          }
        case 'done':
          tts._onDone(
              data.getProperty<JSNumber>('id'.toJS).toDartInt,
              data.getProperty<JSNumber>('status'.toJS).toDartInt,
              data.getProperty<JSString>('error'.toJS).toDart);
        case 'voice':
          tts._onVoice(
              data.getProperty<JSNumber>('id'.toJS).toDartInt,
              data.getProperty<JSNumber>('handle'.toJS).toDartInt,
              data.getProperty<JSString>('error'.toJS).toDart);
        case 'audio':
          final pcm = data.getProperty<JSFloat32Array>('pcm'.toJS).toDart;
          tts._onAudio(data.getProperty<JSNumber>('id'.toJS).toDartInt, pcm);
        case 'word':
          tts._onWord(
              data.getProperty<JSNumber>('id'.toJS).toDartInt,
              WordTiming(
                  data.getProperty<JSString>('text'.toJS).toDart,
                  data.getProperty<JSNumber>('start'.toJS).toDartDouble,
                  data.getProperty<JSNumber>('end'.toJS).toDartDouble));
        case 'clone':
          final voiceBytes =
              data.getProperty<JSUint8Array?>('voiceBytes'.toJS)?.toDart;
          tts._onClone(
              data.getProperty<JSNumber>('id'.toJS).toDartInt,
              data.getProperty<JSNumber>('status'.toJS).toDartInt,
              data.getProperty<JSNumber>('warnings'.toJS).toDartInt,
              voiceBytes,
              data.getProperty<JSString>('error'.toJS).toDart);
      }
    }).toJS;
    worker.onerror = ((web.Event event) {
      if (!ready.isCompleted) {
        ready.completeError(
            NeuTtsException(-1, 'WASM worker failed to start'));
      }
    }).toJS;
    // Transfer copies so retained bytes survive for restart.
    final wasm = Uint8List.fromList(tts._wasmBytes!);
    final backbone = Uint8List.fromList(tts._backboneBytes!);
    final decoder = Uint8List.fromList(tts._decoderBytes!);
    final init = JSObject()
      ..setProperty('type'.toJS, 'init'.toJS)
      ..setProperty('mjsUrl'.toJS, tts._mjsUrl.toJS)
      ..setProperty('wasm'.toJS, wasm.buffer.toJS)
      ..setProperty('backbone'.toJS, backbone.buffer.toJS)
      ..setProperty('decoder'.toJS, decoder.buffer.toJS)
      ..setProperty('languages'.toJS,
          NeuTts._languageCodes.map((l) => l.toJS).toList().toJS);
    worker.postMessage(
        init,
        [wasm.buffer.toJS, backbone.buffer.toJS, decoder.buffer.toJS]
            .toJS as JSArray<JSAny?>);
    try {
      await ready.future.timeout(const Duration(seconds: 120));
    } catch (_) {
      worker.terminate();
      rethrow;
    } finally {
      web.URL.revokeObjectURL(url);
    }
    return engine;
  }

  void _post(JSObject message, [List<JSArrayBuffer> transfer = const []]) {
    if (transfer.isEmpty) {
      _worker.postMessage(message);
    } else {
      _worker.postMessage(message, transfer.toJS as JSArray<JSAny?>);
    }
  }

  JSObject _msg(String type, [Map<String, JSAny?> fields = const {}]) {
    final m = JSObject()..setProperty('type'.toJS, type.toJS);
    fields.forEach((k, v) => m.setProperty(k.toJS, v));
    return m;
  }

  @override
  void voice(int id, Uint8List bytes, String transcript, String language) {
    final copy = Uint8List.fromList(bytes);
    _post(
        _msg('voice', {
          'id': id.toJS,
          'bytes': copy.buffer.toJS,
          'transcript': transcript.toJS,
          'language': language.toJS,
        }),
        [copy.buffer.toJS]);
  }

  @override
  void voiceClose(int handle) =>
      _post(_msg('voiceClose', {'handle': handle.toJS}));

  @override
  void speak(int id, int handle, String text, String language, int seed) =>
      _post(_msg('speak', {
        'id': id.toJS, 'handle': handle.toJS, 'text': text.toJS,
        'language': language.toJS, 'seed': seed.toJS,
      }));

  @override
  void speakWords(int id, int handle, String text, String language, int seed) =>
      _post(_msg('speakWords', {
        'id': id.toJS, 'handle': handle.toJS, 'text': text.toJS,
        'language': language.toJS, 'seed': seed.toJS,
      }));

  @override
  void clone(int id, Uint8List encoderBytes, Float32List samples,
      int sampleRate, String transcript, String language) {
    final encoder = Uint8List.fromList(encoderBytes);
    final pcm = Float32List.fromList(samples);
    _post(
        _msg('clone', {
          'id': id.toJS,
          'encoder': encoder.buffer.toJS,
          'samples': pcm.buffer.toJS,
          'sampleRate': sampleRate.toJS,
          'transcript': transcript.toJS,
          'language': language.toJS,
        }),
        [encoder.buffer.toJS, pcm.buffer.toJS]);
  }

  @override
  void dispose() => _worker.terminate();
}

/// Main-thread fallback when Workers are unavailable: same protocol,
/// but synthesis blocks the page (pre-Worker behavior).
class _InlineEngine extends _Engine {
  _InlineEngine._(this._tts, this._module);

  final NeuTts _tts;
  final JSObject _module;

  static Future<_InlineEngine> start(NeuTts tts) async {
    final module =
        await _loadModule(tts._mjsBytes!, tts._wasmBytes!, tts._mjsUrl);
    final engine = _InlineEngine._(tts, module);
    engine._installCallbacks();
    engine._writeFile('/model/backbone.gguf', tts._backboneBytes!);
    engine._writeFile('/model/decoder.gguf', tts._decoderBytes!);
    final id = tts._nextId++;
    final opened = Completer<int>();
    tts._pending[id] = opened;
    module.callMethod<JSAny?>('_nw_open'.toJS, id.toJS,
        engine._newUtf8('/model/backbone.gguf').toJS,
        engine._newUtf8('/model/decoder.gguf').toJS);
    final status = await opened.future;
    if (status != 0) {
      throw NeuTtsException(status, engine.lastError);
    }
    engine.version = engine._utf8ToString(
        module.callMethod<JSNumber>('_nw_version'.toJS).toDartInt);
    engine.supportsClone =
        module.hasProperty('_nw_clone'.toJS).toDart &&
            module.hasProperty('_nw_speak_words'.toJS).toDart;
    engine.supports = {
      for (final lang in NeuTts._languageCodes)
        lang: engine._supports(lang),
    };
    return engine;
  }

  bool _supports(String language) {
    final ptr = _newUtf8(language);
    try {
      return _module
              .callMethod<JSNumber>('_nw_supports'.toJS, ptr.toJS)
              .toDartInt !=
          0;
    } finally {
      _free(ptr);
    }
  }

  void _installCallbacks() {
    _module.setProperty(
        'onDone'.toJS,
        ((JSNumber id, JSNumber status) {
          _tts._onDone(id.toDartInt, status.toDartInt,
              status.toDartInt != 0 ? _lastError() : '');
        }).toJS);
    _module.setProperty(
        'onVoice'.toJS,
        ((JSNumber id, JSNumber handle) {
          _tts._onVoice(id.toDartInt, handle.toDartInt,
              handle.toDartInt < 0 ? _lastError() : '');
        }).toJS);
    _module.setProperty(
        'onAudio'.toJS,
        ((JSNumber id, JSNumber ptr, JSNumber n) {
          final heap = _module.getProperty<JSFloat32Array>('HEAPF32'.toJS);
          final start = ptr.toDartInt ~/ 4;
          final view = heap.callMethod<JSFloat32Array>(
              'subarray'.toJS, start.toJS, (start + n.toDartInt).toJS);
          _tts._onAudio(id.toDartInt, Float32List.fromList(view.toDart));
          _free(ptr.toDartInt);
        }).toJS);
    _module.setProperty(
        'onWord'.toJS,
        ((JSNumber id, JSNumber index, JSNumber textPtr, JSNumber start,
            JSNumber end) {
          final text = _utf8ToString(textPtr.toDartInt);
          _free(textPtr.toDartInt);
          _tts._onWord(
              id.toDartInt,
              WordTiming(text, start.toDartDouble, end.toDartDouble));
        }).toJS);
    _module.setProperty(
        'onClone'.toJS,
        ((JSNumber id, JSNumber status, JSNumber warnings) {
          Uint8List? voiceBytes;
          if (status.toDartInt == 0) {
            final fs = _module.getProperty<JSObject>('FS'.toJS);
            voiceBytes = fs
                .callMethod<JSUint8Array>(
                    'readFile'.toJS, '/voices/cloned.mtv'.toJS)
                .toDart;
          }
          _tts._onClone(id.toDartInt, status.toDartInt, warnings.toDartInt,
              voiceBytes, status.toDartInt != 0 ? _lastError() : '');
        }).toJS);
  }

  int _newUtf8(String s) =>
      _module.callMethod<JSNumber>('stringToNewUTF8'.toJS, s.toJS).toDartInt;

  String _utf8ToString(int ptr) =>
      _module.callMethod<JSString>('UTF8ToString'.toJS, ptr.toJS).toDart;

  String _lastError() {
    final ptr = _module.callMethod<JSNumber>('_nw_last_error'.toJS).toDartInt;
    return ptr == 0 ? 'unknown error' : _utf8ToString(ptr);
  }

  void _free(int ptr) => _module.callMethod<JSAny?>('_free'.toJS, ptr.toJS);

  void _writeFile(String path, Uint8List bytes) {
    final fs = _module.getProperty<JSObject>('FS'.toJS);
    final dir = path.substring(0, path.lastIndexOf('/'));
    fs.callMethod<JSAny?>('mkdirTree'.toJS, dir.toJS);
    fs.callMethod<JSAny?>('writeFile'.toJS, path.toJS, bytes.toJS);
  }

  @override
  void voice(int id, Uint8List bytes, String transcript, String language) {
    final path = '/voices/v$id.mtv';
    _writeFile(path, bytes);
    _module.callMethod<JSAny?>('_nw_voice'.toJS, id.toJS, _newUtf8(path).toJS,
        _newUtf8(transcript).toJS, _newUtf8(language).toJS);
  }

  @override
  void voiceClose(int handle) =>
      _module.callMethod<JSAny?>('_nw_voice_close'.toJS, handle.toJS);

  @override
  void speak(int id, int handle, String text, String language, int seed) {
    _module.callMethodVarArgs<JSAny?>('_nw_speak'.toJS, [
      id.toJS, handle.toJS, _newUtf8(text).toJS, _newUtf8(language).toJS,
      seed.toJS,
    ]);
  }

  @override
  void speakWords(int id, int handle, String text, String language, int seed) {
    _module.callMethodVarArgs<JSAny?>('_nw_speak_words'.toJS, [
      id.toJS, handle.toJS, _newUtf8(text).toJS, _newUtf8(language).toJS,
      seed.toJS,
    ]);
  }

  @override
  void clone(int id, Uint8List encoderBytes, Float32List samples,
      int sampleRate, String transcript, String language) {
    _writeFile('/model/encoder.gguf', encoderBytes);
    _module
        .getProperty<JSObject>('FS'.toJS)
        .callMethod<JSAny?>('mkdirTree'.toJS, '/voices'.toJS);
    final samplePtr = _module
        .callMethod<JSNumber>('_malloc'.toJS, (samples.length * 4).toJS)
        .toDartInt;
    try {
      final heap = _module.getProperty<JSFloat32Array>('HEAPF32'.toJS);
      heap.callMethod<JSAny?>('set'.toJS, samples.toJS, (samplePtr ~/ 4).toJS);
      _module.callMethodVarArgs<JSAny?>('_nw_clone'.toJS, [
        id.toJS,
        _newUtf8('/model/encoder.gguf').toJS,
        samplePtr.toJS,
        samples.length.toJS,
        sampleRate.toJS,
        _newUtf8(transcript).toJS,
        _newUtf8(language).toJS,
        _newUtf8('/voices/cloned.mtv').toJS,
      ]);
    } finally {
      _free(samplePtr);
    }
  }

  @override
  void dispose() {
    try {
      _module.callMethod<JSAny?>('_nw_close'.toJS);
    } catch (_) {}
  }
}

/// Loads the Emscripten ES module from bytes (blob URL) and instantiates
/// it with the fetched .wasm. Inline fallback only.
Future<JSObject> _loadModule(
    Uint8List mjsBytes, Uint8List wasmBytes, String mjsUrl) async {
  final blob = web.Blob(
      [mjsBytes.toJS].toJS, web.BlobPropertyBag(type: 'text/javascript'));
  final url = web.URL.createObjectURL(blob);
  try {
    final factory = await _importModule(url);
    final options = JSObject();
    options.setProperty('wasmBinary'.toJS, wasmBytes.toJS);
    options.setProperty('mainScriptUrlOrBlob'.toJS, mjsUrl.toJS);
    options.setProperty(
        'locateFile'.toJS, ((JSString path, JSString prefix) => path).toJS);
    final promise = factory.callAsFunction(null, options) as JSPromise;
    return (await promise.toDart) as JSObject;
  } finally {
    web.URL.revokeObjectURL(url);
  }
}

Future<JSFunction> _importModule(String url) async {
  final key = '__flutterNeuttsImport${DateTime.now().microsecondsSinceEpoch}';
  final completer = Completer<JSFunction>();
  final script =
      web.document.createElement('script') as web.HTMLScriptElement;
  script.type = 'module';
  script.textContent = '''
import createNeuTTS from "$url";
window.$key = createNeuTTS;
window.dispatchEvent(new Event('$key'));
''';
  void handler(web.Event _) {
    final fn = web.window.getProperty<JSFunction?>(key.toJS);
    if (fn != null && !completer.isCompleted) completer.complete(fn);
  }

  web.window.addEventListener(key, handler.toJS);
  web.document.head!.append(script);
  try {
    return await completer.future.timeout(const Duration(seconds: 30),
        onTimeout: () =>
            throw NeuTtsException(-1, 'timed out loading WASM engine'));
  } finally {
    script.remove();
  }
}

/// Fetches [url] through the Cache API: first visit downloads (with
/// progress), later visits are served from cache.
///
/// Rigor rules: a response is cached only after its full body has
/// arrived and matches Content-Length (when sent), so a truncated
/// download can never poison the cache; a cached entry whose stored
/// length disagrees with its body is evicted and re-fetched; network
/// failures and 5xx retry the whole file once with backoff (the
/// Cache API keeps no partial state, so there is no byte-range
/// resume on web); a 30 s stall aborts the attempt. [onBytes]
/// reports absolute received/total for this file, resetting to 0
/// when an attempt restarts.
Future<Uint8List> _fetchCached(String url,
    {void Function(int received, int totalLength)? onBytes}) async {
  final cache = await web.window.caches.open('flutter-neutts-v1').toDart;
  final cached = await cache.match(url.toJS).toDart;
  if (cached != null) {
    final buf = await cached.arrayBuffer().toDart;
    final bytes = buf.toDart.asUint8List();
    final declared =
        int.tryParse(cached.headers.get('content-length') ?? '') ?? 0;
    if (bytes.isNotEmpty && (declared == 0 || declared == bytes.length)) {
      onBytes?.call(bytes.length, bytes.length);
      return bytes;
    }
    await cache.delete(url.toJS).toDart; // corrupt entry: re-fetch
  }
  Object? lastError;
  for (var attempt = 0; attempt < 2; attempt++) {
    if (attempt > 0) {
      onBytes?.call(0, 0);
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    try {
      return await _fetchOnce(cache, url, onBytes);
    } catch (e) {
      lastError = e;
      // 4xx will not fix itself; network/CORS/5xx/stall may.
      if (e is NeuTtsException && e.message.startsWith('HTTP 4')) rethrow;
    }
  }
  throw lastError!;
}

Future<Uint8List> _fetchOnce(web.Cache cache, String url,
    void Function(int received, int totalLength)? onBytes) async {
  final web.Response response;
  try {
    response = await web.window.fetch(url.toJS).toDart.timeout(
        const Duration(seconds: 30),
        onTimeout: () =>
            throw NeuTtsException(-1, 'timed out fetching $url'));
  } catch (e) {
    if (e is NeuTtsException) rethrow;
    // Browsers hide the cause: CORS block and network failure both
    // surface as "TypeError: Failed to fetch".
    throw NeuTtsException(
        -1,
        'fetch failed for $url ($e). If the page is cross-origin, '
        'the host must send Access-Control-Allow-Origin — GitHub '
        'Release assets and hf-mirror do not; huggingface.co and '
        'GitHub Pages do. Otherwise check the network and retry.');
  }
  if (!response.ok) {
    throw NeuTtsException(-1, 'HTTP ${response.status} fetching $url');
  }
  // Content-Length counts compressed bytes when the host gzips
  // (GitHub Pages does); the browser hands us decompressed bytes.
  // Content-Encoding is not a CORS-safelisted header and Pages does
  // not expose it, so JS cannot see it — completeness is therefore
  // "received at least Content-Length" (see _requireComplete), and
  // progress fractions clamp at 1.
  final total =
      int.tryParse(response.headers.get('content-length') ?? '') ?? 0;
  final builder = BytesBuilder(copy: false);
  final reader = response.body?.getReader();
  if (reader == null) {
    final buf = await response.arrayBuffer().toDart;
    final bytes = buf.toDart.asUint8List();
    _requireComplete(url, bytes.length, total);
    onBytes?.call(bytes.length, total);
    await _cachePut(cache, url, bytes);
    return bytes;
  }
  var received = 0;
  while (true) {
    final result = await reader
        .callMethod<JSPromise>('read'.toJS)
        .toDart
        .timeout(const Duration(seconds: 30),
            onTimeout: () => throw NeuTtsException(-1,
                'download stalled for $url (30 s without data)')) as JSObject;
    final doneFlag = result.getProperty<JSBoolean>('done'.toJS).toDart;
    if (doneFlag) break;
    final chunk = result.getProperty<JSUint8Array>('value'.toJS).toDart;
    builder.add(chunk);
    received += chunk.length;
    // Gzip hosts: decompressed bytes pass the compressed
    // Content-Length early; report total as unknown from then on
    // instead of pinning progress at a false 100%.
    onBytes?.call(received, received > total ? 0 : total);
  }
  final bytes = builder.takeBytes();
  _requireComplete(url, bytes.length, total);
  await _cachePut(cache, url, bytes);
  return bytes;
}

void _requireComplete(String url, int received, int total) {
  // received > total happens with gzip hosts (decompressed bytes
  // exceed the compressed Content-Length); only a short read is
  // incomplete.
  if (total > 0 && received < total) {
    throw NeuTtsException(-1,
        'incomplete download for $url ($received/$total bytes); not cached');
  }
  if (received == 0) {
    throw NeuTtsException(-1, 'empty download for $url; not cached');
  }
}

Future<void> _cachePut(
    web.Cache cache, String url, Uint8List bytes) async {
  try {
    final headers = web.Headers();
    headers.set('content-length', '${bytes.length}');
    await cache
        .put(
            url.toJS,
            web.Response(bytes.toJS as web.BodyInit,
                web.ResponseInit(headers: headers)))
        .toDart;
  } catch (_) {
    // Cache quota/permission failures must not break synthesis.
  }
}
