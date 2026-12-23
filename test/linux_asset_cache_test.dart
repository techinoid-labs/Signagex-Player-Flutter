import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:digital_signage/services/linux_asset_cache.dart';
void main() {
  test('concurrent fetches share a transfer and a cached file works offline', () async {
    final directory=await Directory.systemTemp.createTemp('signagex-cache-test-');
    final server=await HttpServer.bind(InternetAddress.loopbackIPv4,0);
    var requests=0;
    server.listen((request) async { requests++; request.response.add([1,2,3,4]); await request.response.close(); });
    try {
      final cache=LinuxAssetCache(directory:directory,maxBytes:100);
      final url='http://127.0.0.1:${server.port}/test.png';
      final paths=await Future.wait([cache.fetch(url),cache.fetch(url)]);
      expect(paths[0],paths[1]); expect(requests,1);
      await server.close(force:true);
      expect(await cache.fetch(url),paths[0]);
      expect(await File(paths[0]!).readAsBytes(),[1,2,3,4]);
    } finally { await server.close(force:true); await directory.delete(recursive:true); }
  });
  test('oversized media does not leave a usable partial file', () async {
    final directory=await Directory.systemTemp.createTemp('signagex-cache-test-');
    final server=await HttpServer.bind(InternetAddress.loopbackIPv4,0);
    server.listen((request) async { request.response.add(List.filled(20,1)); await request.response.close(); });
    try {
      final cache=LinuxAssetCache(directory:directory,maxBytes:10);
      await expectLater(cache.fetch('http://127.0.0.1:${server.port}/test.png'),throwsStateError);
      expect(await directory.list().toList(),isEmpty);
    } finally { await server.close(force:true); await directory.delete(recursive:true); }
  });
  test('same basename URLs stay distinct and corrupted bytes are fetched again', () async {
    final directory = await Directory.systemTemp.createTemp('signagex-integrity-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response.add(request.uri.path.startsWith('/a/') ? [1, 2] : [3, 4]);
      await request.response.close();
    });
    try {
      final cache = LinuxAssetCache(directory: directory, maxBytes: 100);
      final first = 'http://127.0.0.1:${server.port}/a/video.mp4';
      final second = 'http://127.0.0.1:${server.port}/b/video.mp4';
      final a = await cache.fetch(first);
      final b = await cache.fetch(second);
      expect(a, isNot(b));
      await File(a!).writeAsBytes([9, 9]); // same length, wrong digest
      expect(await cache.fetch(first), a);
      expect(await File(a).readAsBytes(), [1, 2]);
      expect(requests, 3);
      await cache.retain({first});
      expect(await File(a).exists(), isTrue);
      expect(await File('$a.json').exists(), isTrue);
      expect(await File(b!).exists(), isFalse);
    } finally { await server.close(force: true); await directory.delete(recursive: true); }
  });
  test('publication refreshes reused URL; failed refresh keeps the last complete bytes', () async {
    final directory = await Directory.systemTemp.createTemp('signagex-refresh-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var content = [1, 2];
    var fail = false;
    server.listen((request) async {
      request.response.statusCode = fail ? 503 : 200;
      request.response.add(content);
      await request.response.close();
    });
    try {
      final cache = LinuxAssetCache(directory: directory, maxBytes: 100);
      final url = 'http://127.0.0.1:${server.port}/video.mp4';
      final path = (await cache.fetch(url))!;
      content = [3, 4];
      await cache.fetch(url, refresh: true);
      expect(await File(path).readAsBytes(), [3, 4]);
      fail = true;
      await expectLater(cache.fetch(url, refresh: true), throwsStateError);
      expect(await cache.fetch(url), path);
      expect(await File(path).readAsBytes(), [3, 4]);
      expect((await directory.list().toList()).any((f) => f.path.endsWith('.part')), isFalse);
    } finally { await server.close(force: true); await directory.delete(recursive: true); }
  });
  test('a new publication reuses an unchanged file without a transfer, and ready() never downloads', () async {
    final directory = await Directory.systemTemp.createTemp('signagex-reuse-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var tag = '"v1"';
    var content = [1, 2, 3];
    var bodies = 0;
    server.listen((request) async {
      request.response.headers.set(HttpHeaders.etagHeader, tag);
      if (request.headers.value(HttpHeaders.ifNoneMatchHeader) == tag) {
        request.response.statusCode = HttpStatus.notModified;
      } else {
        bodies++;
        request.response.add(content);
      }
      await request.response.close();
    });
    try {
      final cache = LinuxAssetCache(directory: directory, maxBytes: 100);
      final url = 'http://127.0.0.1:${server.port}/brightsign.mp4';
      // nothing saved yet: ready() answers null and transfers nothing
      expect(await cache.ready(url, revision: 'r1'), isNull);
      expect(bodies, 0);
      final first = (await cache.fetch(url, revision: 'r1'))!;
      expect(bodies, 1);
      // the next publish (new revision) of the same unchanged file: no bytes sent
      final second = await cache.ready(url, revision: 'r2');
      expect(second, isNotNull);
      expect(second, isNot(first)); // its own copy: the playing file is never touched
      expect(await File(second!).readAsBytes(), [1, 2, 3]);
      expect(bodies, 1);
      // and it is now this publication's verified entry, offline too
      expect(await cache.fetch(url, revision: 'r2'), second);
      // the file changed on the server: ready() says a download is needed, fetch gets new bytes
      tag = '"v2"';
      content = [4, 5, 6];
      expect(await cache.ready(url, revision: 'r3'), isNull);
      final third = (await cache.fetch(url, revision: 'r3'))!;
      expect(await File(third).readAsBytes(), [4, 5, 6]);
      expect(await File(first).readAsBytes(), [1, 2, 3]);
      expect((await directory.list().toList()).any((f) => f.path.endsWith('.part')), isFalse);
    } finally { await server.close(force: true); await directory.delete(recursive: true); }
  });
  test('gzip transfer length is checked in the saved representation', () async {
    final directory = await Directory.systemTemp.createTemp('signagex-gzip-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final payload = List.filled(1000, 42);
    server.listen((request) async {
      final wire = gzip.encode(payload);
      request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
      request.response.contentLength = wire.length;
      request.response.add(wire);
      await request.response.close();
    });
    try {
      final cache = LinuxAssetCache(directory: directory, maxBytes: 2000);
      final path = await cache.fetch('http://127.0.0.1:${server.port}/compressed.bin');
      expect(await File(path!).readAsBytes(), payload);
    } finally { await server.close(force: true); await directory.delete(recursive: true); }
  });
  test('publication identity refreshes a reused URL while restart works offline', () async {
    final directory = await Directory.systemTemp.createTemp('signagex-publication-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var payload = [1, 2];
    var requests = 0;
    server.listen((request) async {
      requests++;
      request.response.add(payload);
      await request.response.close();
    });
    try {
      final cache = LinuxAssetCache(directory: directory, maxBytes: 100);
      final url = 'http://127.0.0.1:${server.port}/reused.mp4';
      final first = (await cache.fetch(url, revision: 'publish-1'))!;
      payload = [3, 4];
      final second = (await cache.fetch(url, revision: 'publish-2'))!;
      expect(first, isNot(second));
      expect(await File(first).readAsBytes(), [1, 2]);
      expect(await File(second).readAsBytes(), [3, 4]);
      expect(requests, 2);
      await server.close(force: true);
      final restarted = LinuxAssetCache(directory: directory, maxBytes: 100);
      expect(await restarted.fetch(url, revision: 'publish-2'), second);
    } finally { await server.close(force: true); await directory.delete(recursive: true); }
  });

}
