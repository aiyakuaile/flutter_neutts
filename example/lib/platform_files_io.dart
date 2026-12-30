// Native file handling for the example: model download to disk with
// resume, per-source retry and SHA256 verification, and whole-utterance
// synthesis on a worker isolate.
//
// Download contract (per file):
// - Bytes land in "<name>.part" first; the final name only appears
//   after length + SHA256 verification, so a partial/corrupt file is
//   never mistaken for a downloaded one.
// - ".part" is kept across failures and app restarts; the next attempt
//   resumes with an HTTP Range request. Sources serve byte-identical
//   files (same pinned SHA256), so resuming from a different source
//   than the one that produced the prefix is safe; a server that
//   ignores Range (200 instead of 206) restarts the file cleanly.
// - Every source is tried, then the whole list is retried once more
//   with backoff. A checksum mismatch deletes ".part" (poisoned
//   prefix) and moves to the next source instead of failing the user.
// - Connect/header/stall timeouts bound every attempt; progress is
//   this file's own received/total, monotonic within an attempt and
//   across resumes (a restart-from-zero is reported via the note so
//   the UI can hold its high-water mark instead of jumping back).
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_neutts/flutter_neutts.dart';
import 'package:path_provider/path_provider.dart';

import 'model_defs.dart';

class ExampleFiles {
  ExampleFiles({this.urlResolver});

  String? modelDir;

  /// Test hook: override the source URL list per file. Production
  /// uses ModelScope/hf-mirror/huggingface.co (see _downloadVerified).
  final List<String> Function(RemoteFile f)? urlResolver;

  /// In-flight downloads by localName, so a row button, "download all"
  /// and synthesis asking for the same file share one transfer (two
  /// writers on one ".part" would corrupt it and fight over progress).
  final Map<String, _InFlight> _inFlight = {};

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

  /// True only for a complete, SHA256-verified file. Missing, empty,
  /// truncated and unreadable files are all "not downloaded".
  Future<bool> fileOk(RemoteFile f) async {
    try {
      final file = File('$modelDir/${f.localName}');
      if (!await file.exists()) return false;
      if (await file.length() != f.bytes) return false;
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString() == f.sha256;
    } on FileSystemException {
      return false;
    }
  }

  Future<bool> checkFile(RemoteFile f) async =>
      modelDir != null && await fileOk(f);

  /// Downloads one file (resuming any ".part"), verifying SHA256
  /// before it becomes visible under its final name. Concurrent calls
  /// for the same file join the same transfer; every caller's
  /// [onProgress] receives this file's own progress.
  Future<void> downloadOne(RemoteFile f, DlProgressCallback onProgress) {
    final existing = _inFlight[f.localName];
    if (existing != null) {
      existing.listeners.add(onProgress);
      onProgress(existing.last);
      return existing.future;
    }
    final flight = _InFlight([onProgress]);
    _inFlight[f.localName] = flight;
    flight.future = _downloadVerified(f, (p) {
      flight.last = p;
      for (final listener in List.of(flight.listeners)) {
        listener(p);
      }
    }).whenComplete(() => _inFlight.remove(f.localName));
    return flight.future;
  }

  Future<void> _downloadVerified(
      RemoteFile f, DlProgressCallback onProgress) async {
    if (await fileOk(f)) {
      onProgress(const DlProgress(1, '已下载，校验通过'));
      return;
    }
    // ModelScope first for GGUF files (fast in mainland China), then
    // hf-mirror, then the official HF host. Voices only exist on HF.
    final urls = urlResolver?.call(f) ??
        [
          if (modelScopeUrl(f) != null) modelScopeUrl(f)!,
          for (final host in mirrorHosts)
            '$host/$mirrorRepo/resolve/main/${f.remotePath}',
        ];
    final failures = <String>[];
    // Two rounds over all sources: a transient failure on the best
    // source should not permanently demote the download to a slower
    // one, and resume makes re-trying cheap.
    for (var round = 0; round < 2; round++) {
      for (final url in urls) {
        final host = Uri.parse(url).host;
        try {
          await _attempt(f, url, host, onProgress,
              retrying: failures.isNotEmpty);
          onProgress(const DlProgress(1, '已下载，校验通过'));
          return;
        } catch (e) {
          failures.add('$host：${_describe(e)}');
          onProgress(DlProgress(_partFraction(f), '源 $host 失败，正在换源重试…'));
        }
        // Backoff between attempts (not after the very last one).
        final isLast = round == 1 && url == urls.last;
        if (!isLast) {
          await Future<void>.delayed(
              Duration(milliseconds: 800 * (failures.length.clamp(1, 4))));
        }
      }
    }
    throw DownloadFailure(f.localName, failures);
  }

  double _partFraction(RemoteFile f) {
    try {
      final part = File('$modelDir/${f.localName}.part');
      if (!part.existsSync() || f.bytes == 0) return 0;
      return (part.lengthSync() / f.bytes).clamp(0.0, 1.0);
    } on FileSystemException {
      return 0;
    }
  }

  String _describe(Object e) {
    if (e is TimeoutException) return '超时（${e.message ?? '无响应'}）';
    if (e is HttpException) return e.message;
    if (e is SocketException) return '网络错误（${e.message}）';
    if (e is FileSystemException) return '写文件失败（${e.message}）';
    return '$e';
  }

  /// One attempt against one source. On success the verified file is
  /// in place; on failure ".part" keeps whatever prefix is resumable
  /// (deleted only when its content is provably wrong).
  Future<void> _attempt(
      RemoteFile f, String url, String host, DlProgressCallback onProgress,
      {required bool retrying}) async {
    final target = File('$modelDir/${f.localName}');
    await target.parent.create(recursive: true);
    final part = File('${target.path}.part');

    var existing = await part.exists() ? await part.length() : 0;
    if (existing > f.bytes) {
      await part.delete();
      existing = 0;
    }
    if (existing == f.bytes && existing > 0) {
      // A previous run downloaded everything but died before/while
      // verifying. Verify the part instead of re-downloading.
      onProgress(const DlProgress(1, '校验已下载文件…'));
      if (await _partOk(f, part)) {
        await _install(part, target);
        return;
      }
      await part.delete();
      existing = 0;
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..idleTimeout = const Duration(seconds: 30)
      ..userAgent = 'flutter_neutts-example'
      ..autoUncompress = false;
    IOSink? sink;
    try {
      final request = await client.getUrl(Uri.parse(url)).timeout(
          const Duration(seconds: 20),
          onTimeout: () => throw TimeoutException('连接 $host'));
      // Identity encoding: Range offsets and Content-Length must refer
      // to the file bytes themselves, not a gzip stream.
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (existing > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
      }
      final response = await request.close().timeout(
          const Duration(seconds: 30),
          onTimeout: () => throw TimeoutException('等待 $host 响应'));

      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
          existing > 0) {
        // Server's file is shorter than our prefix: prefix is bogus.
        await response.drain<void>().catchError((_) {});
        await part.delete();
        throw HttpException('源文件与本地残片不匹配，已清除残片');
      }
      final resumed =
          existing > 0 && response.statusCode == HttpStatus.partialContent;
      if (existing > 0 && response.statusCode == HttpStatus.ok) {
        // Server ignored Range: restart from zero rather than append
        // a second copy of the prefix. The UI holds its high-water
        // mark and shows the note, so the bar does not jump back.
        existing = 0;
        onProgress(DlProgress(0, '源 $host 不支持续传，从头下载…'));
      } else if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        await response.drain<void>().catchError((_) {});
        throw HttpException('HTTP ${response.statusCode}');
      }
      if (resumed) {
        final range = response.headers.value('content-range') ?? '';
        final start = int.tryParse(
            RegExp(r'bytes (\d+)-').firstMatch(range)?.group(1) ?? '');
        if (start != existing) {
          await response.drain<void>().catchError((_) {});
          throw HttpException('续传位置不匹配（$range）');
        }
      }
      final expectedRemaining = f.bytes - existing;
      if (response.contentLength != -1 &&
          response.contentLength != expectedRemaining) {
        await response.drain<void>().catchError((_) {});
        throw HttpException(
            '源文件大小不符（${response.contentLength} ≠ $expectedRemaining）');
      }

      onProgress(DlProgress(
        f.bytes == 0 ? 0 : existing / f.bytes,
        existing > 0
            ? '断点续传中（$host，已下 ${(existing / f.bytes * 100).toStringAsFixed(0)}%）…'
            : (retrying ? '换源重试中（$host）…' : '下载中（$host）…'),
      ));
      final out =
          part.openWrite(mode: existing > 0 ? FileMode.append : FileMode.write);
      sink = out;
      var received = existing;
      // Stream.timeout is a stall detector: it fires when no chunk
      // arrives for 30 s, however long the whole transfer takes.
      await for (final chunk in response.timeout(const Duration(seconds: 30),
          onTimeout: (sinkCtrl) {
        sinkCtrl.addError(TimeoutException('下载停滞（$host 30 秒无数据）'));
        sinkCtrl.close();
      })) {
        if (received + chunk.length > f.bytes) {
          // More bytes than the pinned file: content is wrong, and
          // the prefix cannot be trusted for resume either.
          await out.close();
          sink = null;
          await part.delete();
          throw HttpException('源返回数据超出文件大小，已清除残片');
        }
        out.add(chunk);
        received += chunk.length;
        onProgress(DlProgress(f.bytes == 0 ? 0 : received / f.bytes, null));
      }
      await out.flush();
      await out.close();
      sink = null;
      if (received != f.bytes) {
        throw HttpException('连接提前结束（$received/${f.bytes} 字节，残片保留可续传）');
      }
    } finally {
      // Close the sink before any next attempt touches ".part"
      // (an open handle blocks truncation/rename on Windows), and
      // force-close the client so a stalled socket cannot linger.
      try {
        await sink?.close();
      } catch (_) {}
      client.close(force: true);
    }

    onProgress(const DlProgress(1, '校验 SHA256…'));
    if (!await _partOk(f, part)) {
      await part.delete();
      throw HttpException('SHA256 校验不符，已清除残片换源重下');
    }
    await _install(part, target);
  }

  Future<bool> _partOk(RemoteFile f, File part) async {
    try {
      if (await part.length() != f.bytes) return false;
      final digest = await sha256.bind(part.openRead()).first;
      return digest.toString() == f.sha256;
    } on FileSystemException {
      return false;
    }
  }

  /// Moves the verified ".part" into place. Deletes an existing
  /// (necessarily unverified, or we would not be downloading) target
  /// first: rename-over-existing is not portable to Windows.
  Future<void> _install(File part, File target) async {
    if (await target.exists()) await target.delete();
    await part.rename(target.path);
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

class _InFlight {
  _InFlight(this.listeners);
  final List<DlProgressCallback> listeners;
  DlProgress last = const DlProgress(0);
  late Future<void> future;
}
