import 'dart:io';
import 'dart:math' as math;

import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/props.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:aves/services/parallel_download.dart';
import 'package:flutter/services.dart';

/// WD14 inference on the phone.
///
/// The 106 MB ConvNeXt v3 QUInt8 model is downloaded once directly from a
/// pinned public revision and kept in app-private storage. It runs at 256x256
/// instead of the old ViT's 448x448, which cuts CPU work by roughly 9x. A
/// computer is not involved; no photo bytes leave the phone.
class OnDeviceWd14Tagger {
  static const channel = MethodChannel('deckers.thibault/aves/wd14');

  static const modelFile = 'wd_convnext_v3_q8_256.onnx';
  static const tagsFile = 'wd_convnext_v3_tags.csv';
  static const inputPixels = 256;
  static const _modelRepo = 'Smashinfries/wd-convnext-tagger-v3-onnx-mobile';
  static const _modelCommit = 'f574b1b7c24a41b275fa0169f5a6905402f58870';
  static const _modelRemoteFile = 'wd-convnext-tagger-v3-quint8.onnx';
  static const _modelBytes = 111103266;
  static const _tagsRepo = 'SmilingWolf/wd-convnext-tagger-v3';
  static const _tagsCommit = 'd39e46de298d27340111b64965e20b8185c407e6';
  static const _tagsBytes = 308468;

  static const _modelSources = [
    'https://hf-mirror.com/$_modelRepo/resolve/$_modelCommit/$_modelRemoteFile?download=true',
    'https://huggingface.co/$_modelRepo/resolve/$_modelCommit/$_modelRemoteFile?download=true',
  ];
  static const _tagsSources = [
    'https://hf-mirror.com/$_tagsRepo/resolve/$_tagsCommit/selected_tags.csv?download=true',
    'https://huggingface.co/$_tagsRepo/resolve/$_tagsCommit/selected_tags.csv?download=true',
  ];

  static const characterReviewThreshold = 0.5;
  static const characterPublishThreshold = 0.7;
  static const defaultMaxCharacters = 3;
  static const maxCharactersLimit = 20;
  static const maxGeneralTags = 25;

  static bool _loaded = false;
  static bool _backgroundActive = false;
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
    await _removeLegacyModels();
    onProgress?.call(1);
  }

  static Future<void> _removeLegacyModels() async {
    final dir = await modelDir();
    if (dir == null) return;
    for (final name in const ['model.onnx', 'selected_tags.csv']) {
      try {
        final file = File('$dir/$name');
        if (await file.exists()) await file.delete();
      } catch (_) {
        // Old files are optional cleanup.
      }
    }
  }

  /// Cancels the current native batch after the image already being inferred.
  /// Safe to call when nothing is running.
  static Future<void> cancel() async {
    try {
      await channel.invokeMethod<void>('cancel');
    } catch (_) {
      // Older native layers do not expose cancellation.
    }
  }

  /// Experimental prototype learning.
  ///
  /// Stores the WD14 feature vector of [entry] as a positive example for
  /// [label] (this photo is that character) or as a negative example (this
  /// photo is not that character). The vector is kept in the app-private
  /// model directory; the image itself is never stored.
  static Future<Map<String, dynamic>> learnExample(
    AvesEntry entry,
    String label, {
    required bool positive,
  }) async {
    if (!_loaded && !await load()) {
      throw const AiTaggingException('手机上的 WD14 模型还没有加载。');
    }
    final result = await channel.invokeMapMethod<String, dynamic>(
      'learnExample',
      {
        'entry': _entryArguments(
          entry,
          threshold: 0.35,
          characterThreshold: characterReviewThreshold,
        ),
        'label': label,
        'positive': positive,
      },
    );
    if (result == null) throw const AiTaggingException('手机模型没有返回学习结果。');
    if (result['ok'] != true) {
      throw AiTaggingException('${result['error'] ?? '本地原型学习失败'}');
    }
    return result;
  }

  /// Lists labels that already have learned positive/negative prototypes.
  static Future<List<Map<String, dynamic>>> learningStatus() async {
    try {
      final result = await channel.invokeMapMethod<String, dynamic>(
        'learningStatus',
      );
      final labels = result?['labels'];
      if (result?['ok'] != true || labels is! List) return const [];
      return labels.whereType<Map>().map(Map<String, dynamic>.from).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Drops every learned prototype from the app-private model directory.
  static Future<void> clearLearning() async {
    try {
      await channel.invokeMethod<void>('clearLearning');
    } catch (_) {
      // Older native builds do not expose prototype learning.
    }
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
  ) => ParallelDownload.fetch(
    uri: Uri.parse(url),
    dest: dest,
    expectedBytes: expectedBytes,
    onProgress: onProgress,
    connections: 8,
  );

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

  static Map<String, Object?> _entryArguments(
    AvesEntry entry, {
    required double threshold,
    required double characterThreshold,
  }) => {
    'uri': entry.uri,
    'pageId': entry.pageId,
    'mimeType': entry.mimeType,
    'dateModifiedMillis': entry.dateModifiedMillis,
    'rotationDegrees': entry.rotationDegrees,
    'isFlipped': entry.isFlipped,
    'targetPixels': inputPixels,
    'threshold': threshold,
    'characterThreshold': characterThreshold,
  };

  static Future<Map<String, dynamic>> _inferEntry(
    AvesEntry entry, {
    required double extentDip,
    required double threshold,
    double characterThreshold = characterReviewThreshold,
    AiTaggingStats? stats,
  }) async {
    if (!_loaded && !await load()) {
      throw const AiTaggingException('手机上的 WD14 模型还没有加载。');
    }
    try {
      final result = await channel.invokeMapMethod<String, dynamic>(
        'inferEntry',
        _entryArguments(
          entry,
          threshold: threshold,
          characterThreshold: characterThreshold,
        ),
      );
      if (result != null) {
        if (result['ok'] != true) {
          throw AiTaggingException('${result['error'] ?? '手机模型推理失败'}');
        }
        final fetchMs = (result['fetchMs'] as num?)?.toInt() ?? 0;
        if (fetchMs > 0) stats?.addThumbnail('native', fetchMs, 0);
        return result;
      }
    } on MissingPluginException {
      // Fall back to the older thumbnail-bytes method on an outdated native layer.
    }

    final thumb = await AiTaggingService.thumbnailBytes(
      entry,
      extentDip,
      stats,
    );
    if (thumb == null || thumb.$1.isEmpty) {
      throw const AiTaggingException('拿不到缩略图');
    }
    return _infer(
      thumb.$1,
      threshold: threshold,
      characterThreshold: characterThreshold,
    );
  }

  static Future<_InferBatchResult> _inferEntries(
    List<AvesEntry> entries, {
    required double extentDip,
    required double threshold,
    AiTaggingStats? stats,
    bool Function()? isCancelled,
    bool learning = false,
  }) async {
    if (!_loaded && !await load()) {
      throw const AiTaggingException('手机上的 WD14 模型还没有加载。');
    }
    try {
      final result = await channel.invokeMapMethod<String, dynamic>(
        'inferBatch',
        {
          'entries': [
            for (final entry in entries)
              _entryArguments(
                entry,
                threshold: threshold,
                characterThreshold: characterReviewThreshold,
              ),
          ],
          'threshold': threshold,
          'characterThreshold': characterReviewThreshold,
          'learning': learning,
        },
      );
      if (result != null) {
        if (result['ok'] != true) {
          throw AiTaggingException('${result['error'] ?? '手机模型批量推理失败'}');
        }
        final cancelled = result['cancelled'] == true;
        final rawResults = result['results'];
        if (rawResults is! List ||
            rawResults.length > entries.length ||
            (!cancelled && rawResults.length != entries.length)) {
          throw const AiTaggingException('手机模型返回的批量结果数量不正确');
        }
        final parsed = <Map<String, dynamic>>[];
        for (final raw in rawResults) {
          if (raw is! Map) {
            parsed.add({'ok': false, 'error': '手机模型返回了无效结果'});
            continue;
          }
          final item = Map<String, dynamic>.from(raw);
          final fetchMs = (item['fetchMs'] as num?)?.toInt() ?? 0;
          if (fetchMs > 0) stats?.addThumbnail('native', fetchMs, 0);
          parsed.add(item);
        }
        return _InferBatchResult(parsed, cancelled: cancelled);
      }
    } on MissingPluginException {
      // Older native layers only expose the single-entry methods.
    }

    final fallback = <Map<String, dynamic>>[];
    for (final entry in entries) {
      if (isCancelled?.call() ?? false) {
        return _InferBatchResult(fallback, cancelled: true);
      }
      try {
        fallback.add(
          await _inferEntry(
            entry,
            extentDip: extentDip,
            threshold: threshold,
            stats: stats,
          ),
        );
      } catch (error) {
        fallback.add({
          'ok': false,
          'error': AiTaggingService.describeError(error),
        });
      }
    }
    return _InferBatchResult(fallback);
  }

  /// Tags entries in batches. Each native call receives up to [concurrency]
  /// entries at once so thumbnail decoding can overlap ONNX inference.
  static Future<List<AiTaggingOutcome>> tag(
    List<AvesEntry> entries, {
    required double extentDip,
    required double threshold,
    int concurrency = 8,
    int saveBatchSize = 16,
    int maxCharacters = defaultMaxCharacters,
    bool learning = false,
    Set<String> seriesFilter = const {},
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

    final inferenceBatchSize = concurrency.clamp(1, 16).toInt();
    final saveSize = saveBatchSize.clamp(4, 64);
    final saveBatch = <AiTaggingOutcome>[];
    Future<void>? saveInFlight;
    Future<void> flushSave() async {
      if (onOutcomes == null) {
        saveBatch.clear();
        return;
      }
      if (saveInFlight != null) await saveInFlight;
      if (saveBatch.isEmpty) return;
      final batch = List<AiTaggingOutcome>.of(saveBatch);
      saveBatch.clear();
      saveInFlight = onOutcomes(batch);
    }

    final characterLimit = maxCharacters.clamp(1, maxCharactersLimit);
    final backgroundStarted = await beginBackground();
    try {
      var cursor = 0;
      while (cursor < images.length) {
        if (isCancelled?.call() ?? false) break;
        final end = math.min(cursor + inferenceBatchSize, images.length);
        final slice = images.sublist(cursor, end);
        final batch = await _inferEntries(
          slice,
          extentDip: extentDip,
          threshold: threshold,
          stats: stats,
          isCancelled: isCancelled,
          learning: learning,
        );
        final raws = batch.results;
        for (var index = 0; index < raws.length; index++) {
          final entry = slice[index];
          final raw = raws[index];
          final AiTaggingOutcome outcome;
          if (raw['ok'] == true) {
            stats?.deviceMs += (raw['ms'] as num?)?.toInt() ?? 0;
            stats?.deviceCount++;
            outcome = outcomeFromRaw(
              entry.id,
              raw,
              maxCharacters: characterLimit,
              seriesFilter: seriesFilter,
            );
          } else {
            outcome = AiTaggingOutcome(
              entryId: entry.id,
              ok: false,
              error: '${raw['error'] ?? '手机模型推理失败'}',
            );
          }
          outcomes.add(outcome);
          saveBatch.add(outcome);
          if (saveBatch.length >= saveSize) await flushSave();
        }
        cursor += raws.length;
        onProgress?.call(cursor, images.length);
        if (batch.cancelled || (isCancelled?.call() ?? false)) break;
      }
      await flushSave();
      if (saveInFlight != null) await saveInFlight;
      return outcomes;
    } finally {
      if (backgroundStarted) await endBackground();
    }
  }

  /// Keeps the process and CPU awake while classification is running, so
  /// switching to another app or turning the screen off does not pause the
  /// Dart loop. Call this before any model loading when the user starts a run.
  ///
  /// Returns true only when this call started a new background session.
  static Future<bool> beginBackground() async {
    if (_backgroundActive) return false;
    try {
      final result = await channel.invokeMapMethod<String, dynamic>(
        'beginBackground',
      );
      if (result?['ok'] == true) {
        _backgroundActive = true;
        return true;
      }
    } catch (_) {
      // Older native builds do not expose the foreground-service hooks.
    }
    return false;
  }

  static Future<void> endBackground() async {
    if (!_backgroundActive) return;
    _backgroundActive = false;
    try {
      await channel.invokeMethod<void>('endBackground');
    } catch (_) {
      // Older native builds do not expose the foreground-service hooks.
    }
  }

  static AiTaggingOutcome outcomeFromRaw(
    int entryId,
    Map<String, dynamic> raw, {
    int maxCharacters = defaultMaxCharacters,
    Set<String> seriesFilter = const {},
  }) {
    final suppressedLabels = <String>{};
    final suppressedRaw = raw['suppressed'];
    if (suppressedRaw is List) {
      for (final item in suppressedRaw) {
        if (item is! String) continue;
        final normalized = AiTagTranslation.normalizeTag(item);
        final label = normalized == null
            ? null
            : AiTagTranslation.characterLabelOf(normalized);
        if (label != null) suppressedLabels.add(label);
      }
    }

    final characterItems = <String, Map<String, dynamic>>{};
    for (final item
        in (raw['characters'] as List? ?? const []).whereType<Map>().map(
          Map<String, dynamic>.from,
        )) {
      final key = '${item['key'] ?? ''}';
      if (key.isEmpty) continue;
      final normalized = AiTagTranslation.normalizeTag(
        '${AiTagTranslation.characterRoot}|${_prettify(key)}',
      );
      if (normalized == null) continue;
      const prefix = '${AiTagTranslation.characterRoot}|';
      final label = normalized.startsWith(prefix)
          ? normalized.substring(prefix.length)
          : normalized;
      if (suppressedLabels.contains(label)) continue;
      final score = (item['score'] as num?) ?? 0;
      final previous = characterItems[label];
      if (previous == null || score > ((previous['score'] as num?) ?? 0)) {
        characterItems[label] = {...item, '_canonicalLabel': label};
      }
    }

    final learnedRaw = raw['learned'];
    if (learnedRaw is List) {
      for (final item in learnedRaw) {
        if (item is! String) continue;
        final normalized = AiTagTranslation.normalizeTag(item);
        if (normalized == null) continue;
        final label = AiTagTranslation.characterLabelOf(normalized);
        if (label == null || suppressedLabels.contains(label)) continue;
        final previous = characterItems[label];
        if (previous == null || ((previous['score'] as num?) ?? 0) < 1.0) {
          characterItems[label] = {
            'key': label,
            'score': 1.0,
            '_canonicalLabel': label,
            '_learned': true,
          };
        }
      }
    }

    final charactersRaw =
        characterItems.values
            .where(
              (item) => AiTagTranslation.matchesSeriesFilter(
                '${AiTagTranslation.characterRoot}|${item['_canonicalLabel']}',
                seriesFilter,
              ),
            )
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
        .take(maxCharacters.clamp(1, maxCharactersLimit))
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
      final label = '${item['_canonicalLabel'] ?? _prettify(key)}';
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

class _InferBatchResult {
  final List<Map<String, dynamic>> results;
  final bool cancelled;

  const new(this.results, {this.cancelled = false});
}
