import 'dart:io';

import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/props.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

/// WD14 inference on the phone.
///
/// The 356 MB model is downloaded once directly from a pinned public model
/// revision and kept in app-private storage. A computer is not involved.
/// Thumbnails are then decoded and scored locally; no photo bytes leave the
/// phone.
class OnDeviceWd14Tagger {
  static const channel = MethodChannel('deckers.thibault/aves/wd14');

  static const modelFile = 'model.onnx';
  static const tagsFile = 'selected_tags.csv';
  static const _modelRepo = 'SmilingWolf/wd-v1-4-vit-tagger-v2';
  static const _modelCommit = '1f3f3e8ae769634e31e1ef696df11ec37493e4f2';
  static const _modelBytes = 373287959;
  static const _tagsBytes = 253906;

  static const _modelSources = [
    'https://hf-mirror.com/$_modelRepo/resolve/$_modelCommit/model.onnx?download=true',
    'https://huggingface.co/$_modelRepo/resolve/$_modelCommit/model.onnx?download=true',
  ];
  static const _tagsSources = [
    'https://hf-mirror.com/$_modelRepo/resolve/$_modelCommit/selected_tags.csv?download=true',
    'https://huggingface.co/$_modelRepo/resolve/$_modelCommit/selected_tags.csv?download=true',
  ];

  static const characterReviewThreshold = 0.5;
  static const characterPublishThreshold = 0.7;
  static const maxCharacters = 3;
  static const maxGeneralTags = 25;

  static bool _loaded = false;
  static int _tagCount = 0;
  static String _backend = 'CPU';

  static bool get isLoaded => _loaded;
  static int get tagCount => _tagCount;
  static String get backend => _backend;

  static Future<String?> modelDir() async {
    try {
      return await channel.invokeMethod<String>('dir');
    } catch (_) {
      return null;
    }
  }

  static Future<bool> isInstalled() async {
    try {
      final status = await channel.invokeMapMethod<String, dynamic>('status');
      return status?['installed'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> load() async {
    try {
      final result = await channel.invokeMapMethod<String, dynamic>('load');
      _loaded = result?['ok'] == true;
      _tagCount = (result?['tags'] as num?)?.toInt() ?? 0;
      _backend = '${result?['backend'] ?? 'CPU'}';
      return _loaded;
    } catch (_) {
      _loaded = false;
      _tagCount = 0;
      _backend = 'CPU';
      return false;
    }
  }

  static Future<void> unload() async {
    try {
      await channel.invokeMethod<void>('unload');
    } catch (_) {
      // Native handler may not exist in an older build.
    }
    _loaded = false;
    _tagCount = 0;
    _backend = 'CPU';
  }

  /// Downloads the pinned public model and label table, then loads them.
  static Future<void> install({
    void Function(double progress)? onProgress,
  }) async {
    final dir = await modelDir();
    if (dir == null) throw const AiTaggingException('拿不到 App 私有目录');

    await _downloadFromSources(
      _modelSources,
      File('$dir/$modelFile'),
      _modelBytes,
      (progress) => onProgress?.call(progress * 0.98),
    );
    await _downloadFromSources(
      _tagsSources,
      File('$dir/$tagsFile'),
      _tagsBytes,
      (progress) => onProgress?.call(0.98 + progress * 0.02),
    );

    if (!await load()) {
      throw const AiTaggingException('模型下载完成但加载失败，可能是内存不足或模型格式不兼容。');
    }
    onProgress?.call(1);
  }

  static Future<void> _downloadFromSources(
    List<String> sources,
    File dest,
    int expectedBytes,
    void Function(double progress) onProgress,
  ) async {
    Object? lastError;
    for (final source in sources) {
      try {
        await _download(source, dest, expectedBytes, onProgress);
        return;
      } catch (error) {
        lastError = error;
      }
    }
    throw AiTaggingException(
      '联网下载 ${dest.uri.pathSegments.last} 失败：'
      '${AiTaggingService.describeError(lastError ?? '所有下载地址均不可用')}',
    );
  }

  static Future<void> _download(
    String url,
    File dest,
    int expectedBytes,
    void Function(double progress) onProgress,
  ) async {
    final client = http.Client();
    final part = File('${dest.path}.part');
    try {
      var already = part.existsSync() ? part.lengthSync() : 0;
      if (already > expectedBytes) {
        part.deleteSync();
        already = 0;
      }
      if (already == expectedBytes) {
        if (dest.existsSync()) dest.deleteSync();
        part.renameSync(dest.path);
        onProgress(1);
        return;
      }

      final request = http.Request('GET', Uri.parse(url));
      request.headers['User-Agent'] = 'Albumcat-AI/1.16 Android';
      request.headers['Accept'] = 'application/octet-stream';
      if (already > 0) {
        request.headers['Range'] = 'bytes=$already-';
      }
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 60));
      final contentType = response.headers['content-type'] ?? '';
      if (contentType.contains('text/html')) {
        throw const AiTaggingException('下载地址返回了网页而不是模型文件');
      }
      if (response.statusCode == 416 && already == expectedBytes) {
        if (dest.existsSync()) dest.deleteSync();
        part.renameSync(dest.path);
        onProgress(1);
        return;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw AiTaggingException(
          '下载 ${dest.uri.pathSegments.last} 失败：HTTP ${response.statusCode}',
        );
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
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 90),
        )) {
          sink.add(chunk);
          done += chunk.length;
          if (total > 0) {
            onProgress((done / total).clamp(0.0, 1.0).toDouble());
          }
        }
      } finally {
        await sink.flush();
        await sink.close();
      }
      final size = part.lengthSync();
      if (expectedBytes > 0 && size != expectedBytes) {
        throw AiTaggingException('下载不完整：$size / $expectedBytes 字节');
      }
      if (dest.existsSync()) dest.deleteSync();
      part.renameSync(dest.path);
      onProgress(1);
    } finally {
      client.close();
    }
  }

  static Future<Map<String, dynamic>> _infer(
    Uint8List image, {
    required double threshold,
    double characterThreshold = characterReviewThreshold,
  }) async {
    if (!_loaded && !await load()) {
      throw const AiTaggingException('手机上的 WD14 模型还没有加载。');
    }
    final result = await channel.invokeMapMethod<String, dynamic>('infer', {
      'image': image,
      'threshold': threshold,
      'characterThreshold': characterThreshold,
    });
    if (result == null) throw const AiTaggingException('手机模型没有返回结果。');
    if (result['ok'] != true) {
      throw AiTaggingException('${result['error'] ?? '手机模型推理失败'}');
    }
    return result;
  }

  /// Tags entries sequentially while one JPEG decode can overlap the current
  /// ONNX inference. Results are handed back one by one so the caller can
  /// persist progress after every image.
  static Future<List<AiTaggingOutcome>> tag(
    List<AvesEntry> entries, {
    required double extentDip,
    required double threshold,
    int concurrency = 4,
    int saveBatchSize = 16,
    AiTaggingStats? stats,
    bool Function()? isCancelled,
    void Function(int done, int total)? onProgress,
    Future<void> Function(List<AiTaggingOutcome> outcomes)? onOutcomes,
  }) async {
    final images = entries.where((entry) => entry.isImage).toList();
    final outcomes = <AiTaggingOutcome>[];
    if (images.isEmpty) return outcomes;
    if (!_loaded && !await load()) {
      throw const AiTaggingException('手机上的 WD14 模型还没有加载。');
    }

    Future<(Uint8List, String)?> fetch(int index) =>
        AiTaggingService.thumbnailBytes(images[index], extentDip, stats);

    final workers = concurrency.clamp(1, 8);
    final saveSize = saveBatchSize.clamp(4, 64);
    final pending = <Future<(Uint8List, String)?>>[];
    var nextToFetch = 0;
    void fill() {
      while (pending.length < workers && nextToFetch < images.length) {
        pending.add(fetch(nextToFetch++));
      }
    }

    fill();
    final saveBatch = <AiTaggingOutcome>[];
    Future<void>? saveInFlight;
    Future<void> flushSave() async {
      if (onOutcomes == null) {
        saveBatch.clear();
        return;
      }
      // Let the previous database write continue while the next thumbnails
      // are inferred, but never allow two writes to race each other.
      if (saveInFlight != null) await saveInFlight;
      if (saveBatch.isEmpty) return;
      final batch = List<AiTaggingOutcome>.of(saveBatch);
      saveBatch.clear();
      saveInFlight = onOutcomes!(batch);
    }

    for (var i = 0; i < images.length; i++) {
      if (isCancelled?.call() ?? false) break;
      final thumb = await pending.removeAt(0);
      fill();

      final entry = images[i];
      AiTaggingOutcome outcome;
      if (thumb == null || thumb.$1.isEmpty) {
        outcome = AiTaggingOutcome(
          entryId: entry.id,
          ok: false,
          error: '拿不到缩略图',
        );
      } else {
        try {
          final raw = await _infer(thumb.$1, threshold: threshold);
          stats?.deviceMs += (raw['ms'] as num?)?.toInt() ?? 0;
          stats?.deviceCount++;
          outcome = outcomeFromRaw(entry.id, raw);
        } catch (error) {
          outcome = AiTaggingOutcome(
            entryId: entry.id,
            ok: false,
            error: AiTaggingService.describeError(error),
          );
        }
      }
      outcomes.add(outcome);
      saveBatch.add(outcome);
      if (saveBatch.length >= saveSize) {
        await flushSave();
      }
      onProgress?.call(i + 1, images.length);
    }
    await flushSave();
    if (saveInFlight != null) {
      await saveInFlight;
    }
    return outcomes;
  }

  static AiTaggingOutcome outcomeFromRaw(
    int entryId,
    Map<String, dynamic> raw,
  ) {
    final charactersRaw =
        (raw['characters'] as List? ?? const [])
            .whereType<Map>()
            .map(Map<String, dynamic>.from)
            .toList()
          ..sort(
            (a, b) => ((b['score'] as num?) ?? 0).compareTo(
              (a['score'] as num?) ?? 0,
            ),
          );
    final generalRaw =
        (raw['tags'] as List? ?? const [])
            .whereType<Map>()
            .map(Map<String, dynamic>.from)
            .toList()
          ..sort(
            (a, b) => ((b['score'] as num?) ?? 0).compareTo(
              (a['score'] as num?) ?? 0,
            ),
          );

    final selectedCharacters = charactersRaw
        .where(
          (item) => ((item['score'] as num?) ?? 0) >= characterPublishThreshold,
        )
        .take(maxCharacters)
        .toList();
    final review = charactersRaw.any((item) {
      final score = (item['score'] as num?) ?? 0;
      return score >= characterReviewThreshold &&
          score < characterPublishThreshold;
    });

    final characterLabels = <String>{};
    final hierarchical = <String>{};
    final flat = <String>{};
    for (final item in selectedCharacters) {
      final key = '${item['key'] ?? ''}';
      if (key.isEmpty) continue;
      final label = _prettify(key);
      characterLabels.add(label);
      final path = '角色|$label';
      hierarchical.add(path);
      flat.add(path);
      final series = _series(key);
      if (series.isNotEmpty) flat.add('作品|${_prettify(series)}');
    }

    final ratings = Map<String, dynamic>.from(
      raw['ratings'] as Map? ?? const {},
    );
    final bestRating = ratings.entries
        .map((entry) => (entry.key, (entry.value as num?)?.toDouble() ?? 0))
        .fold<(String, double)?>(
          null,
          (best, item) =>
              best == null || item.$2 > best.$2 ? (item.$1, item.$2) : best,
        );
    if (bestRating != null && bestRating.$2 >= 0.5) {
      final ratingTag = switch (bestRating.$1) {
        'explicit' => 'R18',
        'questionable' => '敏感',
        'sensitive' => '轻微',
        _ => null,
      };
      if (ratingTag != null) flat.add('分级|$ratingTag');
    }

    final generalTags = generalRaw
        .take(maxGeneralTags)
        .map((item) => _prettify('${item['key'] ?? ''}'))
        .where((tag) => tag.isNotEmpty);
    flat.addAll(generalTags);

    return AiTaggingOutcome(
      entryId: entryId,
      ok: true,
      tags: flat,
      hierarchical: hierarchical,
      characters: characterLabels,
      needsReview: review,
    );
  }

  static String _prettify(String key) {
    final match = RegExp(r'\s*[（(]([^()（）]*)[)）]\s*$').firstMatch(key);
    var base = key;
    if (match != null) {
      base = key
          .substring(0, match.start)
          .trimRight()
          .replaceFirst(RegExp(r'_+$'), '');
    }
    final words = base
        .replaceAll('_', ' ')
        .trim()
        .split(RegExp(r'\s+'))
        .where((word) => word.isNotEmpty);
    return words
        .map(
          (word) => word.length <= 2 || !RegExp(r'^[A-Za-z]+$').hasMatch(word)
              ? word
              : '${word[0].toUpperCase()}${word.substring(1).toLowerCase()}',
        )
        .join(' ');
  }

  static String _series(String key) {
    final match = RegExp(r'\s*[（(]([^()（）]*)[)）]\s*$').firstMatch(key);
    return match?.group(1)?.trim() ?? '';
  }
}
