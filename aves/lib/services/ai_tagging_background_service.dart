import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PluginUtilities;

import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/app_tags.dart';
import 'package:aves/model/app_vector.dart';
import 'package:aves/model/app_vectors.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/metadata/catalog.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:aves/services/common/services.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';

/// Hands on-device classification to an Android WorkManager foreground worker.
///
/// The worker hosts its own headless Flutter engine, so the Activity and the
/// page engine can be paused or recreated while recognition keeps running.
class AiTaggingBackground {
  static const _backgroundChannelName =
      'deckers.thibault/aves/ai_tagging_service_background';
  static const _jobFileName = 'ai_tagging_job.json';
  static const _statusFileName = 'ai_tagging_status.json';

  static String? _pendingJobId;
  static Timer? _finishPoll;

  /// Stores the Dart callback handle used by [AiTaggingWorker].
  static Future<void> ensureRegistered() async {
    final callbackHandle = PluginUtilities.getCallbackHandle(
      aiTaggingBackgroundMain,
    );
    if (callbackHandle == null) {
      throw const AiTaggingException('无法获取后台分类入口');
    }
    final result = await OnDeviceWd14Tagger.channel
        .invokeMapMethod<String, dynamic>('registerBackgroundCallback', {
          'callbackHandle': callbackHandle.toRawHandle(),
        });
    if (result?['ok'] != true) {
      throw AiTaggingException('${result?['error'] ?? '注册后台分类入口失败'}');
    }
  }

  /// Requests the notification and battery-optimization exemptions that keep
  /// Android and aggressive OEM firmware from freezing the foreground worker.
  static Future<String?> prepareBackgroundPermissions() async {
    if (!Platform.isAndroid) return null;
    try {
      var notification = await Permission.notification.status;
      if (notification == PermissionStatus.denied) {
        notification = await Permission.notification.request();
      }
      var battery = await Permission.ignoreBatteryOptimizations.status;
      if (battery == PermissionStatus.denied) {
        battery = await Permission.ignoreBatteryOptimizations.request();
      }
      if (battery != PermissionStatus.granted) {
        return '未允许忽略电池优化，部分手机切到后台仍可能被系统冻结；请在系统省电设置中设为“无限制”。';
      }
      if (notification != PermissionStatus.granted) {
        return '通知权限未开启，后台任务通知可能不会显示。';
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<String> startJob({
    required List<AvesEntry> entries,
    required double threshold,
    required int concurrency,
    required int maxCharacters,
    required bool includeGeneral,
    required Set<String> seriesFilter,
  }) async {
    await ensureRegistered();
    final dir = await OnDeviceWd14Tagger.modelDir();
    if (dir == null) throw const AiTaggingException('拿不到 App 私有目录');

    final jobId = '${DateTime.now().microsecondsSinceEpoch}';
    final jobPath = '$dir/$_jobFileName';
    final statusPath = '$dir/$_statusFileName';
    final sortedSeries = seriesFilter.toList()..sort();
    await _writeJsonAtomic(File(jobPath), {
      'jobId': jobId,
      'entries': [for (final entry in entries) _encodeEntry(entry)],
      'settings': {
        'threshold': threshold,
        'concurrency': concurrency,
        'maxCharacters': maxCharacters,
        'includeGeneral': includeGeneral,
        'seriesFilter': sortedSeries,
      },
    });

    final result = await OnDeviceWd14Tagger.channel
        .invokeMapMethod<String, dynamic>('startBackgroundTagging', {
          'jobPath': jobPath,
          'statusPath': statusPath,
          'jobId': jobId,
        });
    if (result?['ok'] != true) {
      throw AiTaggingException('${result?['error'] ?? '启动系统后台任务失败'}');
    }
    _pendingJobId = jobId;
    _ensureFinishPolling();
    return jobId;
  }

  static Future<void> cancelJob() async {
    try {
      await OnDeviceWd14Tagger.channel.invokeMapMethod<String, dynamic>(
        'cancelBackgroundTagging',
      );
    } catch (_) {
      // Worker may already be gone.
    }
  }

  static Future<Map<String, dynamic>?> readStatus() async {
    final dir = await OnDeviceWd14Tagger.modelDir();
    if (dir == null) return null;
    final file = File('$dir/$_statusFileName');
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } catch (_) {
      return null;
    }
  }

  // A native crash can leave a valid but permanently stale JSON snapshot.
  // Never infer failure from age alone: queued work and slow batches are valid.
  static Future<Map<String, dynamic>?> readJobStatus(
    String jobId, {
    bool stopping = false,
    bool checkMissing = false,
  }) async {
    final snapshot = await readStatus();
    final current = snapshot?['jobId'] == jobId ? snapshot : null;
    if (current == null && !checkMissing) return null;
    if (current != null) {
      if (const {'completed', 'cancelled', 'failed'}.contains(current['state'])) {
        return current;
      }
      final updated = (current['updatedAt'] as num?)?.toInt() ?? 0;
      final age = DateTime.now().millisecondsSinceEpoch - updated;
      if (age >= 0 && age < (stopping ? 4000 : 15000)) return current;
    }

    String? state;
    try {
      state = await OnDeviceWd14Tagger.channel
          .invokeMethod<String>('backgroundTaggingState', {'jobId': jobId})
          .timeout(const Duration(seconds: 3));
    } catch (_) {
      // A channel failure is not evidence that the worker stopped.
    }
    if (state == 'RUNNING' || state == 'ENQUEUED' || state == 'BLOCKED') {
      return current ?? {'jobId': jobId, 'state': 'starting', 'message': '等待系统调度…'};
    }
    if (state == null) return null;

    // The worker may have written its final counts during the platform call.
    final latest = await readStatus();
    if (latest?['jobId'] == jobId &&
        const {'completed', 'cancelled', 'failed'}.contains(latest?['state'])) {
      return latest;
    }
    final (terminal, message) = switch (state) {
      'SUCCEEDED' => ('completed', '后台任务已结束，已刷新标签。'),
      'CANCELLED' => ('cancelled', '后台任务已取消。'),
      'MISSING' when stopping => ('cancelled', '后台任务已停止。'),
      _ => ('failed', '后台任务已中断，请重新开始。'),
    };
    return {...?current, 'jobId': jobId, 'state': terminal, 'message': message};
  }

  /// Reloads the stores held by the foreground engine after the worker writes
  /// tags directly to app-private SQLite.
  static Future<void> reloadLibraryCaches() async {
    _finishPoll?.cancel();
    _finishPoll = null;
    _pendingJobId = null;
    await appTags.reload();
    await appVectors.reload();
  }

  static void _ensureFinishPolling() {
    if (_finishPoll?.isActive ?? false) return;
    _finishPoll = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(refreshLibraryIfFinished());
    });
  }

  /// Used when returning to the app after leaving the AI tagging page open in
  /// the background or allowing Android to recreate its Activity.
  static Future<void> refreshLibraryIfFinished() async {
    final jobId = _pendingJobId;
    if (jobId == null) {
      _finishPoll?.cancel();
      _finishPoll = null;
      return;
    }
    final status = await readJobStatus(jobId, checkMissing: true);
    if (_pendingJobId != jobId) return;
    final state = '${status?['state'] ?? ''}';
    if (state == 'completed' || state == 'cancelled' || state == 'failed') {
      await reloadLibraryCaches();
    }
  }

  static Map<String, Object?> _encodeEntry(AvesEntry entry) => {
    'id': entry.id,
    'uri': entry.uri,
    'pageId': entry.pageId,
    'mimeType': entry.mimeType,
    'dateModifiedMillis': entry.dateModifiedMillis,
    'rotationDegrees': entry.rotationDegrees,
    'isFlipped': entry.isFlipped,
  };

  static AvesEntry _decodeEntry(Map<dynamic, dynamic> map) {
    final id = (map['id'] as num?)?.toInt() ?? 0;
    final mimeType = map['mimeType'] as String? ?? 'image/jpeg';
    final rotation = (map['rotationDegrees'] as num?)?.toInt() ?? 0;
    final flipped = map['isFlipped'] == true;
    final dateModified = (map['dateModifiedMillis'] as num?)?.toInt();
    return AvesEntry(
        id: id,
        uri: map['uri'] as String? ?? '',
        path: null,
        contentId: null,
        pageId: (map['pageId'] as num?)?.toInt(),
        sourceMimeType: mimeType,
        width: 0,
        height: 0,
        sourceRotationDegrees: rotation,
        sizeBytes: null,
        sourceTitle: null,
        dateAddedSecs: null,
        dateModifiedMillis: dateModified,
        sourceDateTakenMillis: null,
        durationMillis: null,
        trashed: false,
        origin: 0,
      )
      ..catalogMetadata = CatalogMetadata(
        id: id,
        mimeType: mimeType,
        rotationDegrees: rotation,
        isFlipped: flipped,
      );
  }
}

Future<void> _writeJsonAtomic(File file, Map<String, Object?> payload) async {
  final tmp = File('${file.path}.tmp');
  tmp.writeAsStringSync(jsonEncode(payload), flush: true);
  if (file.existsSync()) file.deleteSync();
  tmp.renameSync(file.path);
}

Future<void> _updateNotification(MethodChannel channel, String message) async {
  try {
    await channel.invokeMethod<void>('updateNotification', {
      'message': message,
    });
  } catch (_) {
    // Notification updates are best-effort.
  }
}

Future<void> _writeJobStatus(
  String statusPath, {
  required String jobId,
  required String state,
  required int done,
  required int total,
  required int tagged,
  required int empty,
  required int failed,
  required String message,
  required String stats,
}) => _writeJsonAtomic(File(statusPath), {
  'jobId': jobId,
  'state': state,
  'done': done,
  'total': total,
  'tagged': tagged,
  'empty': empty,
  'failed': failed,
  'message': message,
  'stats': stats,
  'updatedAt': DateTime.now().millisecondsSinceEpoch,
});

/// Entry point for the headless Flutter engine hosted by [AiTaggingWorker].
@pragma('vm:entry-point')
Future<void> aiTaggingBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  initPlatformServices();
  await localMediaDb.init();
  await settings.init(monitorPlatformSettings: false, shouldSanitize: false);
  await appTags.init();
  await appVectors.init();

  const channel = MethodChannel(AiTaggingBackground._backgroundChannelName);
  var stopRequested = false;
  Future<Map<String, Object?>>? running;

  channel.setMethodCallHandler((call) async {
    switch (call.method) {
      case 'start':
        if (running != null) return false;
        final args = Map<String, dynamic>.from(call.arguments as Map);
        running = _runJob(args, () => stopRequested, channel);
        unawaited(
          running!.then((result) async {
            try {
              await channel.invokeMethod<void>('finished', result);
            } catch (_) {
              // Native worker may already have been cancelled.
            }
          }),
        );
        return true;
      case 'stop':
        stopRequested = true;
        await OnDeviceWd14Tagger.cancel();
        return true;
      default:
        return null;
    }
  });

  for (var attempt = 0; attempt < 60; attempt++) {
    try {
      await channel.invokeMethod<void>('initialized');
      return;
    } on MissingPluginException {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } on PlatformException {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}

Future<Map<String, Object?>> _runJob(
  Map<String, dynamic> args,
  bool Function() isCancelled,
  MethodChannel channel,
) async {
  final jobPath = args['jobPath'] as String? ?? '';
  final statusPath = args['statusPath'] as String? ?? '';
  final jobId = args['jobId'] as String? ?? '';
  final jobFile = File(jobPath);
  final stats = AiTaggingStats();
  var done = 0, total = 0, tagged = 0, empty = 0, failed = 0;

  Future<void> writeStatus(String state, String message) => _writeJobStatus(
    statusPath,
    jobId: jobId,
    state: state,
    done: done,
    total: total,
    tagged: tagged,
    empty: empty,
    failed: failed,
    message: message,
    stats: stats.describe(),
  );

  try {
    final decoded = jsonDecode(await jobFile.readAsString());
    final job = Map<String, dynamic>.from(decoded as Map);
    final entryMaps = (job['entries'] as List? ?? const [])
        .whereType<Map>()
        .map(Map<String, dynamic>.from);
    final entries = [
      for (final map in entryMaps) AiTaggingBackground._decodeEntry(map),
    ];
    final options = Map<String, dynamic>.from(
      job['settings'] as Map? ?? const {},
    );
    total = entries.length;
    final seriesFilter = (options['seriesFilter'] as List? ?? const [])
        .whereType<String>()
        .toSet();
    final includeGeneral = options['includeGeneral'] == true;

    await writeStatus('running', '正在加载手机本地模型…');
    unawaited(_updateNotification(channel, '正在加载手机本地模型…'));

    if (entries.isEmpty) {
      await writeStatus('completed', '没有需要处理的图片。');
      return {'ok': true, 'state': 'completed'};
    }
    if (!await OnDeviceWd14Tagger.isInstalled()) {
      throw const AiTaggingException('手机上的 WD14 模型还没安装。');
    }
    if (!OnDeviceWd14Tagger.isLoaded && !await OnDeviceWd14Tagger.load()) {
      throw const AiTaggingException('WD14 模型加载失败，可能内存不足。');
    }
    await writeStatus('running', '模型已加载，开始识别 $total 张图片…');
    unawaited(_updateNotification(channel, '开始识别 $total 张图片…'));

    await OnDeviceWd14Tagger.tag(
      entries,
      extentDip: 256,
      threshold: (options['threshold'] as num?)?.toDouble() ?? 0.35,
      concurrency: (options['concurrency'] as num?)?.toInt() ?? 8,
      maxCharacters: (options['maxCharacters'] as num?)?.toInt() ?? 3,
      seriesFilter: seriesFilter,
      stats: stats,
      manageBackground: false,
      isCancelled: isCancelled,
      onProgress: (progressDone, progressTotal) {
        done = progressDone;
        total = progressTotal;
      },
      onOutcomes: (outcomes) async {
        final writes = <int, Set<String>>{};
        final vectors = <int, AppVector>{};
        for (final outcome in outcomes) {
          if (!outcome.ok) {
            failed++;
            continue;
          }
          final vector = outcome.vector;
          if (vector != null) vectors[outcome.entryId] = vector;
          final selection = outcome
              .selectTags(includeGeneral: includeGeneral)
              .where(
                (tag) =>
                    AiTagTranslation.matchesSeriesFilter(tag, seriesFilter),
              )
              .toSet();
          if (selection.isEmpty) {
            empty++;
            continue;
          }
          writes[outcome.entryId] = selection;
          tagged++;
        }
        if (writes.isNotEmpty) await appTags.setTagsById(writes);
        if (vectors.isNotEmpty) await appVectors.saveById(vectors);
        final message = '已处理 $done / $total，已写标签 $tagged 张';
        await writeStatus('running', message);
        unawaited(_updateNotification(channel, message));
      },
    );

    done = total;
    final cancelled = isCancelled();
    final message = cancelled
        ? '已停止：$tagged 张写了标签，$empty 张没认出来，$failed 张失败。'
        : '完成：$tagged 张写了标签，$empty 张没认出来，$failed 张失败。';
    final state = cancelled ? 'cancelled' : 'completed';
    await writeStatus(state, message);
    unawaited(_updateNotification(channel, message));
    return {'ok': true, 'state': state};
  } catch (error) {
    final message = AiTaggingService.describeError(error);
    await writeStatus('failed', message);
    unawaited(_updateNotification(channel, '后台识别失败：$message'));
    return {'ok': false, 'state': 'failed', 'error': message};
  } finally {
    try {
      await OnDeviceWd14Tagger.unload();
    } catch (_) {
      // Session may already be closed by worker teardown.
    }
    try {
      if (await jobFile.exists()) await jobFile.delete();
    } catch (_) {
      // Best-effort cleanup.
    }
  }
}
