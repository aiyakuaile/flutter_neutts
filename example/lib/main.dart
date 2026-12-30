// Full-featured example for flutter_neutts.
//
// Clone the repo, run `flutter run` in example/, tap "Download model"
// (about 80 MB from a community mirror, SHA256-verified), then synthesize.
// Everything the plugin can do is exercised here: model download/check,
// voice selection, whole-utterance synthesis, streaming synthesis,
// language support query, library version, stop/interrupt.
import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
// ignore: deprecated_member_use -- material_ui split not in older Flutter
import 'package:flutter/material.dart';
import 'package:flutter_neutts/flutter_neutts.dart';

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
  final _textController =
      TextEditingController(text: '你好，我是 V仔，今天想看点什么？');

  final _files = ExampleFiles();
  final Set<String> _openVoices = {};
  bool _modelReady = false;
  bool _downloading = false;
  double? _downloadProgress;
  String _downloadLabel = '';

  NeuTts? _tts;
  String _libVersion = '(not loaded)';
  String _langSupport = '';

  VoiceDef _voice = voiceDefs.first;
  String _language = 'zh';

  bool _busy = false;
  String _status = 'idle';
  String _metrics = '';
  StreamSubscription<Float32List>? _streamSub;

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void dispose() {
    _streamSub?.cancel();
    _player.dispose();
    _textController.dispose();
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
      _status = _modelReady ? 'model ready (browser cache)' : 'model not downloaded';
    } else {
      _modelReady = await _files.checkModel();
      _status = _modelReady ? 'model ready' : 'model not downloaded';
    }
    if (mounted) setState(() {});
  }

  Future<void> _download() async {
    if (_downloading) return;
    setState(() {
      _downloading = true;
      _downloadProgress = 0;
      _status = 'downloading...';
    });
    try {
      if (kIsWeb) {
        await _openWeb();
        _modelReady = true;
        _status = 'model ready (cached in browser for next visit)';
      } else {
        await _files.download((progress, label) {
          if (mounted) {
            setState(() {
              _downloadProgress = progress;
              _downloadLabel = label;
            });
          }
        });
        _status = 'download complete, SHA256 verified';
      }
    } catch (e) {
      _status = 'download failed (tap to retry): $e';
    } finally {
      _downloading = false;
      _downloadProgress = null;
      _downloadLabel = '';
      await _checkModel();
      if (mounted) setState(() {});
    }
  }

  String _mirrorUrl(String remotePath) =>
      '${mirrorHosts.first}/$mirrorRepo/resolve/main/$remotePath';

  /// Web: download engine + model (Cache API), open all voices.
  Future<NeuTts> _openWeb() async {
    if (_tts != null) return _tts!;
    final tts = await NeuTts.openWeb(
      backboneUrl: _mirrorUrl(modelFiles[0].remotePath),
      decoderUrl: _mirrorUrl(modelFiles[1].remotePath),
      onProgress: (fraction, label) {
        if (mounted) {
          setState(() {
            _downloadProgress = fraction;
            _downloadLabel = label;
          });
        }
      },
    );
    for (final v in voiceDefs) {
      await tts.voiceOpenWeb(
        name: v.name,
        voiceUrl: _mirrorUrl('voices/${v.name}.mtv'),
        transcript: v.transcript,
        language: v.language,
      );
      _openVoices.add(v.name);
    }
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
    if (kIsWeb) {
      await _openWeb(); // opens every voice
    } else {
      await _files.openVoice(tts, voice);
      _openVoices.add(voice.name);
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
        pcm = await _files.synthWhole(
            _voice, _language, _textController.text);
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

  Future<void> _stop() async {
    await _streamSub?.cancel();
    _streamSub = null;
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
          _section('Model', [
            Text(_modelReady
                ? kIsWeb ? 'Downloaded and cached in the browser' : 'Downloaded and SHA256-verified in ${_files.modelDir}'
                : 'Not downloaded yet (about 80 MB)'),
            if (_downloading) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: _downloadProgress),
              const SizedBox(height: 4),
              Text('$_downloadLabel '
                  '${((_downloadProgress ?? 0) * 100).toStringAsFixed(0)}%'),
            ],
            const SizedBox(height: 8),
            FilledButton.icon(
              onPressed: _downloading ? null : _download,
              icon: const Icon(Icons.download),
              label: Text(_modelReady ? 'Re-check / repair' : 'Download model'),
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
