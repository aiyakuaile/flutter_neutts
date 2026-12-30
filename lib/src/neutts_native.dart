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
      this._dataDir);

  static const int sampleRate = 24000;

  /// Web only: multi-threaded WASM in use. Always false on native.
  bool get threaded => false;

  final NeuttsBindings _bindings;
  Pointer<Void> _model;
  final String _backbonePath;
  final String _decoderPath;
  final String? _dataDir;
  final Map<String, Pointer<Void>> _voices = {};
  final Map<String, ({String path, String transcript})> _voiceInfo = {};
  bool _closed = false;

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
          bindings, outModel.value, backbonePath, decoderPath, dataDir);
    } finally {
      calloc.free(options);
      calloc.free(backbone);
      calloc.free(decoder);
      if (data != null) calloc.free(data);
      calloc.free(outModel);
    }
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

  /// Whole-utterance synthesis as a Future. On native this still runs on
  /// the calling isolate (use a worker isolate for long text); on web it
  /// completes when the WASM engine finishes.
  Future<Float32List> synthesizeAsync(String text,
          {required String voice,
          required String language,
          int seed = 0}) async =>
      synthesize(text, voice: voice, language: language, seed: seed);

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
    final lang = language.toNativeUtf8();
    try {
      return _bindings.supportsLanguage(_model, lang) != 0;
    } finally {
      calloc.free(lang);
    }
  }

  /// Opens a built-in or cloned voice (.mtv) and registers it under [name].
  void voiceOpen({
    required String name,
    required String voicePath,
    required String transcript,
    required String language,
  }) {
    _checkOpen();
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
      _voiceInfo[name] = (path: voicePath, transcript: transcript);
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

  /// Cross-platform whole-utterance synthesis with word timings.
  Future<SynthesisResult> synthesizeWithWordsAsync(String text,
          {required String voice,
          required String language,
          int seed = 0}) async =>
      synthesizeWithWords(text, voice: voice, language: language, seed: seed);

  /// Streaming synthesis with per-word timings: PCM chunks on the
  /// stream, each word's timing via [onWord] as soon as it is final
  /// (usually before that word's audio ends). Runs on a worker isolate
  /// with its own model instance.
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
    final port = ReceivePort();
    final args = _StreamArgs(
      backbonePath: _backbonePath,
      decoderPath: _decoderPath,
      dataDir: _dataDir,
      voicePath: info.path,
      voiceTranscript: info.transcript,
      text: text,
      language: language,
      seed: seed,
      sendPort: port.sendPort,
      withWords: true,
    );
    Isolate.spawn(_streamEntry, args).then((isolate) {
      _streamIsolate = isolate;
    });
    return _bridge(port, onWord: onWord);
  }

  /// Streams PCM chunks as they are synthesized. Runs on a worker isolate
  /// with its own model instance.
  Stream<Float32List> synthesizeStream(String text,
      {required String voicePath,
      required String voiceTranscript,
      required String language,
      int seed = 0}) {
    _checkOpen();
    final port = ReceivePort();
    final args = _StreamArgs(
      backbonePath: _backbonePath,
      decoderPath: _decoderPath,
      dataDir: _dataDir,
      voicePath: voicePath,
      voiceTranscript: voiceTranscript,
      text: text,
      language: language,
      seed: seed,
      sendPort: port.sendPort,
    );
    Isolate.spawn(_streamEntry, args).then((isolate) {
      _streamIsolate = isolate;
    });
    // Simple bridge: forward port messages into a StreamController.
    return _bridge(port);
  }

  Isolate? _streamIsolate;

  Stream<Float32List> _bridge(ReceivePort port,
      {void Function(WordTiming)? onWord}) async* {
    await for (final message in port) {
      if (message is Float32List) {
        yield message;
      } else if (message is List && message.first == 'word') {
        onWord?.call(WordTiming(message[1] as String,
            (message[2] as num).toDouble(), (message[3] as num).toDouble()));
      } else if (message is List && message.first == 'error') {
        throw NeuTtsException(message[1] as int, message[2] as String);
      } else if (message == 'done') {
        break;
      }
    }
    port.close();
    _streamIsolate?.kill(priority: Isolate.immediate);
    _streamIsolate = null;
  }

  void close() {
    if (_closed) return;
    _closed = true;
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

class _StreamArgs {
  const _StreamArgs({
    required this.backbonePath,
    required this.decoderPath,
    required this.dataDir,
    required this.voicePath,
    required this.voiceTranscript,
    required this.text,
    required this.language,
    required this.seed,
    required this.sendPort,
    this.withWords = false,
  });
  final String backbonePath;
  final String decoderPath;
  final String? dataDir;
  final String voicePath;
  final String voiceTranscript;
  final String text;
  final String language;
  final int seed;
  final SendPort sendPort;
  final bool withWords;
}

void _streamEntry(_StreamArgs args) {
  final send = args.sendPort;
  NeuTts? tts;
  try {
    tts = NeuTts.open(
      backbonePath: args.backbonePath,
      decoderPath: args.decoderPath,
      dataDir: args.dataDir,
    );
    tts.voiceOpen(
      name: 'stream',
      voicePath: args.voicePath,
      transcript: args.voiceTranscript,
      language: args.language,
    );
    final bindings = tts._bindings;
    final textPtr = args.text.toNativeUtf8();
    final langPtr = args.language.toNativeUtf8();
    final callable = NativeCallable<NeuttsAudioCallbackNative>.isolateLocal(
      (Pointer<Float> samples, int n, Pointer<Void> user) {
        send.send(Float32List.fromList(samples.asTypedList(n)));
        return 1;
      },
      exceptionalReturn: 0,
    );
    final wordCallable = args.withWords
        ? NativeCallable<NeuttsWordCallbackNative>.isolateLocal(
            (int index, Pointer<Utf8> text, double start, double end,
                Pointer<Void> user) {
              send.send(['word', text.toDartString(), start, end]);
            },
          )
        : null;
    try {
      final status = wordCallable != null
          ? bindings.synthesizeStreamWords(
              tts._model,
              tts._voice('stream'),
              textPtr,
              langPtr,
              args.seed,
              callable.nativeFunction,
              wordCallable.nativeFunction,
              nullptr,
              nullptr,
            )
          : bindings.synthesizeStream(
              tts._model,
              tts._voice('stream'),
              textPtr,
              langPtr,
              args.seed,
              callable.nativeFunction,
              nullptr,
              nullptr,
            );
      if (status != 0) {
        send.send(['error', status, bindings.lastError().toDartString()]);
        return;
      }
    } finally {
      callable.close();
      wordCallable?.close();
      calloc.free(textPtr);
      calloc.free(langPtr);
    }
    send.send('done');
  } on NeuTtsException catch (e) {
    send.send(['error', e.status, e.message]);
  } catch (e) {
    send.send(['error', -1, e.toString()]);
  } finally {
    tts?.close();
  }
}
