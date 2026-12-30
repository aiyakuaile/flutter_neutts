// Full-featured example for flutter_neutts.
//
// Two pages sharing one download state: the home page is the demo
// (voice/text/synthesize/clone/status) and the Downloads page lists
// every file (model, voices, cloning encoder, web engine) with its
// own description, size, progress and download/retry button. Clone
// the repo, run `flutter run` in example/, download the model on the
// Downloads page (about 80 MB, resumable, SHA256-verified), then
// synthesize on the home page.
import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use -- material_ui split not in older Flutter
import 'package:flutter/material.dart';
import 'package:flutter_neutts/flutter_neutts.dart';
import 'package:record/record.dart';

import 'model_defs.dart';
import 'platform_files.dart';

void main() => runApp(const MaterialApp(
      home: HomePage(),
      debugShowCheckedModeBanner: false,
    ));

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _player = AudioPlayer();
  final _textController = TextEditingController(text: '你好，我是 V仔，今天想看点什么？');

  final _files = ExampleFiles();
  final Set<String> _openVoices = {};
  bool _modelReady = false;
  bool _downloadingAll = false;
  int _tab = 0; // 0 = demo home, 1 = downloads

  // Per-file download state, keyed by localName (web engine: 'engine').
  // This map is the single source of truth shared by both pages: the
  // demo page only reads it (guidance banners), the Downloads page
  // renders and drives it, so progress is never duplicated or lost
  // when switching pages.
  final Map<String, _FileDl> _fileDl = {};
  _FileDl _dl(String key) => _fileDl.putIfAbsent(key, _FileDl.new);

  // In-flight row downloads, so "download all", a row button and
  // synthesis needing the same file join one transfer.
  final Map<String, Future<bool>> _dlFutures = {};
  Future<NeuTts>? _openWebFuture;
  Future<void> _checkChain = Future.value();

  NeuTts? _tts;
  String _libVersion = '(not loaded)';
  String _langSupport = '';

  VoiceDef _voice = voiceDefs.first;
  String _language = 'zh';

  bool _busy = false;
  String _status = 'idle';
  String _metrics = '';
  StreamSubscription<Float32List>? _streamSub;

  // Voice cloning.
  final _recorder = AudioRecorder();
  final _cloneTextController =
      TextEditingController(text: '今天天气不错，我们一起去看场电影吧。');
  bool _recording = false;
  int _recordSeconds = 0;
  Timer? _recordTimer;
  final BytesBuilder _recordPcm = BytesBuilder();
  StreamSubscription<Uint8List>? _recordSub;
  Float32List? _recordedSamples;
  static const int _recordSampleRate = 16000;
  bool _clonedReady = false;
  String _cloneStatus = 'not cloned yet';

  // Word-timing highlight.
  List<WordTiming> _words = const [];
  int _highlightWord = -1;
  Timer? _highlightTimer;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _streamSub?.cancel();
    _recordSub?.cancel();
    _recordTimer?.cancel();
    _highlightTimer?.cancel();
    _recorder.dispose();
    _player.dispose();
    _textController.dispose();
    _cloneTextController.dispose();
    _tts?.close();
    super.dispose();
  }

  Future<void> _init() async {
    try {
      await _files.init();
    } catch (e) {
      _status = 'init failed: $e';
    }
    await _checkModel(verifyAll: true);
    if (!kIsWeb) {
      try {
        _libVersion = NeuTts.version;
      } catch (e) {
        _libVersion = 'error: $e';
      }
    }
    if (mounted) setState(() {});
  }

  /// Refreshes row states from disk (native). Serialized so overlapping
  /// calls cannot race, and it never overwrites a downloading/failed
  /// row: a failure (with its error and retry button) stays visible
  /// until the user retries or the file verifies. Only missing rows
  /// are re-hashed unless [verifyAll] (startup), so finishing one
  /// download does not re-hash 80 MB or disturb other rows.
  Future<void> _checkModel({bool verifyAll = false}) {
    _checkChain = _checkChain.catchError((_) {}).then((_) async {
      if (kIsWeb) {
        _status = _modelReady
            ? 'model ready (browser cache)'
            : 'model not downloaded — see Downloads page';
      } else {
        for (final f in [..._files.allFiles, encoderFile]) {
          final d = _dl(f.localName);
          if (d.status == _DlStatus.downloading ||
              d.status == _DlStatus.failed) {
            continue;
          }
          if (d.status == _DlStatus.done && !verifyAll) continue;
          final ok = await _files.checkFile(f);
          d.status = ok ? _DlStatus.done : _DlStatus.missing;
          d.progress = ok ? 1 : 0;
          d.note = null;
          if (ok) d.error = null;
        }
        _modelReady =
            modelFiles.every((f) => _dl(f.localName).status == _DlStatus.done);
        _status = _modelReady
            ? 'model ready'
            : 'model not downloaded — see Downloads page';
      }
      if (mounted) setState(() {});
    });
    return _checkChain;
  }

  /// Feeds one file's progress into its row. Display progress is a
  /// high-water mark while downloading: a source switch or a
  /// restart-from-zero never moves the bar backwards (the note says
  /// what is happening instead), and UI updates are throttled so a
  /// chunk-per-setState rebuild cannot make the page jitter.
  void _report(String key, DlProgress p) {
    final d = _dl(key);
    final fraction = p.fraction.clamp(0.0, 1.0);
    final noteChanged = p.note != null && p.note != d.note;
    if (p.note != null) d.note = p.note;
    final advanced = fraction > d.progress;
    if (advanced) d.progress = fraction;
    final now = DateTime.now().millisecondsSinceEpoch;
    final due = now - d.lastUiMs >= 120;
    if ((advanced && (due || fraction >= 1)) || noteChanged) {
      d.lastUiMs = now;
      if (mounted) setState(() {});
    }
  }

  /// Downloads a single file with its own row progress. Returns true
  /// when the file is verified in place. Concurrent calls for the
  /// same row join the in-flight transfer instead of starting another.
  Future<bool> _downloadOne(RemoteFile f, {String? stateKey}) {
    final key = stateKey ?? f.localName;
    final inFlight = _dlFutures[key];
    if (inFlight != null) return inFlight;
    final d = _dl(key);
    if (d.status == _DlStatus.done) return Future.value(true);
    final future = () async {
      setState(() {
        d.status = _DlStatus.downloading;
        d.error = null;
        // Keep d.progress: a retry resumes from the ".part" prefix,
        // and the bar holds its high-water mark until real progress
        // passes it.
        d.note = '准备下载…';
      });
      try {
        if (kIsWeb) {
          await _downloadOneWeb(f, key);
        } else {
          await _files.downloadOne(f, (p) => _report(key, p));
        }
        d.status = _DlStatus.done;
        d.progress = 1;
        d.note = null;
        d.error = null;
        if (mounted) setState(() {});
        return true;
      } catch (e) {
        d.status = _DlStatus.failed;
        d.note = null;
        d.error = _downloadErrorHint(e);
        if (mounted) setState(() {});
        return false;
      } finally {
        _dlFutures.remove(key);
        await _checkModel();
      }
    }();
    _dlFutures[key] = future;
    return future;
  }

  /// Web: backbone/decoder/engine come through openWeb (each label's
  /// fraction is that file's own progress); a voice downloads via
  /// voiceOpenWeb; the encoder pre-downloads into the Cache API so
  /// cloning later needs no wait. Web has no byte-range resume (the
  /// Cache API keeps no partial state): a failed file retries whole,
  /// and its row note says so while the bar holds its high-water mark.
  Future<void> _downloadOneWeb(RemoteFile f, String key) async {
    if (f.localName == encoderFile.localName) {
      void progress(double fraction, String label) =>
          _report(key, DlProgress(fraction, '下载中（浏览器缓存）…'));
      try {
        await NeuTts.cacheWebFile(modelScopeUrl(encoderFile)!,
            onProgress: progress);
      } catch (_) {
        _report(key, const DlProgress(0, 'ModelScope 失败，换 huggingface.co 重试…'));
        await NeuTts.cacheWebFile(_webMirrorUrl(encoderFile.remotePath),
            onProgress: progress);
      }
      return;
    }
    final voice = voiceDefs.where((v) => 'voices/${v.name}.mtv' == f.localName);
    if (voice.isNotEmpty) {
      final tts = await _openWeb();
      await _ensureVoice(tts, voice.first);
      return;
    }
    await _openWeb();
  }

  Future<void> _downloadAll() async {
    if (_downloadingAll) return;
    setState(() => _downloadingAll = true);
    // Required model files first, then the selected voice; other
    // voices and the encoder stay on-demand on the Downloads page.
    final files = [
      if (kIsWeb) RemoteFile(modelFiles[0].remotePath, 'engine', '', 20242246),
      ...modelFiles,
      RemoteFile('voices/${_voice.name}.mtv', 'voices/${_voice.name}.mtv',
          _voice.sha256, _voice.bytes),
    ];
    final failed = <String>[];
    try {
      for (final f in files) {
        final ok = await _downloadOne(f,
            stateKey: f.localName == 'engine' ? 'engine' : null);
        if (!ok) {
          failed.add(f.localName);
          // Web rows share the openWeb chain: if the engine/model
          // chain failed, later rows would fail with the identical
          // error. Stop instead of stamping it on every row.
          if (kIsWeb) break;
        }
      }
      _status = failed.isEmpty
          ? 'download complete, SHA256 verified'
          : 'download incomplete: ${failed.join(', ')} failed — '
              'see the row error and retry';
    } finally {
      _downloadingAll = false;
      await _checkModel();
      if (mounted) setState(() {});
    }
  }

  /// Browsers report CORS blocks and network failures identically
  /// (TypeError: Failed to fetch); name both so the user can act.
  String _downloadErrorHint(Object e) {
    var msg = '$e';
    msg = msg.replaceFirst(RegExp(r'^NeuTtsException\(status=-?\d+\): '), '');
    if (msg.contains('incomplete download') || msg.contains('empty download')) {
      return '下载不完整，网络可能中断。点重试重新下载。\n$msg';
    }
    if (msg.contains('timed out') || msg.contains('stalled')) {
      return '下载超时。检查网络后点重试。\n$msg';
    }
    if (kIsWeb && (msg.contains('Failed to fetch') || msg.contains('CORS'))) {
      return '$msg\nLikely a CORS block or network failure: the download '
          'host must send Access-Control-Allow-Origin (hf-mirror and '
          'ModelScope do not; huggingface.co and GitHub Pages do). '
          'Check your network/proxy and retry.';
    }
    return msg;
  }

  // Web only: huggingface.co (CORS-enabled), never hf-mirror — see
  // webMirrorHosts in model_defs.dart.
  String _webMirrorUrl(String remotePath) =>
      '${webMirrorHosts.first}/$mirrorRepo/resolve/main/$remotePath';

  /// Web: download engine + model (Cache API) and open the model.
  /// Model GGUFs try ModelScope first (fast in mainland China), then
  /// huggingface.co; voices only exist on the HF mirror. Concurrent
  /// callers share one open; row progress is per file and monotonic.
  Future<NeuTts> _openWeb() {
    if (_tts != null) return Future.value(_tts!);
    return _openWebFuture ??= _openWebOnce().whenComplete(() {
      _openWebFuture = null;
    });
  }

  Future<NeuTts> _openWebOnce() async {
    String? activeKey;
    void progress(double fraction, String label) {
      final key = switch (label) {
        'backbone' => modelFiles[0].localName,
        'decoder' => modelFiles[1].localName,
        _ => 'engine',
      };
      activeKey = key;
      final d = _dl(key);
      if (d.status != _DlStatus.done) d.status = _DlStatus.downloading;
      _report(key, DlProgress(fraction, '下载中（浏览器缓存）…'));
    }

    NeuTts tts;
    try {
      try {
        tts = await NeuTts.openWeb(
          backboneUrl: modelScopeUrl(modelFiles[0]),
          decoderUrl: modelScopeUrl(modelFiles[1]),
          onProgress: progress,
        );
      } catch (_) {
        // ModelScope sends no CORS headers for large files in some
        // regions; fall back to huggingface.co (engine is cached by
        // now, so only the model files re-download, whole-file).
        for (final f in modelFiles) {
          if (_dl(f.localName).status != _DlStatus.done) {
            _report(f.localName,
                const DlProgress(0, 'ModelScope 失败，换 huggingface.co 重试…'));
          }
        }
        tts = await NeuTts.openWeb(
          backboneUrl: _webMirrorUrl(modelFiles[0].remotePath),
          decoderUrl: _webMirrorUrl(modelFiles[1].remotePath),
          onProgress: progress,
        );
      }
    } catch (e) {
      // Only the row that was actually downloading carries the error;
      // the rest go back to idle instead of all showing the same failure.
      for (final key in ['engine', ...modelFiles.map((f) => f.localName)]) {
        final d = _dl(key);
        if (d.status != _DlStatus.downloading) continue;
        d.note = null;
        if (key == activeKey) {
          d.status = _DlStatus.failed;
          d.error = _downloadErrorHint(e);
        } else {
          d.status = _DlStatus.missing;
          d.error = null;
        }
      }
      if (mounted) setState(() {});
      rethrow;
    }
    for (final key in ['engine', ...modelFiles.map((f) => f.localName)]) {
      final d = _dl(key);
      d.status = _DlStatus.done;
      d.progress = 1;
      d.note = null;
      d.error = null;
    }
    _modelReady = true;
    _libVersion =
        'WASM engine (${tts.threaded ? 'multi-threaded' : 'single-threaded, no COOP/COEP'})';
    if (mounted) setState(() {});
    return _tts = tts;
  }

  Future<NeuTts> _ensureTts() async {
    if (kIsWeb) return _openWeb();
    return _tts ??= await _files.openTts();
  }

  /// Ensures the voice file is downloaded (native) and opened in
  /// [tts]. Downloading goes through the shared row state, so the
  /// Downloads page shows the same progress and a row download already
  /// in flight is joined, not duplicated.
  Future<void> _ensureVoice(NeuTts tts, VoiceDef voice) async {
    if (_openVoices.contains(voice.name)) return;
    final f = RemoteFile('voices/${voice.name}.mtv', 'voices/${voice.name}.mtv',
        voice.sha256, voice.bytes);
    if (kIsWeb) {
      final d = _dl(f.localName);
      if (d.status != _DlStatus.done) {
        setState(() {
          d.status = _DlStatus.downloading;
          d.error = null;
          d.note = '下载音色中…';
        });
      }
      try {
        await tts.voiceOpenWeb(
          name: voice.name,
          voiceUrl: _webMirrorUrl(f.remotePath),
          transcript: voice.transcript,
          language: voice.language,
          onProgress: (fraction, label) =>
              _report(f.localName, DlProgress(fraction, '下载音色中…')),
        );
      } catch (e) {
        setState(() {
          d.status = _DlStatus.failed;
          d.note = null;
          d.error = _downloadErrorHint(e);
        });
        rethrow;
      }
      setState(() {
        d.status = _DlStatus.done;
        d.progress = 1;
        d.note = null;
      });
    } else {
      if (!await _downloadOne(f)) {
        throw Exception('音色 ${voice.name} 下载失败，见下载页该行错误');
      }
      await _files.openVoice(tts, voice);
    }
    _openVoices.add(voice.name);
  }

  /// Native whole-utterance synthesis runs on a worker isolate that
  /// opens the voice file itself; it only needs the file present.
  Future<void> _ensureVoiceFile(VoiceDef voice) async {
    if (kIsWeb) return;
    final f = RemoteFile('voices/${voice.name}.mtv', 'voices/${voice.name}.mtv',
        voice.sha256, voice.bytes);
    if (!await _downloadOne(f)) {
      throw Exception('音色 ${voice.name} 下载失败，见下载页该行错误');
    }
  }

  Future<void> _refreshLangSupport() async {
    if (!_modelReady) return;
    try {
      final tts = await _ensureTts();
      final parts = [
        for (final lang in languageCodes)
          '$lang:${tts.supportsLanguage(lang) ? 'yes' : 'no'}'
      ];
      _langSupport = parts.join('  ');
    } catch (e) {
      _langSupport = 'error: $e';
    }
    if (mounted) setState(() {});
  }

  /// Whole-utterance synthesis on a worker isolate, then playback.
  Future<void> _speakWhole() async {
    if (_busy || !_modelReady) return;
    setState(() {
      _busy = true;
      _status = 'synthesizing (whole utterance)...';
      _metrics = '';
    });
    final sw = Stopwatch()..start();
    try {
      final Float32List pcm;
      if (kIsWeb) {
        final tts = await _ensureTts();
        await _ensureVoice(tts, _voice);
        pcm = await tts.synthesizeAsync(_textController.text,
            voice: _voice.name, language: _language);
      } else {
        await _ensureVoiceFile(_voice);
        pcm = await _files.synthWhole(_voice, _language, _textController.text);
      }
      sw.stop();
      await _playPcm(pcm);
      final audioSec = pcm.length / NeuTts.sampleRate;
      _metrics = 'synth ${sw.elapsedMilliseconds} ms, '
          'audio ${audioSec.toStringAsFixed(2)} s, '
          'RTF ${(sw.elapsedMilliseconds / 1000 / audioSec).toStringAsFixed(3)}';
      _status = 'playing';
    } catch (e) {
      _status = 'error: $e';
    } finally {
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  /// Streaming synthesis: chunks arrive while the rest is still being made.
  /// Chunks are collected and played at the end (a PCM stream player would
  /// play them as they arrive); first-chunk latency is shown.
  Future<void> _speakStream() async {
    if (_busy || !_modelReady) return;
    setState(() {
      _busy = true;
      _status = 'synthesizing (streaming)...';
      _metrics = '';
    });
    final sw = Stopwatch()..start();
    int? firstChunkMs;
    var chunks = 0;
    final collected = BytesBuilder();
    try {
      final tts = await _ensureTts();
      await _ensureVoice(tts, _voice);
      final stream = tts.synthesizeStreamByVoice(
        _textController.text,
        voice: _voice.name,
        language: _language,
      );
      final done = Completer<void>();
      _streamSub = stream.listen(
        (chunk) {
          firstChunkMs ??= sw.elapsedMilliseconds;
          chunks++;
          collected.add(chunk.buffer.asUint8List());
          if (mounted) {
            setState(() => _metrics =
                'first chunk $firstChunkMs ms, chunks so far $chunks');
          }
        },
        onError: (Object e) {
          if (!done.isCompleted) done.completeError(e);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
      );
      await done.future;
      sw.stop();
      final bytes = collected.takeBytes();
      final pcm = bytes.buffer.asFloat32List();
      await _playPcm(pcm);
      final audioSec = pcm.length / NeuTts.sampleRate;
      _metrics = 'first chunk ${firstChunkMs ?? -1} ms, $chunks chunks, '
          'total ${sw.elapsedMilliseconds} ms, '
          'audio ${audioSec.toStringAsFixed(2)} s, '
          'RTF ${(sw.elapsedMilliseconds / 1000 / audioSec).toStringAsFixed(3)}';
      _status = 'playing';
    } catch (e) {
      _status = 'error: $e';
    } finally {
      _streamSub = null;
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  /// Synthesis with word timings; playback highlights each word.
  Future<void> _speakWithWords() async {
    if (_busy || !_modelReady) return;
    setState(() {
      _busy = true;
      _status = 'synthesizing (with word timings)...';
      _metrics = '';
      _words = const [];
      _highlightWord = -1;
    });
    final sw = Stopwatch()..start();
    try {
      final SynthesisResult result;
      if (kIsWeb) {
        final tts = await _ensureTts();
        await _ensureVoice(tts, _voice);
        result = await tts.synthesizeWithWordsAsync(_textController.text,
            voice: _voice.name, language: _language);
      } else {
        result = await _files.synthWithWords(
          voiceName: _voice.name,
          voicePath: '${_files.modelDir}/voices/${_voice.name}.mtv',
          voiceTranscript: _voice.transcript,
          language: _language,
          text: _textController.text,
        );
      }
      sw.stop();
      setState(() => _words = result.words);
      await _playPcm(result.pcm);
      _startHighlight(result.words);
      final audioSec = result.pcm.length / NeuTts.sampleRate;
      _metrics = 'synth ${sw.elapsedMilliseconds} ms, '
          'audio ${audioSec.toStringAsFixed(2)} s, '
          '${result.words.length} words';
      _status = 'playing (word highlight)';
    } catch (e) {
      _status = 'error: $e';
    } finally {
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  void _startHighlight(List<WordTiming> words) {
    _highlightTimer?.cancel();
    final started = DateTime.now();
    _highlightTimer = Timer.periodic(const Duration(milliseconds: 50), (_) {
      final t = DateTime.now().difference(started).inMilliseconds / 1000;
      var index = -1;
      for (var i = 0; i < words.length; i++) {
        if (t >= words[i].start && t < words[i].end) {
          index = i;
          break;
        }
      }
      if (index != _highlightWord && mounted) {
        setState(() => _highlightWord = index);
      }
      if (words.isNotEmpty && t > words.last.end + 0.5) {
        _highlightTimer?.cancel();
        if (mounted) setState(() => _highlightWord = -1);
      }
    });
  }

  Future<void> _toggleRecord() async {
    if (_recording) {
      await _recordSub?.cancel();
      _recordSub = null;
      await _recorder.stop();
      _recordTimer?.cancel();
      final bytes = _recordPcm.takeBytes();
      final view = ByteData.sublistView(bytes);
      final samples = Float32List(bytes.length ~/ 2);
      for (var i = 0; i < samples.length; i++) {
        samples[i] = view.getInt16(i * 2, Endian.little) / 32768;
      }
      setState(() {
        _recording = false;
        _recordedSamples = samples;
        _cloneStatus = 'recorded '
            '${(samples.length / _recordSampleRate).toStringAsFixed(1)} s; '
            'tap Clone voice';
      });
      return;
    }
    // hasPermission() also triggers the system permission prompt when
    // the permission has not been decided yet.
    if (!await _recorder.hasPermission()) {
      setState(() => _cloneStatus =
          'microphone permission denied; enable microphone access for '
              'this app in system settings, then tap Record again');
      return;
    }
    _recordPcm.clear();
    final stream = await _recorder.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: _recordSampleRate,
      numChannels: 1,
    ));
    _recordSub = stream.listen(_recordPcm.add);
    setState(() {
      _recording = true;
      _recordSeconds = 0;
      _recordedSamples = null;
      _cloneStatus = 'recording... read the sentence aloud (5-8 s best)';
    });
    _recordTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _recordSeconds++);
      if (_recordSeconds >= 20) _toggleRecord();
    });
  }

  Future<void> _cloneVoice() async {
    final samples = _recordedSamples;
    if (_busy || !_modelReady || samples == null) return;
    setState(() {
      _busy = true;
      _cloneStatus = 'downloading encoder (~49 MB) if needed...';
    });
    try {
      final int warnings;
      if (kIsWeb) {
        final tts = await _ensureTts();
        // Encoder: ModelScope first, huggingface.co fallback (see
        // modelScopeUrl note in model_defs.dart).
        Future<({int warnings, Uint8List voiceBytes})> clone(
                String encoderUrl) =>
            tts.createVoiceWeb(
              name: 'cloned',
              encoderUrl: encoderUrl,
              samples: samples,
              sampleRate: _recordSampleRate,
              transcript: _cloneTextController.text,
              language: _language,
              onProgress: (fraction, label) {
                final d = _dl(encoderFile.localName);
                if (d.status != _DlStatus.done) {
                  d.status = _DlStatus.downloading;
                }
                _report(encoderFile.localName, DlProgress(fraction, '下载编码器中…'));
                if (mounted) {
                  setState(() => _cloneStatus =
                      'downloading $label ${(fraction * 100).toStringAsFixed(0)}%');
                }
              },
            );
        ({int warnings, Uint8List voiceBytes}) result;
        try {
          result = await clone(modelScopeUrl(encoderFile)!);
        } catch (_) {
          result = await clone(_webMirrorUrl(encoderFile.remotePath));
        }
        warnings = result.warnings;
        _dl(encoderFile.localName).status = _DlStatus.done;
        _dl(encoderFile.localName).progress = 1;
        _openVoices.add('cloned');
      } else {
        if (!await _downloadOne(encoderFile)) {
          throw Exception('编码器下载失败，见下载页该行错误');
        }
        if (mounted) setState(() => _cloneStatus = 'cloning...');
        warnings = await _files.cloneVoice(
          samples: samples,
          sampleRate: _recordSampleRate,
          transcript: _cloneTextController.text,
          language: _language,
        );
        final tts = await _ensureTts();
        tts.voiceOpen(
          name: 'cloned',
          voicePath: _files.clonedVoicePath,
          transcript: _cloneTextController.text,
          language: _language,
        );
        _openVoices.add('cloned');
      }
      final notes = VoiceCloneWarning.describe(warnings);
      setState(() {
        _clonedReady = true;
        _cloneStatus = notes.isEmpty
            ? 'cloned voice ready'
            : 'cloned voice ready (warnings: ${notes.join('; ')})';
      });
    } catch (e) {
      setState(() => _cloneStatus = 'clone failed: ${_downloadErrorHint(e)}');
    } finally {
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _speakCloned() async {
    if (_busy || !_clonedReady) return;
    setState(() {
      _busy = true;
      _status = 'synthesizing (cloned voice)...';
    });
    try {
      final tts = await _ensureTts();
      final pcm = await tts.synthesizeAsync(_textController.text,
          voice: 'cloned', language: _language);
      await _playPcm(pcm);
      _status = 'playing (cloned voice)';
    } catch (e) {
      _status = 'error: $e';
    } finally {
      _busy = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _stop() async {
    await _streamSub?.cancel();
    _streamSub = null;
    _highlightTimer?.cancel();
    _highlightWord = -1;
    await _player.stop();
    setState(() {
      _busy = false;
      _status = 'stopped';
    });
  }

  Future<void> _playPcm(Float32List pcm) async {
    await _player.stop();
    await _player.play(BytesSource(_wavBytes(pcm), mimeType: 'audio/wav'));
  }

  /// Wraps float32 PCM in a 16-bit WAV container for playback.
  Uint8List _wavBytes(Float32List pcm) {
    final data = ByteData(44 + pcm.length * 2);
    void writeString(int offset, String s) {
      for (var i = 0; i < s.length; i++) {
        data.setUint8(offset + i, s.codeUnitAt(i));
      }
    }

    writeString(0, 'RIFF');
    data.setUint32(4, 36 + pcm.length * 2, Endian.little);
    writeString(8, 'WAVEfmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little); // PCM
    data.setUint16(22, 1, Endian.little); // mono
    data.setUint32(24, NeuTts.sampleRate, Endian.little);
    data.setUint32(28, NeuTts.sampleRate * 2, Endian.little);
    data.setUint16(32, 2, Endian.little);
    data.setUint16(34, 16, Endian.little);
    writeString(36, 'data');
    data.setUint32(40, pcm.length * 2, Endian.little);
    for (var i = 0; i < pcm.length; i++) {
      final clamped = pcm[i].clamp(-1.0, 1.0);
      data.setInt16(44 + i * 2, (clamped * 32767).round(), Endian.little);
    }
    return data.buffer.asUint8List();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_tab == 0 ? 'flutter_neutts example' : 'Downloads 下载'),
        actions: [
          if (_tab == 0)
            IconButton(
              icon: const Icon(Icons.download),
              tooltip: '去下载页',
              onPressed: () => setState(() => _tab = 1),
            ),
        ],
      ),
      // IndexedStack keeps both pages' scroll/state alive; download
      // state itself lives in _fileDl above both pages.
      body: IndexedStack(
        index: _tab,
        children: [_demoPage(context), _downloadsPage(context)],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
              icon: Icon(Icons.play_circle_outline), label: '演示'),
          NavigationDestination(icon: Icon(Icons.download), label: '下载'),
        ],
      ),
    );
  }

  /// Downloads page: every file with its own description, size,
  /// status, progress bar and download/retry button.
  Widget _downloadsPage(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _section('文件下载（逐个）', [
          const Text('每个文件单独下载、单独显示进度。两个模型文件是合成'
              '必需；音色按需下载（只下用到的）；克隆编码器仅克隆时需要。'
              '原生端支持断点续传与自动换源，下载后 SHA256 校验通过才算完成；'
              'Web 端整文件下载到浏览器缓存，失败自动换源重试。'),
          const SizedBox(height: 12),
          if (kIsWeb)
            _fileRow(
              keyName: 'engine',
              title: 'WASM engine (neutts-web)',
              desc: 'Web 引擎（.mjs + .wasm），浏览器运行时下载并缓存',
              bytes: 20242246,
              file: modelFiles[0],
              stateKey: 'engine',
            ),
          _fileRow(
            keyName: modelFiles[0].localName,
            title: modelFiles[0].localName,
            desc: '主干模型 backbone（必需，合成前提）',
            bytes: modelFiles[0].bytes,
            file: modelFiles[0],
          ),
          _fileRow(
            keyName: modelFiles[1].localName,
            title: modelFiles[1].localName,
            desc: '解码模型 decoder（必需，合成前提）',
            bytes: modelFiles[1].bytes,
            file: modelFiles[1],
          ),
          for (final v in voiceDefs)
            _fileRow(
              keyName: 'voices/${v.name}.mtv',
              title: 'voices/${v.name}.mtv',
              desc: '音色 ${v.name}（${v.language}，按需下载）',
              bytes: v.bytes,
              file: RemoteFile('voices/${v.name}.mtv', 'voices/${v.name}.mtv',
                  v.sha256, v.bytes),
            ),
          _fileRow(
            keyName: encoderFile.localName,
            title: encoderFile.localName,
            desc: '克隆编码器 encoder（仅克隆时需要，单独下载）',
            bytes: encoderFile.bytes,
            file: encoderFile,
          ),
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: _downloadingAll ? null : _downloadAll,
            icon: const Icon(Icons.download),
            label: const Text('全部下载（必需模型 + 当前音色）'),
          ),
        ]),
      ],
    );
  }

  /// Guidance banner on the demo page when a needed file is not
  /// downloaded yet, or is downloading: short status here, details
  /// and controls on the Downloads page.
  Widget _downloadGuidance(BuildContext context) {
    final voiceKey = 'voices/${_voice.name}.mtv';
    final voiceDl = _dl(voiceKey);
    final encoderDl = _dl(encoderFile.localName);
    final rows = <Widget>[];
    if (!_modelReady) {
      final anyDownloading = modelFiles
          .any((f) => _dl(f.localName).status == _DlStatus.downloading);
      rows.add(_guidanceRow(
        context,
        anyDownloading ? '模型下载中…进度见下载页' : '模型未下载，合成前请先到下载页下载必需模型',
      ));
    } else if (voiceDl.status == _DlStatus.downloading) {
      rows.add(_guidanceRow(context,
          '音色 ${_voice.name} 下载中 ${(voiceDl.progress * 100).toStringAsFixed(0)}%，详情见下载页'));
    } else if (voiceDl.status != _DlStatus.done && !kIsWeb) {
      rows.add(
          _guidanceRow(context, '音色 ${_voice.name} 未下载，合成时会自动下载，也可先去下载页下'));
    }
    if (encoderDl.status == _DlStatus.downloading) {
      rows.add(_guidanceRow(context,
          '克隆编码器下载中 ${(encoderDl.progress * 100).toStringAsFixed(0)}%，详情见下载页'));
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: rows),
      ),
    );
  }

  Widget _guidanceRow(BuildContext context, String text) {
    return Row(children: [
      const Icon(Icons.info_outline, size: 20),
      const SizedBox(width: 8),
      Expanded(child: Text(text)),
      TextButton(
        onPressed: () => setState(() => _tab = 1),
        child: const Text('去下载页'),
      ),
    ]);
  }

  /// Demo home page: voice, text, synthesis, cloning, status. It
  /// only reads download state (guidance above); downloading itself
  /// is driven from the Downloads page or auto-triggered for the
  /// selected voice/encoder, reporting into the same shared state.
  Widget _demoPage(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _downloadGuidance(context),
        _section('Voice & language', [
          Row(children: [
            const Text('Voice: '),
            DropdownButton<VoiceDef>(
              value: _voice,
              items: [
                for (final v in voiceDefs)
                  DropdownMenuItem(
                      value: v, child: Text('${v.name} (${v.language})')),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  _voice = v;
                  _language = v.language;
                });
              },
            ),
            const SizedBox(width: 24),
            const Text('Text language: '),
            DropdownButton<String>(
              value: _language,
              items: [
                for (final lang in languageCodes)
                  DropdownMenuItem(value: lang, child: Text(lang)),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _language = v);
              },
            ),
          ]),
        ]),
        _section('Text', [
          TextField(
            controller: _textController,
            maxLines: 3,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              hintText: 'Type something to speak (max ~30 s per call)',
            ),
          ),
        ]),
        _section('Synthesize', [
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: (_busy || !_modelReady) ? null : _speakWhole,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Whole utterance'),
            ),
            FilledButton.icon(
              onPressed: (_busy || !_modelReady) ? null : _speakStream,
              icon: const Icon(Icons.stream),
              label: const Text('Streaming'),
            ),
            FilledButton.icon(
              onPressed: (_busy || !_modelReady) ? null : _speakWithWords,
              icon: const Icon(Icons.subtitles),
              label: const Text('Word timings'),
            ),
            OutlinedButton.icon(
              onPressed: _stop,
              icon: const Icon(Icons.stop),
              label: const Text('Stop'),
            ),
          ]),
          if (_metrics.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(_metrics),
          ],
          if (_words.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(spacing: 4, runSpacing: 4, children: [
              for (var i = 0; i < _words.length; i++)
                Chip(
                  label: Text(
                      '${_words[i].text} ${_words[i].start.toStringAsFixed(2)}s'),
                  backgroundColor: i == _highlightWord
                      ? Theme.of(context).colorScheme.primaryContainer
                      : null,
                  visualDensity: VisualDensity.compact,
                ),
            ]),
          ],
        ]),
        _section('Voice cloning', [
          const Text('Record yourself reading the sentence (5-8 s, '
              'quiet room), then clone. Only clone a voice you have '
              'the right to use. First clone downloads the ~49 MB '
              'voice encoder.'),
          const SizedBox(height: 8),
          TextField(
            controller: _cloneTextController,
            maxLines: 2,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              labelText: 'Sentence to read (exact transcript)',
            ),
          ),
          const SizedBox(height: 8),
          if (_dl(encoderFile.localName).status != _DlStatus.done)
            _guidanceRow(
                context,
                _dl(encoderFile.localName).status == _DlStatus.downloading
                    ? '克隆编码器下载中，进度见下载页'
                    : '克隆编码器未下载（约 49 MB），克隆时自动下载，也可先去下载页下'),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: _busy ? null : _toggleRecord,
              icon: Icon(_recording ? Icons.stop_circle : Icons.mic),
              label: Text(_recording
                  ? 'Stop recording (${_recordSeconds}s)'
                  : 'Record'),
            ),
            FilledButton.icon(
              onPressed: (_busy || !_modelReady || _recordedSamples == null)
                  ? null
                  : _cloneVoice,
              icon: const Icon(Icons.record_voice_over),
              label: const Text('Clone voice'),
            ),
            FilledButton.icon(
              onPressed: (_busy || !_clonedReady) ? null : _speakCloned,
              icon: const Icon(Icons.play_arrow),
              label: const Text('Speak in cloned voice'),
            ),
          ]),
          const SizedBox(height: 8),
          Text(_cloneStatus),
        ]),
        _section('Status', [
          Text('State: $_status'),
          const SizedBox(height: 4),
          Text('Native library version: $_libVersion'),
          const SizedBox(height: 4),
          Row(children: [
            Expanded(
                child: Text(_langSupport.isEmpty
                    ? 'Language support: (not queried)'
                    : 'Language support: $_langSupport')),
            TextButton(
              onPressed: _modelReady ? _refreshLangSupport : null,
              child: const Text('Query'),
            ),
          ]),
        ]),
      ],
    );
  }

  String _fmtBytes(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
      : '${(bytes / 1024).toStringAsFixed(0)} KB';

  /// One downloadable file: name, purpose, size, status, its own
  /// progress bar and its own download/retry button.
  Widget _fileRow({
    required String keyName,
    required String title,
    required String desc,
    required int bytes,
    required RemoteFile? file,
    String? stateKey,
  }) {
    final d = _dl(keyName);
    final pct = (d.progress.clamp(0.0, 1.0) * 100).toStringAsFixed(0);
    final statusText = switch (d.status) {
      _DlStatus.missing => '未下载',
      _DlStatus.downloading => '下载中 $pct%',
      _DlStatus.done => '已下载，校验通过',
      _DlStatus.failed => '下载失败，可重试（已下 $pct%）',
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text('$title · ${_fmtBytes(bytes)}',
                  style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
            Text(statusText),
            const SizedBox(width: 8),
            OutlinedButton(
              onPressed: (file == null ||
                      d.status == _DlStatus.downloading ||
                      d.status == _DlStatus.done)
                  ? null
                  : () => _downloadOne(file, stateKey: stateKey),
              child: Text(d.status == _DlStatus.failed ? '重试' : '下载'),
            ),
          ]),
          Text(desc, style: Theme.of(context).textTheme.bodySmall),
          if (d.status == _DlStatus.downloading ||
              d.status == _DlStatus.done ||
              (d.status == _DlStatus.failed && d.progress > 0)) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(value: d.progress.clamp(0.0, 1.0)),
          ],
          if (d.status == _DlStatus.downloading && d.note != null)
            Text(d.note!, style: Theme.of(context).textTheme.bodySmall),
          if (d.status == _DlStatus.failed && d.error != null)
            Text(d.error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            ...children,
          ],
        ),
      ),
    );
  }
}

enum _DlStatus { missing, downloading, done, failed }

class _FileDl {
  _DlStatus status = _DlStatus.missing;

  /// Display progress: high-water mark while downloading, so source
  /// switches/restarts never move the bar backwards.
  double progress = 0;
  String? note;
  String? error;
  int lastUiMs = 0;
}
