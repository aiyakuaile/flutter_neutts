import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
// Hide Size: dart:ui (re-exported by services) clashes with dart:ffi's Size.
import 'package:flutter/services.dart' hide Size;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'bindings.dart';
import 'neutts_common.dart';

/// On-device NeuTTS Mini 1 text-to-speech.
///
/// Model files (backbone/decoder GGUF, voice .mtv) are NOT bundled with the
/// plugin; the app downloads them at runtime and passes file paths here.
/// Audio is mono float32 PCM at [sampleRate] Hz, samples in [-1, 1].
/// One call speaks at most 30 seconds; split longer text at sentences.
class NeuTts {
  NeuTts._(this._bindings, this._model, this._backbonePath, this._decoderPath,
      this._dataDir,
      [this._nThreads = 0]);

  static const int sampleRate = 24000;

  /// Web only: multi-threaded WASM in use. Always false on native.
  bool get threaded => false;

  final NeuttsBindings _bindings;

  /// Model owned by the calling isolate (sync API). Null when opened
  /// via [openAsync], where the model lives in the worker isolate.
  Pointer<Void> _model;
  final String _backbonePath;
  final String _decoderPath;
  final String? _dataDir;
  final Map<String, Pointer<Void>> _voices = {};
  final Map<String, ({String path, String transcript, String language})> _voiceInfo = {};
  bool _closed = false;
  final int _nThreads;
  _Worker? _worker;

  static DynamicLibrary _loadLibrary() {
    if (Platform.isAndroid || Platform.isLinux) {
      return DynamicLibrary.open('libneutts.so');
    }
    if (Platform.isWindows) {
      return DynamicLibrary.open('neutts.dll');
    }
    // iOS/macOS: NeuTTS.xcframework is linked into the app.
    return DynamicLibrary.process();
  }

  /// Native library version string, e.g. "2.1.0".
  static String get version =>
      NeuttsBindings(_loadLibrary()).version().toDartString();

  /// Opens a model. [dataDir] is the text front-end data directory shipped
  /// in the prebuilt package; when null, the native library looks beside
  /// the backbone file. See [bundledDataDir] for the bundled location.
  /// Telemetry is always disabled.
  static NeuTts open({
    required String backbonePath,
    required String decoderPath,
    String? dataDir,
    int nThreads = 0,
  }) {
    final bindings = NeuttsBindings(_loadLibrary());
    final options = calloc<NeuttsOptions>();
    final backbone = backbonePath.toNativeUtf8();
    final decoder = decoderPath.toNativeUtf8();
    final data = dataDir?.toNativeUtf8();
    final outModel = calloc<Pointer<Void>>();
    try {
      options.ref = bindings.optionsDefault();
      options.ref.telemetry = 0;
      if (nThreads > 0) options.ref.nThreads = nThreads;
      options.ref.dataDir = data ?? nullptr;
      final status = bindings.modelOpen(backbone, decoder, options, outModel);
      if (status != 0) {
        throw NeuTtsException(status, bindings.lastError().toDartString());
      }
      return NeuTts._(
          bindings, outModel.value, backbonePath, decoderPath, dataDir, nThreads);
    } finally {
      calloc.free(options);
      calloc.free(backbone);
      calloc.free(decoder);
      if (data != null) calloc.free(data);
      calloc.free(outModel);
    }
  }

  /// Opens a model on a dedicated worker isolate that owns the model
  /// and every voice handle; synthesis, streaming, cloning and voice
  /// opening then run off the calling (UI) isolate and never block it.
  /// Use the async APIs ([synthesizeAsync], [synthesizeStreamByVoice],
  /// [synthesizeWithWordsAsync], [createVoiceAsync], [voiceOpenAsync])
  /// with an instance opened this way; the synchronous APIs require
  /// [open] and throw here.
  static Future<NeuTts> openAsync({
    required String backbonePath,
    required String decoderPath,
    String? dataDir,
    int nThreads = 0,
  }) async {
    final tts = NeuTts._(NeuttsBindings(_loadLibrary()), nullptr, backbonePath,
        decoderPath, dataDir, nThreads);
    await tts._ensureWorker();
    return tts;
  }

  Future<_Worker> _ensureWorker() async {
    _checkOpen();
    final existing = _worker;
    if (existing != null) return existing;
    final worker = await _Worker.spawn(
      backbonePath: _backbonePath,
      decoderPath: _decoderPath,
      dataDir: _dataDir,
      nThreads: _nThreads,
      voices: {
        for (final e in _voiceInfo.entries)
          e.key: (path: e.value.path, transcript: e.value.transcript, language: e.value.language),
      },
    );
    return _worker = worker;
  }

  void _killWorker() {
    _worker?.kill();
    _worker = null;
  }

  /// Resolves the `neutts-data` directory bundled with the prebuilt package.
  ///
  /// Desktop/Apple: a folder beside the executable (or inside the NeuTTS
  /// framework on Apple platforms). Android: extracted from app assets into
  /// the application support directory on first use.
  static Future<String> bundledDataDir() async {
    if (Platform.isAndroid) {
      final support = await getApplicationSupportDirectory();
      final dir = Directory(p.join(support.path, 'neutts-data'));
      final marker = File(p.join(dir.path, '.extracted'));
      if (!marker.existsSync()) {
        final manifest =
            await rootBundle.loadString('neutts-data-manifest.txt');
        for (final raw in manifest.split('\n')) {
          // Manifests generated on Windows may carry backslashes.
          final rel = raw.trim().replaceAll('\\', '/');
          if (rel.isEmpty) continue;
          final bytes =
              await rootBundle.load(p.posix.join('neutts-data', rel));
          final file = File(p.joinAll([dir.path, ...p.posix.split(rel)]));
          await file.parent.create(recursive: true);
          await file.writeAsBytes(bytes.buffer.asUint8List(), flush: true);
        }
        await marker.writeAsString('ok');
      }
      return dir.path;
    }
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidates = <String>[
      '$exeDir/neutts-data',
      '$exeDir/../Frameworks/NeuTTS.framework/Resources/neutts-data',
      '$exeDir/Frameworks/NeuTTS.framework/Resources/neutts-data',
      '$exeDir/../Resources/neutts-data',
    ];
    for (final c in candidates) {
      if (Directory(c).existsSync()) return c;
    }
    throw NeuTtsException(
        -1, 'bundled neutts-data not found; tried: ${candidates.join(', ')}');
  }

  /// Web only: opens a model from URLs/bytes via the WASM build.
  /// Throws [UnsupportedError] on native platforms; use [open] there.
  static Future<NeuTts> openWeb({
    String? backboneUrl,
    Uint8List? backboneBytes,
    String? decoderUrl,
    Uint8List? decoderBytes,
    String? wasmBaseUrl,
    NeuTtsDownloadProgress? onProgress,
  }) =>
      throw UnsupportedError('NeuTts.openWeb is only available on web');

  /// Web only: opens a voice from a URL or bytes. Throws on native.
  Future<void> voiceOpenWeb({
    required String name,
    String? voiceUrl,
    Uint8List? voiceBytes,
    required String transcript,
    required String language,
    NeuTtsDownloadProgress? onProgress,
  }) =>
      throw UnsupportedError('voiceOpenWeb is only available on web');

  /// Web only: pre-downloads [url] into the browser Cache API.
  /// Throws on native platforms.
  static Future<void> cacheWebFile(String url,
          {NeuTtsDownloadProgress? onProgress}) =>
      throw UnsupportedError('NeuTts.cacheWebFile is only available on web');

  /// Whole-utterance synthesis on the worker isolate; the calling
  /// isolate stays free. The voice must be registered with
  /// [voiceOpenAsync] (or [voiceOpen]).
  Future<Float32List> synthesizeAsync(String text,
      {required String voice, required String language, int seed = 0}) async {
    final info = _voiceInfo[voice];
    if (info == null) throw NeuTtsException(-1, 'voice "$voice" is not open');
    final worker = await _ensureWorker();
    final result = await worker.request('synthesize', {
      'voice': voice, 'path': info.path, 'transcript': info.transcript,
      'voiceLanguage': info.language, 'text': text, 'language': language,
      'seed': seed, 'withWords': false,
    });
    return result as Float32List;
  }

  /// Streaming synthesis using an already-open voice (see [voiceOpen]).
  Stream<Float32List> synthesizeStreamByVoice(String text,
      {required String voice, required String language, int seed = 0}) {
    final info = _voiceInfo[voice];
    if (info == null) {
      throw NeuTtsException(-1, 'voice "$voice" is not open');
    }
    return synthesizeStream(text,
        voicePath: info.path,
        voiceTranscript: info.transcript,
        language: language,
        seed: seed);
  }

  bool supportsLanguage(String language) {
    _checkOpen();
    _requireMainModel('supportsLanguage');
    final lang = language.toNativeUtf8();
    try {
      return _bindings.supportsLanguage(_model, lang) != 0;
    } finally {
      calloc.free(lang);
    }
  }

  /// Like [supportsLanguage], answered by the worker isolate.
  Future<bool> supportsLanguageAsync(String language) async {
    final worker = await _ensureWorker();
    return await worker.request('supports', {'language': language}) as bool;
  }

  void _requireMainModel(String api) {
    if (_model == nullptr) {
      throw NeuTtsException(-1,
          '$api needs a model opened with NeuTts.open; this instance was '
          'opened with openAsync — use the async APIs');
    }
  }

  /// Opens a voice on the worker isolate and registers it under [name]
  /// for the async synthesis APIs. Never blocks the calling isolate.
  Future<void> voiceOpenAsync({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) async {
    _checkOpen();
    _voiceInfo[name] =
        (path: voicePath, transcript: transcript, language: language);
    final worker = await _ensureWorker();
    await worker.request('voiceOpen', {
      'voice': name, 'path': voicePath, 'transcript': transcript,
      'language': language,
    });
  }

  /// Opens a built-in or cloned voice (.mtv) and registers it under [name].
  /// Blocking; prefer [voiceOpenAsync] on a UI isolate.
  void voiceOpen({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) {
    _checkOpen();
    _requireMainModel('voiceOpen');
    final path = voicePath.toNativeUtf8();
    final text = transcript.toNativeUtf8();
    final lang = language.toNativeUtf8();
    final outVoice = calloc<Pointer<Void>>();
    try {
      final status = _bindings.voiceOpen(_model, path, text, lang, outVoice);
      if (status != 0) {
        throw NeuTtsException(status, _bindings.lastError().toDartString());
      }
      final old = _voices[name];
      if (old != null) _bindings.voiceClose(old);
      _voices[name] = outVoice.value;
      _voiceInfo[name] = (path: voicePath, transcript: transcript, language: language);
    } finally {
      calloc.free(path);
      calloc.free(text);
      calloc.free(lang);
      calloc.free(outVoice);
    }
  }

  Pointer<Void> _voice(String name) {
    final v = _voices[name];
    if (v == null) {
      throw NeuTtsException(-1, 'voice "$name" is not open');
    }
    return v;
  }

  /// Synthesizes [text] and returns the whole utterance as float32 PCM.
  /// Blocking; call from a worker isolate for long text, or use
  /// [synthesizeStream] which runs on its own isolate.
  Float32List synthesize(String text,
      {required String voice, required String language, int seed = 0}) {
    _checkOpen();
    _requireMainModel('synthesize');
    final textPtr = text.toNativeUtf8();
    final langPtr = language.toNativeUtf8();
    final outAudio = calloc<Pointer<Void>>();
    try {
      final status = _bindings.synthesize(
          _model, _voice(voice), textPtr, langPtr, seed, outAudio);
      if (status != 0) {
        throw NeuTtsException(status, _bindings.lastError().toDartString());
      }
      final audio = outAudio.value;
      try {
        final nPtr = calloc<Size>();
        try {
          final samples = _bindings.audioSamples(audio, nPtr);
          return Float32List.fromList(samples.asTypedList(nPtr.value));
        } finally {
          calloc.free(nPtr);
        }
      } finally {
        _bindings.audioFree(audio);
      }
    } finally {
      calloc.free(textPtr);
      calloc.free(langPtr);
      calloc.free(outAudio);
    }
  }

  /// Clones a voice from a recording and registers it under [name],
  /// ready for [synthesize]. Writes the voice to [outVoicePath] (.mtv);
  /// reopen it later with [voiceOpen] using the same [transcript] and
  /// [language] — only creating needs the encoder.
  ///
  /// [encoderPath] is `neutts-voice-encoder-q8_0.gguf` (~49 MB, read
  /// for this call only). [samples] is mono float32 PCM in [-1, 1] at
  /// [sampleRate] Hz (8000–192000): one person, little noise, up to
  /// 20 s; 5–8 s sounds most like them. [transcript] is every word
  /// spoken in the recording. Only clone a voice you have the right
  /// to use.
  ///
  /// Returns warning bits (see [VoiceCloneWarning]); the voice is
  /// created either way. Blocking; call from a worker isolate.
  int createVoice({
    required String name,
    required String encoderPath,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    required String outVoicePath,
  }) {
    _checkOpen();
    _requireMainModel('createVoice');
    final encoder = encoderPath.toNativeUtf8();
    final text = transcript.toNativeUtf8();
    final lang = language.toNativeUtf8();
    final out = outVoicePath.toNativeUtf8();
    final samplePtr = calloc<Float>(samples.length);
    final warnings = calloc<Uint32>();
    try {
      samplePtr.asTypedList(samples.length).setAll(0, samples);
      final status = _bindings.voiceCreateEx(_model, encoder, samplePtr,
          samples.length, sampleRate, text, lang, out, warnings);
      if (status != 0) {
        throw NeuTtsException(status, _bindings.lastError().toDartString());
      }
      final result = warnings.value;
      voiceOpen(
          name: name,
          voicePath: outVoicePath,
          transcript: transcript,
          language: language);
      return result;
    } finally {
      calloc.free(encoder);
      calloc.free(text);
      calloc.free(lang);
      calloc.free(out);
      calloc.free(samplePtr);
      calloc.free(warnings);
    }
  }

  /// Web only: clones a voice from a recording. Throws on native;
  /// use [createVoice] there.
  Future<({int warnings, Uint8List voiceBytes})> createVoiceWeb({
    required String name,
    String? encoderUrl,
    Uint8List? encoderBytes,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    NeuTtsDownloadProgress? onProgress,
  }) =>
      throw UnsupportedError('createVoiceWeb is only available on web');

  /// Clones a voice on the worker isolate (see [createVoice] for the
  /// parameters) and registers it under [name] for the async APIs.
  /// Returns warning bits. Never blocks the calling isolate.
  Future<int> createVoiceAsync({
    required String name,
    required String encoderPath,
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
    required String outVoicePath,
  }) async {
    _checkOpen();
    final worker = await _ensureWorker();
    final warnings = await worker.request('clone', {
      'voice': name, 'encoderPath': encoderPath, 'samples': samples,
      'sampleRate': sampleRate, 'transcript': transcript,
      'language': language, 'outVoicePath': outVoicePath,
    }) as int;
    _voiceInfo[name] =
        (path: outVoicePath, transcript: transcript, language: language);
    return warnings;
  }

  List<WordTiming> _wordsOf(Pointer<Void> audio) {
    final count = _bindings.audioWordCount(audio);
    final words = <WordTiming>[];
    final textPtr = calloc<Pointer<Utf8>>();
    final startPtr = calloc<Double>();
    final endPtr = calloc<Double>();
    try {
      for (var i = 0; i < count; i++) {
        final status = _bindings.audioWord(audio, i, textPtr, startPtr, endPtr);
        if (status != 0) {
          throw NeuTtsException(status, _bindings.lastError().toDartString());
        }
        words.add(WordTiming(
            textPtr.value.toDartString(), startPtr.value, endPtr.value));
      }
    } finally {
      calloc.free(textPtr);
      calloc.free(startPtr);
      calloc.free(endPtr);
    }
    return words;
  }

  /// Like [synthesize], plus per-word timings for highlighting.
  /// Blocking; call from a worker isolate for long text.
  SynthesisResult synthesizeWithWords(String text,
      {required String voice, required String language, int seed = 0}) {
    _checkOpen();
    _requireMainModel('synthesizeWithWords');
    final textPtr = text.toNativeUtf8();
    final langPtr = language.toNativeUtf8();
    final outAudio = calloc<Pointer<Void>>();
    try {
      final status = _bindings.synthesize(
          _model, _voice(voice), textPtr, langPtr, seed, outAudio);
      if (status != 0) {
        throw NeuTtsException(status, _bindings.lastError().toDartString());
      }
      final audio = outAudio.value;
      try {
        final nPtr = calloc<Size>();
        try {
          final samples = _bindings.audioSamples(audio, nPtr);
          final pcm = Float32List.fromList(samples.asTypedList(nPtr.value));
          return SynthesisResult(pcm, _wordsOf(audio));
        } finally {
          calloc.free(nPtr);
        }
      } finally {
        _bindings.audioFree(audio);
      }
    } finally {
      calloc.free(textPtr);
      calloc.free(langPtr);
      calloc.free(outAudio);
    }
  }

  /// Whole-utterance synthesis with word timings, on the worker isolate.
  Future<SynthesisResult> synthesizeWithWordsAsync(String text,
      {required String voice, required String language, int seed = 0}) async {
    final info = _voiceInfo[voice];
    if (info == null) throw NeuTtsException(-1, 'voice "$voice" is not open');
    final worker = await _ensureWorker();
    final result = await worker.request('synthesize', {
      'voice': voice, 'path': info.path, 'transcript': info.transcript,
      'voiceLanguage': info.language, 'text': text, 'language': language,
      'seed': seed, 'withWords': true,
    }) as Map;
    return SynthesisResult(
      result['pcm'] as Float32List,
      [
        for (final w in result['words'] as List)
          WordTiming(w[0] as String, (w[1] as num).toDouble(),
              (w[2] as num).toDouble()),
      ],
    );
  }

  /// Streaming synthesis with per-word timings: PCM chunks on the
  /// stream, each word's timing via [onWord] as soon as it is final.
  /// Runs on the worker isolate. Cancelling the subscription stops
  /// synthesis (the worker is restarted; voices reopen on next use).
  Stream<Float32List> synthesizeStreamWithWords(String text,
      {required String voice,
      required String language,
      int seed = 0,
      required void Function(WordTiming) onWord}) {
    _checkOpen();
    final info = _voiceInfo[voice];
    if (info == null) {
      throw NeuTtsException(-1, 'voice "$voice" is not open');
    }
    return _workerStream(text,
        voice: voice, info: info, language: language, seed: seed,
        withWords: true, onWord: onWord);
  }

  /// Streams PCM chunks as they are synthesized, on the worker isolate.
  /// Cancelling the subscription stops synthesis (worker restarts).
  Stream<Float32List> synthesizeStream(String text,
      {required String voicePath,
      required String voiceTranscript,
      required String language,
      int seed = 0}) {
    _checkOpen();
    final name = '__stream_${DateTime.now().microsecondsSinceEpoch}';
    final info = (path: voicePath, transcript: voiceTranscript, language: language);
    _voiceInfo[name] = info;
    return _workerStream(text,
        voice: name, info: info, language: language, seed: seed,
        withWords: false);
  }

  Stream<Float32List> _workerStream(String text,
      {required String voice,
      required ({String path, String transcript, String language}) info,
      required String language,
      required int seed,
      required bool withWords,
      void Function(WordTiming)? onWord}) {
    late StreamController<Float32List> controller;
    var cancelled = false;
    controller = StreamController<Float32List>(
      onListen: () async {
        try {
          final worker = await _ensureWorker();
          if (cancelled) return;
          await worker.stream(
            {
              'voice': voice, 'path': info.path,
              'transcript': info.transcript, 'voiceLanguage': info.language,
              'text': text, 'language': language, 'seed': seed,
              'withWords': withWords,
            },
            onChunk: (chunk) {
              if (!controller.isClosed) controller.add(chunk);
            },
            onWord: onWord,
          );
          if (!controller.isClosed) await controller.close();
        } catch (e) {
          if (!controller.isClosed) {
            controller.addError(e);
            await controller.close();
          }
        }
      },
      onCancel: () {
        // The worker is busy inside the native call and cannot read a
        // cancel message; killing it is the stop. It restarts lazily
        // and reopens voices from the registry on next use.
        cancelled = true;
        _killWorker();
      },
    );
    return controller.stream;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _killWorker();
    for (final v in _voices.values) {
      _bindings.voiceClose(v);
    }
    _voices.clear();
    if (_model != nullptr) {
      _bindings.modelClose(_model);
      _model = nullptr;
    }
  }

  void _checkOpen() {
    if (_closed) throw NeuTtsException(-1, 'NeuTts instance is closed');
  }
}


/// Long-lived worker isolate owning the model and all voice handles.
/// Every native pointer is created, used and freed inside this isolate;
/// only plain data (paths, text, PCM, timings) crosses the port, so
/// there is no cross-isolate handle ownership to get wrong.
class _Worker {
  _Worker._(this._isolate, this._send, this._replies);

  final Isolate _isolate;
  final SendPort _send;
  final ReceivePort _replies;
  int _nextId = 1;
  final Map<int, Completer<Object?>> _pending = {};
  final Map<int, void Function(Float32List)> _chunkSinks = {};
  final Map<int, void Function(WordTiming)?> _wordSinks = {};
  bool _dead = false;

  static Future<_Worker> spawn({
    required String backbonePath,
    required String decoderPath,
    required String? dataDir,
    required int nThreads,
    required Map<String, ({String path, String transcript, String language})>
        voices,
  }) async {
    final replies = ReceivePort();
    final isolate = await Isolate.spawn(
      _workerEntry,
      <Object?>[
        replies.sendPort, backbonePath, decoderPath, dataDir, nThreads,
        {
          for (final e in voices.entries)
            e.key: [e.value.path, e.value.transcript, e.value.language],
        },
      ],
      debugName: 'flutter_neutts worker',
    );
    final ready = Completer<SendPort>();
    late _Worker worker;
    replies.listen((message) {
      if (message is SendPort) {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is List && message.length >= 2 && message[1] == 'fatal') {
        if (!ready.isCompleted) {
          ready.completeError(
              NeuTtsException(message[2] as int, message[3] as String));
        }
        return;
      }
      worker._onMessage(message);
    });
    final send = await ready.future;
    worker = _Worker._(isolate, send, replies);
    return worker;
  }

  void _onMessage(Object? message) {
    if (message is! List || message.length < 2) return;
    final id = message[0] as int;
    switch (message[1]) {
      case 'ok':
        _pending.remove(id)?.complete(message[2]);
      case 'error':
        _pending.remove(id)?.completeError(
            NeuTtsException(message[2] as int, message[3] as String));
      case 'chunk':
        _chunkSinks[id]?.call(message[2] as Float32List);
      case 'word':
        _wordSinks[id]?.call(WordTiming(message[2] as String,
            (message[3] as num).toDouble(), (message[4] as num).toDouble()));
    }
  }

  Future<Object?> request(String op, Map<String, Object?> args) {
    if (_dead) {
      return Future.error(NeuTtsException(-1, 'worker isolate stopped'));
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _send.send([id, op, args]);
    return completer.future;
  }

  Future<void> stream(Map<String, Object?> args,
      {required void Function(Float32List) onChunk,
      void Function(WordTiming)? onWord}) async {
    if (_dead) throw NeuTtsException(-1, 'worker isolate stopped');
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _chunkSinks[id] = onChunk;
    _wordSinks[id] = onWord;
    _send.send([id, 'stream', args]);
    try {
      await completer.future;
    } finally {
      _chunkSinks.remove(id);
      _wordSinks.remove(id);
    }
  }

  void kill() {
    if (_dead) return;
    _dead = true;
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(NeuTtsException(-1, 'synthesis stopped'));
      }
    }
    _pending.clear();
    _isolate.kill(priority: Isolate.immediate);
    _replies.close();
  }
}

void _workerEntry(List<Object?> init) {
  final reply = init[0] as SendPort;
  final inbox = ReceivePort();
  NeuTts tts;
  try {
    tts = NeuTts.open(
      backbonePath: init[1] as String,
      decoderPath: init[2] as String,
      dataDir: init[3] as String?,
      nThreads: init[4] as int,
    );
  } on NeuTtsException catch (e) {
    reply.send([0, 'fatal', e.status, e.message]);
    return;
  } catch (e) {
    reply.send([0, 'fatal', -1, e.toString()]);
    return;
  }
  // Voice registry: name -> (path, transcript, language). Handles are
  // opened lazily inside this isolate and reopened if info changes.
  final registry = <String, List<String>>{
    for (final e in (init[5] as Map).entries)
      e.key as String: (e.value as List).cast<String>(),
  };

  void ensureVoice(String name, String path, String transcript, String lang) {
    final known = registry[name];
    if (known != null &&
        known[0] == path &&
        known[1] == transcript &&
        known[2] == lang &&
        tts._voices.containsKey(name)) {
      return;
    }
    registry[name] = [path, transcript, lang];
    tts.voiceOpen(
        name: name, voicePath: path, transcript: transcript, language: lang);
  }

  reply.send(inbox.sendPort);
  inbox.listen((message) {
    if (message is! List || message.length < 3) return;
    final id = message[0] as int;
    final op = message[1] as String;
    final args = (message[2] as Map).cast<String, Object?>();
    try {
      switch (op) {
        case 'supports':
          reply.send([id, 'ok', tts.supportsLanguage(args['language'] as String)]);
        case 'voiceOpen':
          ensureVoice(args['voice'] as String, args['path'] as String,
              args['transcript'] as String, args['language'] as String);
          reply.send([id, 'ok', null]);
        case 'synthesize':
          ensureVoice(args['voice'] as String, args['path'] as String,
              args['transcript'] as String, args['voiceLanguage'] as String);
          if (args['withWords'] as bool) {
            final r = tts.synthesizeWithWords(args['text'] as String,
                voice: args['voice'] as String,
                language: args['language'] as String,
                seed: args['seed'] as int);
            reply.send([
              id, 'ok',
              {
                'pcm': r.pcm,
                'words': [
                  for (final w in r.words) [w.text, w.start, w.end],
                ],
              },
            ]);
          } else {
            reply.send([
              id, 'ok',
              tts.synthesize(args['text'] as String,
                  voice: args['voice'] as String,
                  language: args['language'] as String,
                  seed: args['seed'] as int),
            ]);
          }
        case 'clone':
          final warnings = tts.createVoice(
            name: args['voice'] as String,
            encoderPath: args['encoderPath'] as String,
            samples: args['samples'] as Float32List,
            sampleRate: args['sampleRate'] as int,
            transcript: args['transcript'] as String,
            language: args['language'] as String,
            outVoicePath: args['outVoicePath'] as String,
          );
          registry[args['voice'] as String] = [
            args['outVoicePath'] as String,
            args['transcript'] as String,
            args['language'] as String,
          ];
          reply.send([id, 'ok', warnings]);
        case 'stream':
          ensureVoice(args['voice'] as String, args['path'] as String,
              args['transcript'] as String, args['voiceLanguage'] as String);
          final bindings = tts._bindings;
          final textPtr = (args['text'] as String).toNativeUtf8();
          final langPtr = (args['language'] as String).toNativeUtf8();
          final callable =
              NativeCallable<NeuttsAudioCallbackNative>.isolateLocal(
            (Pointer<Float> samples, int n, Pointer<Void> user) {
              reply.send([id, 'chunk', Float32List.fromList(samples.asTypedList(n))]);
              return 1;
            },
            exceptionalReturn: 0,
          );
          final wordCallable = (args['withWords'] as bool)
              ? NativeCallable<NeuttsWordCallbackNative>.isolateLocal(
                  (int index, Pointer<Utf8> text, double start, double end,
                      Pointer<Void> user) {
                    reply.send([id, 'word', text.toDartString(), start, end]);
                  },
                )
              : null;
          try {
            final status = wordCallable != null
                ? bindings.synthesizeStreamWords(
                    tts._model, tts._voice(args['voice'] as String), textPtr,
                    langPtr, args['seed'] as int, callable.nativeFunction,
                    wordCallable.nativeFunction, nullptr, nullptr)
                : bindings.synthesizeStream(
                    tts._model, tts._voice(args['voice'] as String), textPtr,
                    langPtr, args['seed'] as int, callable.nativeFunction,
                    nullptr, nullptr);
            if (status != 0) {
              reply.send(
                  [id, 'error', status, bindings.lastError().toDartString()]);
            } else {
              reply.send([id, 'ok', null]);
            }
          } finally {
            callable.close();
            wordCallable?.close();
            calloc.free(textPtr);
            calloc.free(langPtr);
          }
        default:
          reply.send([id, 'error', -1, 'unknown worker op $op']);
      }
    } on NeuTtsException catch (e) {
      reply.send([id, 'error', e.status, e.message]);
    } catch (e) {
      reply.send([id, 'error', -1, e.toString()]);
    }
  });
}
