// Full-featured example for flutter_neutts.
//
// Clone the repo, run `flutter run` in example/, tap "Download model"
// (about 80 MB from a community mirror, SHA256-verified), then synthesize.
// Everything the plugin can do is exercised here: model download/check,
// voice selection, whole-utterance synthesis, streaming synthesis,
// language support query, library version, stop/interrupt.
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:crypto/crypto.dart';
// ignore: deprecated_member_use -- material_ui split not in older Flutter
import 'package:flutter/material.dart';
import 'package:flutter_neutts/flutter_neutts.dart';
import 'package:path_provider/path_provider.dart';

void main() => runApp(const MaterialApp(
      home: HomePage(),
      debugShowCheckedModeBanner: false,
    ));

/// One downloadable file from the mirror.
class _RemoteFile {
  const _RemoteFile(this.remotePath, this.localName, this.sha256, this.bytes);
  final String remotePath;
  final String localName;
  final String sha256;
  final int bytes;
}

/// Community ungated mirror (byte-identical to the gated upstream repo).
/// hf-mirror is tried first for mainland-China networks, official host
/// is the fallback; swap the order if you are elsewhere.
const _hosts = ['https://hf-mirror.com', 'https://huggingface.co'];
const _repo = 'Kiyowwu/neuvoice-models';

const _modelFiles = [
  _RemoteFile(
      'core/neutts-backbone-q8_0.gguf',
      'neutts-backbone-q8_0.gguf',
      '03385d49ed39ff33cb560cb996b4d687c2bd504d9f9cc4bc1e829ee6deb7c119',
      54083840),
  _RemoteFile(
      'core/neutts-decoder-q8_0.gguf',
      'neutts-decoder-q8_0.gguf',
      '3d08dd4dc9ba827b15aa14dc6e3f84bf5fee78d72f4e70ceb204090025bdc72d',
      24452704),
];

/// Built-in voices available on the mirror, with the transcript of each
/// voice recording (from upstream `voices.json`). A voice speaks best in
/// its own language but can read other languages.
class _Voice {
  const _Voice(this.name, this.language, this.transcript, this.sha256);
  final String name;
  final String language;
  final String transcript;
  final String sha256;
}

const _voices = [
  _Voice('wei', 'zh', '原子如此微小,以至于这句话末尾的句号处可以',
      'cc5b07399c4ed3b24f3c9be91e3d8d4f5c045bae2b9ea690cff7417f5181c1f8'),
  _Voice('mei', 'zh', '薄墙不可能长时间抵抗得住一次坚决的',
      'e590e90b3300548838bf66dbe6608e39f7bdaa089818bafce715e20631640819'),
  _Voice('hao', 'zh', '土耳其三面环海：西面是爱琴海，北面是黑海',
      'e1fb0ef28716c666ef4045e305dd881201281306b2199ef347f812a3a5d45b00'),
  _Voice('amelia', 'en',
      'It is part of the National Underground Railroad Network',
      '70269ae8443989c559e65ff56c9d2e30bc9dd5f64bd411f4cc375f782011a48e'),
  _Voice('camille', 'fr', 'Il peut être tiré en fil fin, qui peut être tordu',
      '40803ece455a4b124c60212cee381cecb121b52a790bd5ebd4b898ee49b962a0'),
  _Voice('haruka', 'ja', 'この共鳴では、磁場と電波の作用で',
      'a36b4389780693d10860b75aa97248b5e6412c4f551c194b96542c496ab1165d'),
  _Voice('minji', 'ko', '잠수함은 물밑에서 움직이도록 설계된 배이며,',
      '1a80ca5b32a7c29dd18b892be07ab21c6abacbcdab50291b67402de67fdfa1b7'),
];

const _languages = ['zh', 'en', 'fr', 'de', 'es', 'pt', 'it', 'ko', 'ja'];

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _player = AudioPlayer();
  final _textController =
      TextEditingController(text: '你好，我是 V仔，今天想看点什么？');

  String? _modelDir;
  bool _modelReady = false;
  bool _downloading = false;
  double? _downloadProgress;
  String _downloadLabel = '';

  NeuTts? _tts;
  String _libVersion = '(not loaded)';
  String _langSupport = '';

  _Voice _voice = _voices.first;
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
    final support = await getApplicationSupportDirectory();
    _modelDir = '${support.path}/neutts';
    await Directory(_modelDir!).create(recursive: true);
    await _checkModel();
    try {
      _libVersion = NeuTts.version;
    } catch (e) {
      _libVersion = 'error: $e';
    }
    if (mounted) setState(() {});
  }

  List<_RemoteFile> get _allFiles => [
        ..._modelFiles,
        for (final v in _voices)
          _RemoteFile('voices/${v.name}.mtv', 'voices/${v.name}.mtv',
              v.sha256, 0),
      ];

  Future<bool> _fileOk(_RemoteFile f) async {
    final file = File('$_modelDir/${f.localName}');
    if (!await file.exists()) return false;
    if (f.bytes > 0 && await file.length() != f.bytes) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == f.sha256;
  }

  Future<void> _checkModel() async {
    if (_modelDir == null) return;
    var ok = true;
    for (final f in _allFiles) {
      if (!await _fileOk(f)) {
        ok = false;
        break;
      }
    }
    _modelReady = ok;
    _status = ok ? 'model ready' : 'model not downloaded';
    if (mounted) setState(() {});
  }

  Future<void> _download() async {
    if (_downloading || _modelDir == null) return;
    setState(() {
      _downloading = true;
      _downloadProgress = 0;
      _status = 'downloading...';
    });
    try {
      final files = _allFiles;
      var totalBytes = 0;
      for (final f in files) {
        totalBytes += f.bytes;
      }
      var doneBytes = 0;
      for (final f in files) {
        if (await _fileOk(f)) {
          doneBytes += f.bytes;
          continue;
        }
        setState(() => _downloadLabel = f.localName);
        await _downloadFile(f, (received) {
          if (totalBytes > 0 && mounted) {
            setState(() =>
                _downloadProgress = (doneBytes + received) / totalBytes);
          }
        });
        if (!await _fileOk(f)) {
          throw Exception('SHA256 mismatch for ${f.localName}');
        }
        doneBytes += f.bytes;
      }
      _status = 'download complete, SHA256 verified';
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

  Future<void> _downloadFile(
      _RemoteFile f, void Function(int received) onProgress) async {
    Object? lastError;
    for (final host in _hosts) {
      try {
        final client = HttpClient();
        try {
          final request = await client
              .getUrl(Uri.parse('$host/$_repo/resolve/main/${f.remotePath}'));
          final response = await request.close();
          if (response.statusCode != 200) {
            throw HttpException('HTTP ${response.statusCode} from $host');
          }
          final target = File('$_modelDir/${f.localName}');
          await target.parent.create(recursive: true);
          final tmp = File('${target.path}.part');
          final sink = tmp.openWrite();
          var received = 0;
          await for (final chunk in response) {
            sink.add(chunk);
            received += chunk.length;
            onProgress(received);
          }
          await sink.close();
          await tmp.rename(target.path);
          return;
        } finally {
          client.close();
        }
      } catch (e) {
        lastError = e;
      }
    }
    throw Exception('all hosts failed for ${f.localName}: $lastError');
  }

  Future<NeuTts> _ensureTts() async {
    _tts ??= NeuTts.open(
      backbonePath: '$_modelDir/neutts-backbone-q8_0.gguf',
      decoderPath: '$_modelDir/neutts-decoder-q8_0.gguf',
      dataDir: await NeuTts.bundledDataDir(),
    );
    return _tts!;
  }

  Future<void> _refreshLangSupport() async {
    if (!_modelReady) return;
    try {
      final tts = await _ensureTts();
      final parts = [
        for (final lang in _languages)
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
      final dir = _modelDir!;
      final voice = _voice;
      final language = _language;
      final text = _textController.text;
      final dataDir = await NeuTts.bundledDataDir();
      final pcm = await Isolate.run(() {
        final tts = NeuTts.open(
          backbonePath: '$dir/neutts-backbone-q8_0.gguf',
          decoderPath: '$dir/neutts-decoder-q8_0.gguf',
          dataDir: dataDir,
        );
        try {
          tts.voiceOpen(
            name: voice.name,
            voicePath: '$dir/voices/${voice.name}.mtv',
            transcript: voice.transcript,
            language: voice.language,
          );
          return tts.synthesize(text, voice: voice.name, language: language);
        } finally {
          tts.close();
        }
      });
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
      final stream = tts.synthesizeStream(
        _textController.text,
        voicePath: '$_modelDir/voices/${_voice.name}.mtv',
        voiceTranscript: _voice.transcript,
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
                'first chunk ${firstChunkMs} ms, chunks so far $chunks');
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
    final tmp = await getTemporaryDirectory();
    final file = File('${tmp.path}/neutts_example.wav');
    await file.writeAsBytes(_wavBytes(pcm), flush: true);
    await _player.stop();
    await _player.play(DeviceFileSource(file.path));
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
                ? 'Downloaded and SHA256-verified in $_modelDir'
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
              DropdownButton<_Voice>(
                value: _voice,
                items: [
                  for (final v in _voices)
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
                  for (final lang in _languages)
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
