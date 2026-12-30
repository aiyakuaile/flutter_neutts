// Web implementation: NeuTTS Mini 1 compiled to WebAssembly.
//
// The WASM engine (neutts-web.mjs/.wasm, plus a -mt multi-threaded pair)
// is published as individual assets on this repo's GitHub Releases and
// mirrored to GitHub Pages (Release assets send no CORS headers, so
// browsers cannot fetch them cross-origin; Pages sends
// Access-Control-Allow-Origin: *). Model files come from caller-supplied
// URLs or bytes
// and are cached in the browser Cache API so the ~80 MB download happens
// once. The text front-end data (neutts-data, incl. Chinese) is embedded
// in the WASM module at /data, so no separate data download is needed.
//
// Multi-threaded build requires cross-origin isolation (COOP/COEP
// response headers); without it the single-threaded build is used and
// synthesis is slower. See README "Web".
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'neutts_common.dart';

@JS('crossOriginIsolated')
external bool get _crossOriginIsolated;

class NeuTts {
  NeuTts._(this._module, this.threaded);

  static const int sampleRate = 24000;

  /// Release whose assets carry the WASM engine. The web assets first
  /// ship in v0.2.0; pass `wasmBaseUrl` to self-host them instead.
  static const String webAssetVersion = '0.2.0';
  static const String _defaultWasmBase =
      'https://aiyakuaile.github.io/flutter_neutts/v$webAssetVersion/';

  final JSObject _module;

  /// True when the multi-threaded WASM build is in use (needs COOP/COEP).
  final bool threaded;

  final Map<String, int> _voices = {};
  bool _closed = false;
  int _nextId = 1;
  final Map<int, Completer<int>> _pending = {};
  final Map<int, void Function(Float32List)> _audioSinks = {};
  final Map<int, void Function(WordTiming)> _wordSinks = {};
  final Map<int, Completer<({int status, int warnings})>> _clonePending = {};

  /// True when the loaded WASM engine supports voice cloning and word
  /// timings (engines before v0.3.0 do not; self-host a newer engine
  /// via `wasmBaseUrl` or wait for the next release).
  bool get supportsCloneAndWords =>
      _module.hasProperty('_nw_clone'.toJS).toDart &&
      _module.hasProperty('_nw_speak_words'.toJS).toDart;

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
  String versionOf() {
    final ptr = _module.callMethod<JSNumber>('_nw_version'.toJS).toDartInt;
    return _utf8ToString(ptr);
  }

  static Future<String> bundledDataDir() async => '/data';

  static NeuTts open({
    required String backbonePath,
    required String decoderPath,
    String? dataDir,
    int nThreads = 0,
  }) =>
      throw UnsupportedError(
          'NeuTts.open (file paths) is not available on web; use openWeb');

  /// Opens a model on web. Backbone/decoder come from URLs (downloaded
  /// once, then served from the Cache API) or raw bytes. [wasmBaseUrl]
  /// points at a folder containing neutts-web.mjs/.wasm and
  /// neutts-web-mt.mjs/.wasm; defaults to this repo's GitHub Pages
  /// mirror of the Release assets (CORS-enabled).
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
    final threaded = _crossOriginIsolated;
    final stem = threaded ? 'neutts-web-mt' : 'neutts-web';

    // Fetch engine + model in parallel, reporting combined progress.
    var done = 0;
    var total = 0;
    final countedTotals = <String>{};
    void report(String label) => onProgress?.call(
        total == 0 ? 0 : (done / total).clamp(0.0, 1.0), label);
    Future<Uint8List> fetch(String url, String label) =>
        _fetchCached(url, onBytes: (received, length) {
          // Each file's Content-Length counts once toward the combined
          // total; done accumulates across all parallel fetches.
          if (length > 0 && countedTotals.add(url)) total += length;
          done += received;
          report(label);
        });

    final results = await Future.wait([
      fetch('$base$stem.mjs', 'engine'),
      fetch('$base$stem.wasm', 'engine'),
      backboneBytes != null
          ? Future.value(backboneBytes)
          : fetch(backboneUrl!, 'backbone'),
      decoderBytes != null
          ? Future.value(decoderBytes)
          : fetch(decoderUrl!, 'decoder'),
    ]);
    final mjsBytes = results[0];
    final wasmBytes = results[1];

    final module = await _loadModule(mjsBytes, wasmBytes, threaded);
    final tts = NeuTts._(module, threaded);
    tts._installCallbacks();
    tts._writeFile('/model/backbone.gguf', results[2]);
    tts._writeFile('/model/decoder.gguf', results[3]);
    final id = tts._nextId++;
    final opened = Completer<int>();
    tts._pending[id] = opened;
    module.callMethod<JSAny?>(
        '_nw_open'.toJS,
        id.toJS,
        tts._newUtf8('/model/backbone.gguf').toJS,
        tts._newUtf8('/model/decoder.gguf').toJS);
    final status = await opened.future;
    if (status != 0) {
      throw NeuTtsException(status, tts._lastError());
    }
    return tts;
  }

  bool supportsLanguage(String language) {
    _checkOpen();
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

  void voiceOpen({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) =>
      throw UnsupportedError(
          'voiceOpen (file path) is not available on web; use voiceOpenWeb');

  /// Opens a voice from a URL (cached) or raw .mtv bytes.
  Future<void> voiceOpenWeb({
    required String name,
    String? voiceUrl,
    Uint8List? voiceBytes,
    required String transcript,
    required String language,
  }) async {
    _checkOpen();
    if ((voiceUrl == null) == (voiceBytes == null)) {
      throw ArgumentError('pass exactly one of voiceUrl/voiceBytes');
    }
    final bytes = voiceBytes ?? await _fetchCached(voiceUrl!);
    final path = '/voices/$name.mtv';
    _writeFile(path, bytes);
    final id = _nextId++;
    final done = Completer<int>();
    _pending[id] = done;
    _module.callMethod<JSAny?>('_nw_voice'.toJS, id.toJS, _newUtf8(path).toJS,
        _newUtf8(transcript).toJS, _newUtf8(language).toJS);
    final handle = await done.future;
    if (handle < 0) {
      throw NeuTtsException(-handle, _lastError());
    }
    final old = _voices[name];
    if (old != null) {
      _module.callMethod<JSAny?>('_nw_voice_close'.toJS, old.toJS);
    }
    _voices[name] = handle;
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
      {required String voice, required String language, int seed = 0}) {
    _checkOpen();
    final handle = _voices[voice];
    if (handle == null) {
      throw NeuTtsException(-1, 'voice "$voice" is not open');
    }
    final controller = StreamController<Float32List>();
    final id = _nextId++;
    _audioSinks[id] = controller.add;
    final done = Completer<int>();
    _pending[id] = done;
    _module.callMethodVarArgs<JSAny?>('_nw_speak'.toJS, [
      id.toJS,
      handle.toJS,
      _newUtf8(text).toJS,
      _newUtf8(language).toJS,
      seed.toJS,
    ]);
    done.future.then((status) {
      _audioSinks.remove(id);
      if (status != 0 && !controller.isClosed) {
        controller.addError(NeuTtsException(status, _lastError()));
      }
      controller.close();
    });
    controller.onCancel = () {
      _module.callMethod<JSAny?>('_nw_stop'.toJS, id.toJS);
      _audioSinks.remove(id);
    };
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

  /// Clones a voice from a recording and registers it under [name].
  /// The encoder (~49 MB) comes from a URL (cached) or bytes; [samples]
  /// is mono float32 PCM in [-1, 1] at [sampleRate] Hz, 5–8 s of one
  /// person works best, [transcript] is every word spoken. Only clone
  /// a voice you have the right to use.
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
    var receivedTotal = 0;
    final bytes = encoderBytes ??
        await _fetchCached(encoderUrl!, onBytes: (received, total) {
          receivedTotal += received;
          onProgress?.call(
              total == 0 ? 0 : (receivedTotal / total).clamp(0.0, 1.0),
              'encoder');
        });
    _writeFile('/model/encoder.gguf', bytes);
    final outPath = '/voices/$name.mtv';
    final fs = _module.getProperty<JSObject>('FS'.toJS);
    fs.callMethod<JSAny?>('mkdirTree'.toJS, '/voices'.toJS);
    final samplePtr = _module
        .callMethod<JSNumber>('_malloc'.toJS, (samples.length * 4).toJS)
        .toDartInt;
    try {
      final heap = _module.getProperty<JSFloat32Array>('HEAPF32'.toJS);
      heap.callMethod<JSAny?>('set'.toJS, samples.toJS, (samplePtr ~/ 4).toJS);
      final id = _nextId++;
      final done = Completer<({int status, int warnings})>();
      _clonePending[id] = done;
      _module.callMethodVarArgs<JSAny?>('_nw_clone'.toJS, [
        id.toJS,
        _newUtf8('/model/encoder.gguf').toJS,
        samplePtr.toJS,
        samples.length.toJS,
        sampleRate.toJS,
        _newUtf8(transcript).toJS,
        _newUtf8(language).toJS,
        _newUtf8(outPath).toJS,
      ]);
      final result = await done.future;
      if (result.status != 0) {
        throw NeuTtsException(result.status, _lastError());
      }
      final voiceBytes =
          fs.callMethod<JSUint8Array>('readFile'.toJS, outPath.toJS).toDart;
      await voiceOpenWeb(
          name: name,
          voiceBytes: voiceBytes,
          transcript: transcript,
          language: language);
      return (warnings: result.warnings, voiceBytes: voiceBytes);
    } finally {
      _free(samplePtr);
    }
  }

  SynthesisResult synthesizeWithWords(String text,
          {required String voice, required String language, int seed = 0}) =>
      throw UnsupportedError(
          'synthesizeWithWords is async on web; use synthesizeWithWordsAsync');

  /// Whole-utterance synthesis with per-word timings.
  Future<SynthesisResult> synthesizeWithWordsAsync(String text,
      {required String voice, required String language, int seed = 0}) async {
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
    _checkOpen();
    _requireCloneAndWords();
    final handle = _voices[voice];
    if (handle == null) {
      throw NeuTtsException(-1, 'voice "$voice" is not open');
    }
    final controller = StreamController<Float32List>();
    final id = _nextId++;
    _audioSinks[id] = controller.add;
    _wordSinks[id] = onWord;
    final done = Completer<int>();
    _pending[id] = done;
    _module.callMethodVarArgs<JSAny?>('_nw_speak_words'.toJS, [
      id.toJS,
      handle.toJS,
      _newUtf8(text).toJS,
      _newUtf8(language).toJS,
      seed.toJS,
    ]);
    done.future.then((status) {
      _audioSinks.remove(id);
      _wordSinks.remove(id);
      if (status != 0 && !controller.isClosed) {
        controller.addError(NeuTtsException(status, _lastError()));
      }
      controller.close();
    });
    controller.onCancel = () {
      _module.callMethod<JSAny?>('_nw_stop'.toJS, id.toJS);
      _audioSinks.remove(id);
      _wordSinks.remove(id);
    };
    return controller.stream;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final handle in _voices.values) {
      _module.callMethod<JSAny?>('_nw_voice_close'.toJS, handle.toJS);
    }
    _voices.clear();
    _module.callMethod<JSAny?>('_nw_close'.toJS);
  }

  void _checkOpen() {
    if (_closed) throw NeuTtsException(-1, 'NeuTts instance is closed');
  }

  // ---- JS/WASM plumbing ----

  void _installCallbacks() {
    _module.setProperty(
        'onDone'.toJS,
        ((JSNumber id, JSNumber status) {
          _pending.remove(id.toDartInt)?.complete(status.toDartInt);
        }).toJS);
    _module.setProperty(
        'onVoice'.toJS,
        ((JSNumber id, JSNumber handleOrNegStatus) {
          _pending.remove(id.toDartInt)?.complete(handleOrNegStatus.toDartInt);
        }).toJS);
    _module.setProperty(
        'onAudio'.toJS,
        ((JSNumber id, JSNumber ptr, JSNumber n) {
          final sink = _audioSinks[id.toDartInt];
          if (sink == null) return;
          final heap = _module.getProperty<JSFloat32Array>('HEAPF32'.toJS);
          final start = ptr.toDartInt ~/ 4;
          final view = heap.callMethod<JSFloat32Array>(
              'subarray'.toJS, start.toJS, (start + n.toDartInt).toJS);
          sink(Float32List.fromList(view.toDart));
          _free(ptr.toDartInt);
        }).toJS);
    _module.setProperty(
        'onWord'.toJS,
        ((JSNumber id, JSNumber index, JSNumber textPtr, JSNumber start,
            JSNumber end) {
          final sink = _wordSinks[id.toDartInt];
          final text = _utf8ToString(textPtr.toDartInt);
          _free(textPtr.toDartInt);
          sink?.call(WordTiming(text, start.toDartDouble, end.toDartDouble));
        }).toJS);
    _module.setProperty(
        'onClone'.toJS,
        ((JSNumber id, JSNumber status, JSNumber warnings) {
          _clonePending.remove(id.toDartInt)?.complete(
              (status: status.toDartInt, warnings: warnings.toDartInt));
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

  /// Loads the Emscripten ES module from bytes (blob URL) and instantiates
  /// it with the fetched .wasm, so engine files also come from Cache API.
  static Future<JSObject> _loadModule(
      Uint8List mjsBytes, Uint8List wasmBytes, bool threaded) async {
    final blob = web.Blob(
        [mjsBytes.toJS].toJS, web.BlobPropertyBag(type: 'text/javascript'));
    final url = web.URL.createObjectURL(blob);
    try {
      final factory = await _importModule(url);
      final options = JSObject();
      options.setProperty('wasmBinary'.toJS, wasmBytes.toJS);
      if (threaded) {
        options.setProperty(
            'poolSize'.toJS, (web.window.navigator.hardwareConcurrency).toJS);
      }
      final promise = factory.callAsFunction(null, options) as JSPromise;
      return (await promise.toDart) as JSObject;
    } finally {
      web.URL.revokeObjectURL(url);
    }
  }

  static Future<JSFunction> _importModule(String url) async {
    // Dynamic import via a module script: avoids eval (CSP-friendly) and
    // works from a blob URL.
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
  static Future<Uint8List> _fetchCached(String url,
      {void Function(int receivedDelta, int totalLength)? onBytes}) async {
    final cache = await web.window.caches.open('flutter-neutts-v1').toDart;
    final cached = await cache.match(url.toJS).toDart;
    if (cached != null) {
      final buf = await cached.arrayBuffer().toDart;
      final bytes = buf.toDart.asUint8List();
      onBytes?.call(bytes.length, bytes.length);
      return bytes;
    }
    final web.Response response;
    try {
      response = await web.window.fetch(url.toJS).toDart;
    } catch (e) {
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
    final total =
        int.tryParse(response.headers.get('content-length') ?? '') ?? 0;
    final builder = BytesBuilder(copy: false);
    final reader = response.body?.getReader();
    if (reader == null) {
      final buf = await response.arrayBuffer().toDart;
      final bytes = buf.toDart.asUint8List();
      onBytes?.call(bytes.length, total);
      await _cachePut(cache, url, bytes);
      return bytes;
    }
    while (true) {
      final result =
          await reader.callMethod<JSPromise>('read'.toJS).toDart as JSObject;
      final doneFlag = result.getProperty<JSBoolean>('done'.toJS).toDart;
      if (doneFlag) break;
      final chunk = result.getProperty<JSUint8Array>('value'.toJS).toDart;
      builder.add(chunk);
      onBytes?.call(chunk.length, total);
    }
    final bytes = builder.takeBytes();
    await _cachePut(cache, url, bytes);
    return bytes;
  }

  static Future<void> _cachePut(
      web.Cache cache, String url, Uint8List bytes) async {
    try {
      await cache
          .put(url.toJS, web.Response(bytes.toJS as web.BodyInit))
          .toDart;
    } catch (_) {
      // Cache quota/permission failures must not break synthesis.
    }
  }
}
