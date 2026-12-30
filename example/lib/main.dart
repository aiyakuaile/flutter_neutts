// Full-featured example for flutter_neutts.
//
// Clone the repo, run `flutter run` in example/, tap "Download model"
// (about 80 MB from a community mirror, SHA256-verified), then synthesize.
// Everything the plugin can do is exercised here: model download/check,
// voice selection, whole-utterance synthesis, streaming synthesis,
// voice cloning from a recording, word-timing highlight, language
// support query, library version, stop/interrupt.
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
  bool _downloading = false;

  // Per-file download state, keyed by localName (web engine: 'engine').
  final Map<String, _FileDl> _fileDl = {};
  _FileDl _dl(String key) => _fileDl.putIfAbsent(key, _FileDl.new);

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
    await _files.init();
    await _checkModel();
    if (!kIsWeb) {
      try {
        _libVersion = NeuTts.version;
      } catch (e) {
        _libVersion = 'error: $e';
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _checkModel() async {
    if (kIsWeb) {
      _status =
          _modelReady ? 'model ready (browser cache)' : 'model not downloaded';
    } else {
      _modelReady = await _files.checkModel();
      _status = _modelReady ? 'model ready' : 'model not downloaded';
      for (final f in [..._files.allFiles, encoderFile]) {
        final d = _dl(f.localName);
        if (d.status != _DlStatus.downloading) {
          d.status =
              await _files.checkFile(f) ? _DlStatus.done : _DlStatus.missing;
          if (d.status == _DlStatus.done) d.progress = 1;
        }
      }
    }
    if (mounted) setState(() {});
  }

  /// Downloads a single file (native) with its own row progress.
  Future<void> _downloadOne(RemoteFile f, {String? stateKey}) async {
    final d = _dl(stateKey ?? f.localName);
    if (d.status == _DlStatus.downloading) return;
    setState(() {
      d.status = _DlStatus.downloading;
      d.progress = 0;
      d.error = null;
    });
    try {
      if (kIsWeb) {
        await _downloadOneWeb(f);
      } else {
        await _files.downloadOne(f, (progress) {
          if (mounted) setState(() => d.progress = progress);
        });
      }
      setState(() {
        d.status = _DlStatus.done;
        d.progress = 1;
      });
    } catch (e) {
      setState(() {
        d.status = _DlStatus.failed;
        d.error = _downloadErrorHint(e);
      });
    }
    await _checkModel();
  }

  /// Web: backbone/decoder/engine come through openWeb (progress labels
  /// map onto their rows); a voice downloads via voiceOpenWeb; the
  /// encoder downloads during cloning (createVoiceWeb).
  Future<void> _downloadOneWeb(RemoteFile f) async {
    if (f.localName == encoderFile.localName) {
      throw Exception(
          'on web the encoder downloads during Clone voice (Cache API)');
    }
    final voice = voiceDefs.where((v) => 'voices/${v.name}.mtv' == f.localName);
    if (voice.isNotEmpty) {
      final tts = await _openWeb();
      await _ensureVoice(tts, voice.first);
      return;
    }
    await _openWeb();
    _modelReady = true;
  }

  Future<void> _downloadAll() async {
    if (_downloading) return;
    setState(() => _downloading = true);
    try {
      // Required model files first, then the selected voice; other
      // voices stay on-demand. Encoder lives in the cloning section.
      for (final f in [
        ...modelFiles,
        RemoteFile('voices/${_voice.name}.mtv', 'voices/${_voice.name}.mtv',
            _voice.sha256, _voice.bytes),
      ]) {
        if (_dl(f.localName).status != _DlStatus.done) {
          await _downloadOne(f);
        }
      }
      _status = 'download complete, SHA256 verified';
    } finally {
      _downloading = false;
      await _checkModel();
      if (mounted) setState(() {});
    }
  }

  /// Browsers report CORS blocks and network failures identically
  /// (TypeError: Failed to fetch); name both so the user can act.
  String _downloadErrorHint(Object e) {
    final msg = '$e';
    if (kIsWeb && (msg.contains('Failed to fetch') || msg.contains('CORS'))) {
      return '$msg\nLikely a CORS block or network failure: the download '
          'host must send Access-Control-Allow-Origin (hf-mirror does '
          'not; huggingface.co does). Check your network/proxy and retry.';
    }
    return msg;
  }

  // Web only: huggingface.co (CORS-enabled), never hf-mirror — see
  // webMirrorHosts in model_defs.dart.
  String _webMirrorUrl(String remotePath) =>
      '${webMirrorHosts.first}/$mirrorRepo/resolve/main/$remotePath';

  /// Web: download engine + model (Cache API), open all voices.
  /// Model GGUFs try ModelScope first (fast in mainland China), then
  /// huggingface.co; voices only exist on the HF mirror.
  Future<NeuTts> _openWeb() async {
    if (_tts != null) return _tts!;
    void progress(double fraction, String label) {
      final key = switch (label) {
        'backbone' => modelFiles[0].localName,
        'decoder' => modelFiles[1].localName,
        _ => 'engine',
      };
      if (mounted) {
        setState(() {
          final d = _dl(key);
          d.status = _DlStatus.downloading;
          d.progress = fraction.clamp(0.0, 1.0);
        });
      }
    }

    NeuTts tts;
    try {
      tts = await NeuTts.openWeb(
        backboneUrl: modelScopeUrl(modelFiles[0]),
        decoderUrl: modelScopeUrl(modelFiles[1]),
        onProgress: progress,
      );
    } catch (_) {
      tts = await NeuTts.openWeb(
        backboneUrl: _webMirrorUrl(modelFiles[0].remotePath),
        decoderUrl: _webMirrorUrl(modelFiles[1].remotePath),
        onProgress: progress,
      );
    }
    for (final f in [...modelFiles]) {
      _dl(f.localName).status = _DlStatus.done;
      _dl(f.localName).progress = 1;
    }
    _dl('engine').status = _DlStatus.done;
    _dl('engine').progress = 1;
    _libVersion =
        'WASM engine (${tts.threaded ? 'multi-threaded' : 'single-threaded, no COOP/COEP'})';
    return _tts = tts;
  }

  Future<NeuTts> _ensureTts() async {
    if (kIsWeb) return _openWeb();
    return _tts ??= await _files.openTts();
  }

  Future<void> _ensureVoice(NeuTts tts, VoiceDef voice) async {
    if (_openVoices.contains(voice.name)) return;
    final f = RemoteFile('voices/${voice.name}.mtv',
        'voices/${voice.name}.mtv', voice.sha256, voice.bytes);
    final d = _dl(f.localName);
    setState(() {
      d.status = _DlStatus.downloading;
      d.progress = 0;
    });
    try {
      if (kIsWeb) {
        await tts.voiceOpenWeb(
          name: voice.name,
          voiceUrl: _webMirrorUrl(f.remotePath),
          transcript: voice.transcript,
          language: voice.language,
        );
      } else {
        await _files.downloadOne(f, (progress) {
          if (mounted) setState(() => d.progress = progress);
        });
        await _files.openVoice(tts, voice);
      }
      _openVoices.add(voice.name);
      setState(() {
        d.status = _DlStatus.done;
        d.progress = 1;
      });
    } catch (e) {
      setState(() {
        d.status = _DlStatus.failed;
        d.error = _downloadErrorHint(e);
      });
      rethrow;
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
                if (mounted) {
                  setState(() {
                    final d = _dl(encoderFile.localName);
                    d.status = _DlStatus.downloading;
                    d.progress = fraction.clamp(0.0, 1.0);
                    _cloneStatus =
                        'downloading $label ${(fraction * 100).toStringAsFixed(0)}%';
                  });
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
        await _files.downloadEncoder((progress, label) {
          if (mounted) {
            setState(() {
              final d = _dl(encoderFile.localName);
              d.status = _DlStatus.downloading;
              d.progress = (progress ?? 0).clamp(0.0, 1.0);
              _cloneStatus =
                  'downloading $label ${((progress ?? 0) * 100).toStringAsFixed(0)}%';
            });
          }
        });
        _dl(encoderFile.localName).status = _DlStatus.done;
        _dl(encoderFile.localName).progress = 1;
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
      appBar: AppBar(title: const Text('flutter_neutts example')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _section('Downloads (per file)', [
            const Text('Each file downloads separately with its own '
                'progress. The two model files are required for '
                'synthesis; voices download on demand (only the one '
                'you use); the cloning encoder is in Voice cloning.'),
            const SizedBox(height: 8),
            if (kIsWeb)
              _fileRow(
                keyName: 'engine',
                title: 'WASM engine (neutts-web)',
                desc: 'Web 编译库，浏览器运行时下载并缓存',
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
                file: RemoteFile('voices/${v.name}.mtv',
                    'voices/${v.name}.mtv', v.sha256, v.bytes),
              ),
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _downloading ? null : _downloadAll,
              icon: const Icon(Icons.download),
              label: const Text(
                  'Download required model + selected voice'),
            ),
          ]),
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
            _fileRow(
              keyName: encoderFile.localName,
              title: encoderFile.localName,
              desc: '克隆编码器 encoder（仅克隆时需要，单独下载）',
              bytes: encoderFile.bytes,
              file: encoderFile,
            ),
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
      ),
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
      _DlStatus.failed => '下载失败，可重试',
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
              d.status == _DlStatus.done) ...[
            const SizedBox(height: 4),
            LinearProgressIndicator(value: d.progress.clamp(0.0, 1.0)),
          ],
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
  double progress = 0;
  String? error;
}
