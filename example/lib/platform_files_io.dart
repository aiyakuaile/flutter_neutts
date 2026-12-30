// Native file handling for the example: model download to disk with
// SHA256 verification, and whole-utterance synthesis on a worker isolate.
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_neutts/flutter_neutts.dart';
import 'package:path_provider/path_provider.dart';

import 'model_defs.dart';

class ExampleFiles {
  String? modelDir;

  Future<void> init() async {
    final support = await getApplicationSupportDirectory();
    modelDir = '${support.path}/neutts';
    await Directory(modelDir!).create(recursive: true);
  }

  List<RemoteFile> get allFiles => [
        ...modelFiles,
        for (final v in voiceDefs)
          RemoteFile('voices/${v.name}.mtv', 'voices/${v.name}.mtv', v.sha256,
              v.bytes),
      ];

  Future<bool> fileOk(RemoteFile f) async {
    final file = File('$modelDir/${f.localName}');
    if (!await file.exists()) return false;
    if (f.bytes > 0 && await file.length() != f.bytes) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == f.sha256;
  }

  /// The two GGUF model files are the synthesis prerequisite; voices
  /// are downloaded on demand (the selected voice only).
  Future<bool> checkModel() async {
    if (modelDir == null) return false;
    for (final f in modelFiles) {
      if (!await fileOk(f)) return false;
    }
    return true;
  }

  Future<bool> checkFile(RemoteFile f) async =>
      modelDir != null && await fileOk(f);

  /// Downloads one file with its own progress (0..1), SHA256-verified.
  Future<void> downloadOne(
      RemoteFile f, void Function(double progress) onProgress) async {
    if (await fileOk(f)) {
      onProgress(1);
      return;
    }
    await _downloadFile(f, (received) {
      onProgress(
          f.bytes > 0 ? (received / f.bytes).clamp(0.0, 1.0) : 0);
    });
    if (!await fileOk(f)) {
      throw Exception('SHA256 mismatch for ${f.localName}');
    }
    onProgress(1);
  }

  Future<void> download(
      void Function(double? progress, String label) onProgress) async {
    final files = allFiles;
    var totalBytes = 0;
    for (final f in files) {
      totalBytes += f.bytes;
    }
    var doneBytes = 0;
    for (final f in files) {
      if (await fileOk(f)) {
        doneBytes += f.bytes;
        continue;
      }
      onProgress(
          totalBytes > 0 ? (doneBytes / totalBytes).clamp(0.0, 1.0) : null,
          f.localName);
      await _downloadFile(f, (received) {
        onProgress(
            totalBytes > 0
                ? ((doneBytes + received) / totalBytes).clamp(0.0, 1.0)
                : null,
            f.localName);
      });
      if (!await fileOk(f)) {
        throw Exception('SHA256 mismatch for ${f.localName}');
      }
      doneBytes += f.bytes;
    }
  }

  Future<void> _downloadFile(
      RemoteFile f, void Function(int received) onProgress) async {
    Object? lastError;
    // ModelScope first for GGUF files (fast in mainland China), then
    // hf-mirror, then the official HF host. Voices only exist on HF.
    final urls = [
      if (modelScopeUrl(f) != null) modelScopeUrl(f)!,
      for (final host in mirrorHosts)
        '$host/$mirrorRepo/resolve/main/${f.remotePath}',
    ];
    for (final url in urls) {
      try {
        final client = HttpClient();
        try {
          final request = await client.getUrl(Uri.parse(url));
          final response = await request.close();
          if (response.statusCode != 200) {
            throw HttpException('HTTP ${response.statusCode} from $url');
          }
          final target = File('$modelDir/${f.localName}');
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

  Future<NeuTts> openTts() async => NeuTts.open(
        backbonePath: '$modelDir/neutts-backbone-q8_0.gguf',
        decoderPath: '$modelDir/neutts-decoder-q8_0.gguf',
        dataDir: await NeuTts.bundledDataDir(),
      );

  Future<void> openVoice(NeuTts tts, VoiceDef voice) async {
    tts.voiceOpen(
      name: voice.name,
      voicePath: '$modelDir/voices/${voice.name}.mtv',
      transcript: voice.transcript,
      language: voice.language,
    );
  }

  Future<bool> checkEncoder() async =>
      modelDir != null && await fileOk(encoderFile);

  Future<void> downloadEncoder(
      void Function(double? progress, String label) onProgress) async {
    if (await checkEncoder()) return;
    await _downloadFile(encoderFile, (received) {
      onProgress((received / encoderFile.bytes).clamp(0.0, 1.0),
          encoderFile.localName);
    });
    if (!await fileOk(encoderFile)) {
      throw Exception('SHA256 mismatch for ${encoderFile.localName}');
    }
  }

  String get clonedVoicePath => '$modelDir/voices/cloned.mtv';

  /// Clones from [samples] on a worker isolate; returns warning bits.
  /// The .mtv lands at [clonedVoicePath] for later voiceOpen.
  Future<int> cloneVoice({
    required Float32List samples,
    required int sampleRate,
    required String transcript,
    required String language,
  }) async {
    final dir = modelDir!;
    final dataDir = await NeuTts.bundledDataDir();
    return Isolate.run(() {
      final tts = NeuTts.open(
        backbonePath: '$dir/neutts-backbone-q8_0.gguf',
        decoderPath: '$dir/neutts-decoder-q8_0.gguf',
        dataDir: dataDir,
      );
      try {
        return tts.createVoice(
          name: 'cloned',
          encoderPath: '$dir/${encoderFile.localName}',
          samples: samples,
          sampleRate: sampleRate,
          transcript: transcript,
          language: language,
          outVoicePath: '$dir/voices/cloned.mtv',
        );
      } finally {
        tts.close();
      }
    });
  }

  Future<SynthesisResult> synthWithWords({
    required String voiceName,
    required String voicePath,
    required String voiceTranscript,
    required String language,
    required String text,
  }) async {
    final dir = modelDir!;
    final dataDir = await NeuTts.bundledDataDir();
    return Isolate.run(() {
      final tts = NeuTts.open(
        backbonePath: '$dir/neutts-backbone-q8_0.gguf',
        decoderPath: '$dir/neutts-decoder-q8_0.gguf',
        dataDir: dataDir,
      );
      try {
        tts.voiceOpen(
          name: voiceName,
          voicePath: voicePath,
          transcript: voiceTranscript,
          language: language,
        );
        return tts.synthesizeWithWords(text,
            voice: voiceName, language: language);
      } finally {
        tts.close();
      }
    });
  }

  Future<Float32List> synthWhole(
      VoiceDef voice, String language, String text) async {
    final dir = modelDir!;
    final dataDir = await NeuTts.bundledDataDir();
    return Isolate.run(() {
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
  }
}
