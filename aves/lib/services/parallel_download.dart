import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

/// Resumable file downloader that uses parallel HTTP range requests for large
/// files and falls back to a single stream when the server lacks range support.
class ParallelDownload {
  static const userAgent = 'Aves-AI/1.17 Android';
  static const minimumParallelBytes = 1024 * 1024;

  static Future<void> fetch({
    required Uri uri,
    required File dest,
    required int expectedBytes,
    required void Function(double progress) onProgress,
    int connections = 4,
  }) async {
    final part = File('${dest.path}.part');
    final existing = part.existsSync() ? part.lengthSync() : 0;
    if (expectedBytes > 0 && existing > expectedBytes) {
      await part.delete();
    } else if (expectedBytes > 0 && existing == expectedBytes) {
      await _finish(part, dest);
      onProgress(1);
      return;
    }

    final parallel =
        expectedBytes >= minimumParallelBytes &&
        connections > 1 &&
        await _supportsRanges(uri, expectedBytes);
    try {
      if (parallel) {
        await _fetchParallel(
          uri: uri,
          part: part,
          total: expectedBytes,
          onProgress: onProgress,
          connections: connections,
        );
      } else {
        await _fetchSequential(
          uri: uri,
          part: part,
          expectedBytes: expectedBytes,
          onProgress: onProgress,
        );
      }
      final size = part.lengthSync();
      if (expectedBytes > 0 && size != expectedBytes) {
        throw ParallelDownloadException('下载不完整：$size / $expectedBytes 字节');
      }
      await _finish(part, dest);
      onProgress(1);
    } catch (error) {
      if (error is ParallelDownloadException) rethrow;
      throw ParallelDownloadException('下载中断：$error');
    }
  }

  static Future<void> _finish(File part, File dest) async {
    if (dest.existsSync()) await dest.delete();
    await part.rename(dest.path);
  }

  static Map<String, String> _headers([String? range]) => {
    'User-Agent': userAgent,
    'Accept': 'application/octet-stream',
    if (range != null) 'Range': range,
  };

  static Future<bool> _supportsRanges(Uri uri, int expectedBytes) async {
    final client = http.Client();
    try {
      final request = http.Request('GET', uri)
        ..headers.addAll(_headers('bytes=0-0'));
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      final bytes = _parseContentRange(response.headers['content-range']);
      final supported =
          response.statusCode == 206 &&
          bytes != null &&
          (expectedBytes <= 0 || bytes.$3 == expectedBytes);
      final subscription = response.stream.listen((_) {}, onError: (_) {});
      await subscription.cancel();
      return supported;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  static Future<void> _fetchParallel({
    required Uri uri,
    required File part,
    required int total,
    required void Function(double progress) onProgress,
    required int connections,
  }) async {
    final chunksDir = Directory('${part.path}.chunks');
    await chunksDir.create(recursive: true);
    final count = math.min(connections, total);
    final chunkSize = (total / count).ceil();
    final chunks = List.generate(
      count,
      (index) => File('${chunksDir.path}/$index.part'),
    );
    var completed = 0;
    for (final chunk in chunks) {
      if (chunk.existsSync()) completed += chunk.lengthSync();
    }
    if (completed > total) {
      await chunksDir.delete(recursive: true);
      await chunksDir.create(recursive: true);
      completed = 0;
    }
    onProgress((completed / total).clamp(0.0, 1.0).toDouble());

    final errors = <Object>[];
    await Future.wait([
      for (var index = 0; index < count; index++)
        () async {
          final start = index * chunkSize;
          final end = math.min(total, start + chunkSize) - 1;
          final expected = end - start + 1;
          try {
            await _fetchChunk(
              client: http.Client(),
              uri: uri,
              chunk: chunks[index],
              start: start,
              end: end,
              expected: expected,
              onBytes: (bytes) {
                completed += bytes;
                onProgress((completed / total).clamp(0.0, 1.0).toDouble());
              },
            );
          } catch (error) {
            errors.add(error);
          }
        }(),
    ]);
    if (errors.isNotEmpty) {
      throw ParallelDownloadException('${errors.first}');
    }
    for (var index = 0; index < chunks.length; index++) {
      final expected = math.min(chunkSize, total - index * chunkSize);
      final chunk = chunks[index];
      if (!chunk.existsSync() || chunk.lengthSync() != expected) {
        throw const ParallelDownloadException('分块下载结果不完整');
      }
    }

    if (part.existsSync()) await part.delete();
    final sink = part.openWrite(mode: FileMode.write);
    try {
      for (final chunk in chunks) {
        await sink.addStream(chunk.openRead());
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (await chunksDir.exists()) await chunksDir.delete(recursive: true);
  }

  static Future<void> _fetchChunk({
    required http.Client client,
    required Uri uri,
    required File chunk,
    required int start,
    required int end,
    required int expected,
    required void Function(int bytes) onBytes,
  }) async {
    try {
      var have = chunk.existsSync() ? chunk.lengthSync() : 0;
      if (have > expected) {
        await chunk.delete();
        have = 0;
      }
      if (have == expected) return;
      final request = http.Request('GET', uri)
        ..headers.addAll(_headers('bytes=${start + have}-$end'));
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 60));
      if (response.statusCode != 206) {
        throw ParallelDownloadException(
          '服务器不支持分块续传：HTTP ${response.statusCode}',
        );
      }
      final range = _parseContentRange(response.headers['content-range']);
      if (range == null || range.$1 != start + have || range.$2 != end) {
        throw const ParallelDownloadException('服务器返回了错误的下载区间');
      }
      final sink = chunk.openWrite(
        mode: have > 0 ? FileMode.append : FileMode.write,
      );
      try {
        await for (final data in response.stream.timeout(
          const Duration(seconds: 90),
        )) {
          sink.add(data);
          have += data.length;
          onBytes(data.length);
          if (have > expected) {
            throw const ParallelDownloadException('分块数据超过预期长度');
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      if (have != expected) {
        throw ParallelDownloadException('分块不完整：$have / $expected 字节');
      }
    } finally {
      client.close();
    }
  }

  static Future<void> _fetchSequential({
    required Uri uri,
    required File part,
    required int expectedBytes,
    required void Function(double progress) onProgress,
  }) async {
    final client = http.Client();
    try {
      var already = part.existsSync() ? part.lengthSync() : 0;
      final request = http.Request('GET', uri)
        ..headers.addAll(_headers(already > 0 ? 'bytes=$already-' : null));
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 60));
      final contentType = response.headers['content-type'] ?? '';
      if (contentType.contains('text/html')) {
        throw const ParallelDownloadException('下载地址返回了网页而不是模型文件');
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw ParallelDownloadException('下载失败：HTTP ${response.statusCode}');
      }
      final resumed = response.statusCode == 206 && already > 0;
      if (!resumed) already = 0;
      final total = expectedBytes > 0
          ? expectedBytes
          : (response.contentLength ?? 0) + already;
      var done = already;
      final sink = part.openWrite(
        mode: resumed ? FileMode.append : FileMode.write,
      );
      try {
        await for (final data in response.stream.timeout(
          const Duration(seconds: 90),
        )) {
          sink.add(data);
          done += data.length;
          if (total > 0) {
            onProgress((done / total).clamp(0.0, 1.0).toDouble());
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
    } finally {
      client.close();
    }
  }

  static (int, int, int)? _parseContentRange(String? value) {
    if (value == null) return null;
    final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$')
        .firstMatch(value.trim());
    if (match == null) return null;
    return (
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
    );
  }
}

class ParallelDownloadException implements Exception {
  final String message;
  const ParallelDownloadException(this.message);

  @override
  String toString() => message;
}
