import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'linux_configuration.dart';

/// A file is playable only after its complete transfer and integrity record
/// have been atomically committed. Legacy basename downloads are not trusted.
class LinuxAssetCache {
  static final instance = LinuxAssetCache();
  static final media = LinuxAssetCache(directory: Directory(
      '${Platform.environment['HOME']}/.local/share/signagex-player/media-cache'));
  LinuxAssetCache({this.directory, this.maxBytes = 2 * 1024 * 1024 * 1024});
  final Directory? directory;
  final int maxBytes;
  final Map<String, Future<String?>> _pending = {};
  Future<void> _operations = Future.value();

  Directory get _root => directory ?? Directory(
      '${Platform.environment['HOME']}/.local/share/signagex-player/trigger-cache');

  String _name(String url, [String revision = '']) {
    final extension = RegExp(r'\.([a-zA-Z0-9]{1,8})$')
        .firstMatch(Uri.parse(url).path)?[1] ?? 'media';
    return '${sha256.convert(utf8.encode(revision.isEmpty ? url : '$revision\n$url'))}.$extension';
  }

  Future<T> _exclusive<T>(Future<T> Function() action) {
    final result = _operations.then((_) => action());
    _operations = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

  Future<void> retain(Set<String> urls) => _exclusive(() async {
    final root = _root;
    if (!await root.exists()) return;
    final names = urls.expand((url) => [_name(url), '${_name(url)}.json']).toSet();
    await for (final entry in root.list()) {
      if (entry is File && !names.contains(entry.uri.pathSegments.last)) {
        await entry.delete();
      }
    }
  });

  /// A new publication can request a fresh transfer even if its URL is reused.
  /// Failed refreshes preserve the previous bytes but never acknowledge them as
  /// the new content. Normal offline reads verify the saved digest first.
  Future<String?> fetch(String url, {bool refresh = false, String revision = '',
      void Function(int received, int total)? onProgress}) =>
      _queue(url, refresh, revision, onProgress, true);

  /// The local file for this publication if it needs no transfer: already
  /// saved, or saved for an earlier publication and unchanged on the server
  /// (answered 304). Null when bytes would have to be downloaded, so the
  /// player can decide whether to show the download screen at all.
  Future<String?> ready(String url, {String revision = ''}) =>
      _queue(url, false, revision, null, false);

  Future<String?> _queue(String url, bool refresh, String revision,
      void Function(int received, int total)? onProgress, bool transfer) {
    final key = '$transfer:$refresh:$revision:$url';
    final existing = _pending[key];
    if (existing != null) return existing;
    final future = _exclusive(() => _fetch(url, refresh, onProgress, revision, transfer));
    _pending[key] = future;
    future.then<void>((_) { _pending.remove(key); },
        onError: (Object _, StackTrace __) { _pending.remove(key); });
    return future;
  }

  Future<bool> _valid(File file, File metadata, String url, String revision) async {
    try {
      final record = jsonDecode(await metadata.readAsString()) as Map;
      if (record['url'] != url || (record['revision'] ?? '') != revision || record['size'] != await file.length() ||
          record['size'] == 0) return false;
      return record['sha256'] == (await sha256.bind(file.openRead()).first).toString();
    } catch (_) { return false; }
  }

  /// A verified copy of the same URL saved for another publication, with its
  /// record (for the ETag and Last-Modified the server gave then).
  Future<(File, Map)?> _earlier(Directory root, String url, File exclude) async {
    if (!await root.exists()) return null;
    await for (final entry in root.list()) {
      if (entry is! File || !entry.path.endsWith('.json')) continue;
      final file = File(entry.path.substring(0, entry.path.length - 5));
      if (file.path == exclude.path) continue;
      try {
        final record = jsonDecode(await entry.readAsString()) as Map;
        if (record['url'] != url) continue;
        if (record['etag'] == null && record['lastModified'] == null) continue;
        if (await _valid(file, entry, url, (record['revision'] ?? '').toString())) return (file, record);
      } catch (_) {}
    }
    return null;
  }

  Future<String?> _fetch(String url, bool refresh,
      void Function(int received, int total)? onProgress, String revision,
      [bool transfer = true]) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !['https', 'http'].contains(uri.scheme)) return url;
    final root = _root;
    await root.create(recursive: true);
    final file = File('${root.path}/${_name(url, revision)}');
    final metadata = File('${file.path}.json');
    if (!refresh && await _valid(file, metadata, url, revision)) return file.path;
    // Every publish gets its own cache entry (a reused URL must never overwrite
    // a playing file), so the same unchanged file was downloaded again on every
    // publish and the screen showed Downloading meanwhile, also when a Photo
    // Wall handed the screen back. An earlier verified copy is reused when the
    // server confirms it is unchanged.
    final earlier = refresh ? null : await _earlier(root, url, file);
    if (!transfer && earlier == null) return null;
    if (!await LinuxConfiguration.instance
        .allowsDownload(checkInterval: false, destination: url)) return null;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
    final temporary = File('${file.path}.part');
    final record = File('${metadata.path}.part');
    IOSink? sink;
    try {
      final request = await client.getUrl(uri);
      if (earlier != null) {
        final etag = earlier.$2['etag'];
        final modified = earlier.$2['lastModified'];
        if (etag is String && etag.isNotEmpty) request.headers.set(HttpHeaders.ifNoneMatchHeader, etag);
        if (modified is String && modified.isNotEmpty) request.headers.set(HttpHeaders.ifModifiedSinceHeader, modified);
      }
      final response = await request.close().timeout(const Duration(seconds: 30));
      if (response.statusCode == 304 && earlier != null) {
        await response.drain<void>();
        // Unchanged: a copy under this publication's own name (the earlier
        // one may still be playing), with a record naming this publication.
        await earlier.$1.copy(temporary.path);
        await record.writeAsString(jsonEncode({
          ...earlier.$2, 'revision': revision,
        }), flush: true);
        await temporary.rename(file.path);
        await record.rename(metadata.path);
        return file.path;
      }
      if (!transfer) return null;
      if (response.statusCode != 200) throw StateError('Media HTTP ${response.statusCode}');
      // HttpClient reports the wire length even when it transparently
      // decompresses gzip. Compare only lengths in the representation we save.
      final expected = response.compressionState == HttpClientResponseCompressionState.decompressed
          ? -1 : response.contentLength;
      if (expected > maxBytes) throw StateError('Asset exceeds cache size limit');
      var bytes = 0;
      await for (final entry in root.list()) {
        if (entry is File) bytes += await entry.length();
      }
      final reservation = expected > 0 ? expected : maxBytes;
      if (bytes + reservation > 4 * 1024 * 1024 * 1024) {
        throw StateError('Media cache limit reached; remove unused content');
      }
      final disk = (await LinuxConfiguration.runCommand('df', ['-Pk', root.path]))
          .trim().split('\n').last.trim().split(RegExp(r'\s+'));
      if (int.parse(disk[3]) * 1024 < reservation + 512 * 1024 * 1024) {
        throw StateError('Insufficient space for media');
      }
      sink = temporary.openWrite();
      var total = 0;
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        total += chunk.length;
        if (total > maxBytes) throw StateError('Asset exceeds cache size limit');
        sink.add(chunk);
        onProgress?.call(total, expected);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (total == 0 || (expected >= 0 && total != expected)) {
        throw StateError('Incomplete media transfer');
      }
      final digest = (await sha256.bind(temporary.openRead()).first).toString();
      await record.writeAsString(jsonEncode({
        'url': url, 'revision': revision, 'size': total, 'sha256': digest,
        if (response.headers.value(HttpHeaders.etagHeader) != null)
          'etag': response.headers.value(HttpHeaders.etagHeader),
        if (response.headers.value(HttpHeaders.lastModifiedHeader) != null)
          'lastModified': response.headers.value(HttpHeaders.lastModifiedHeader),
      }), flush: true);
      await temporary.rename(file.path);
      await record.rename(metadata.path);
      return file.path;
    } finally {
      client.close(force: true);
      await sink?.close();
      if (await temporary.exists()) await temporary.delete();
      if (await record.exists()) await record.delete();
    }
  }
}
