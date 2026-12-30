// Download-logic tests against a local HTTP server: resume via
// Range, restart when Range is ignored, source fallback on checksum
// mismatch, truncated-body retry, and progress monotonicity.
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_neutts_example/model_defs.dart';
import 'package:flutter_neutts_example/platform_files.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory dir;
  late HttpServer server;
  late List<int> payload;
  late RemoteFile file;
  final requests = <String>[];

  // Per-test server behavior, set by each test.
  late Future<void> Function(HttpRequest req) handler;

  Future<void> serveRange(HttpRequest req, {bool honorRange = true}) async {
    final range = req.headers.value(HttpHeaders.rangeHeader);
    var start = 0;
    if (honorRange && range != null) {
      start = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(range)!.group(1)!);
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set('content-range',
          'bytes $start-${payload.length - 1}/${payload.length}');
    }
    final body = payload.sublist(start);
    req.response.contentLength = body.length;
    req.response.add(body);
    await req.response.close();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('neutts_dl_test');
    payload = List.generate(200000, (i) => (i * 31 + 7) % 256);
    file = RemoteFile(
        'x.bin', 'x.bin', sha256.convert(payload).toString(), payload.length);
    requests.clear();
    handler = (req) => serveRange(req);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) {
      requests.add(
          '${req.uri.path} range=${req.headers.value(HttpHeaders.rangeHeader)}');
      handler(req);
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  ExampleFiles filesFor(List<String> paths) {
    final files = ExampleFiles(
        urlResolver: (_) =>
            [for (final p in paths) 'http://127.0.0.1:${server.port}$p']);
    files.modelDir = dir.path;
    return files;
  }

  test('resumes from an existing .part prefix via Range', () async {
    await File('${dir.path}/x.bin.part')
        .writeAsBytes(payload.sublist(0, 120000));
    final progress = <double>[];
    await filesFor(['/a']).downloadOne(file, (p) => progress.add(p.fraction));
    expect(requests.single, contains('range=bytes=120000-'));
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
    expect(progress.first, closeTo(0.6, 0.01));
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThanOrEqualTo(progress[i - 1]));
    }
  });

  test('server ignoring Range (200) restarts cleanly, no doubled prefix',
      () async {
    handler = (req) => serveRange(req, honorRange: false);
    await File('${dir.path}/x.bin.part')
        .writeAsBytes(payload.sublist(0, 120000));
    await filesFor(['/a']).downloadOne(file, (_) {});
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
  });

  test('checksum mismatch deletes .part and falls back to next source',
      () async {
    handler = (req) async {
      if (req.uri.path == '/bad') {
        final wrong = Uint8List.fromList(payload)..[0] ^= 0xff;
        req.response.contentLength = wrong.length;
        req.response.add(wrong);
        await req.response.close();
      } else {
        await serveRange(req);
      }
    };
    await filesFor(['/bad', '/good']).downloadOne(file, (_) {});
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
    // The bad source was tried once; its poisoned bytes were not
    // resumed from (the good source got a full request).
    expect(requests.where((r) => r.startsWith('/good')).single,
        contains('range=null'));
  });

  test('truncated body keeps .part and resumes on the next attempt', () async {
    var first = true;
    handler = (req) async {
      if (first) {
        first = false;
        // Send half the file (chunked, no length promise) and close:
        // the client must notice the short body, keep the prefix and
        // resume instead of installing a truncated file.
        req.response.add(payload.sublist(0, 100000));
        await req.response.close();
      } else {
        await serveRange(req);
      }
    };
    await filesFor(['/a']).downloadOne(file, (_) {});
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
    expect(requests.length, 2);
    expect(requests[1], contains('range=bytes=100000-'));
  });

  test('complete .part from a crashed run verifies without downloading',
      () async {
    await File('${dir.path}/x.bin.part').writeAsBytes(payload);
    await filesFor(['/a']).downloadOne(file, (_) {});
    expect(requests, isEmpty);
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
  });

  test('corrupt existing file is re-downloaded, verified file is not',
      () async {
    await File('${dir.path}/x.bin').writeAsBytes([1, 2, 3]);
    await filesFor(['/a']).downloadOne(file, (_) {});
    expect(await File('${dir.path}/x.bin').readAsBytes(), payload);
    requests.clear();
    await filesFor(['/a']).downloadOne(file, (_) {});
    expect(requests, isEmpty);
  });

  test('concurrent calls share one transfer', () async {
    final files = filesFor(['/a']);
    await Future.wait([
      files.downloadOne(file, (_) {}),
      files.downloadOne(file, (_) {}),
      files.downloadOne(file, (_) {}),
    ]);
    expect(requests.length, 1);
  });

  test('all sources failing throws DownloadFailure and keeps .part', () async {
    handler = (req) async {
      req.response.statusCode = HttpStatus.internalServerError;
      await req.response.close();
    };
    await File('${dir.path}/x.bin.part')
        .writeAsBytes(payload.sublist(0, 50000));
    await expectLater(filesFor(['/a']).downloadOne(file, (_) {}),
        throwsA(isA<DownloadFailure>()));
    // 2 rounds over the single source.
    expect(requests.length, 2);
    expect(await File('${dir.path}/x.bin.part').length(), 50000);
    expect(await File('${dir.path}/x.bin').exists(), isFalse);
  });
}
