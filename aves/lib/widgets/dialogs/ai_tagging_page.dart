import 'dart:async';
import 'dart:math';

import 'package:aves/model/ai_character_additions.dart';
import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/app_tags.dart';
import 'package:aves/model/app_vector.dart';
import 'package:aves/model/app_vectors.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/entry/extensions/props.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/ai_tagging_background_service.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:aves/widgets/dialogs/aves_confirmation_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// Runs the external tagger over [entries] and stores the answers in Aves' own
/// database. Nothing here touches the media files.
class AiTaggingPage extends StatefulWidget {
  final List<AvesEntry> entries;

  const new({super.key, required this.entries});

  @override
  State<AiTaggingPage> createState() => _AiTaggingPageState();
}

class _AiTaggingPageState extends State<AiTaggingPage> {
  late final TextEditingController _serverController;
  late final TextEditingController _tokenController;
  late final TextEditingController _manualTagsController;

  bool get _includeGeneral => settings.aiTaggingIncludeGeneral;
  bool get _charactersOnly => !_includeGeneral;

  /// the stored value is only trusted when the dropdown knows it
  int get _concurrency =>
      const [1, 2, 4, 8, 16].contains(settings.aiTaggingConcurrency)
      ? settings.aiTaggingConcurrency
      : 8;

  bool _skipTagged = true;
  bool _running = false;
  bool _stopRequested = false;
  bool _deviceInstalled = false;
  bool _installingDeviceModel = false;
  double _installProgress = 0;
  String? _deviceModelError;
  String? _backgroundJobId;
  String _jobMessage = '';
  int _done = 0;
  int _total = 0;
  int _tagEditorImageIndex = 0;
  final List<String> _log = [];
  late final List<AvesEntry> _images;
  static final _manualTagDelimiter = RegExp(r'[,，;；\n]');

  @override
  void initState() {
    super.initState();
    _serverController = TextEditingController(text: settings.aiTaggingServer);
    _tokenController = TextEditingController(text: settings.aiTaggingToken);
    _manualTagsController = TextEditingController();
    _images = widget.entries.where((e) => e.isImage).toList(growable: false);
    unawaited(_registerBackgroundEntry());
    unawaited(_restoreBackgroundJob());
    unawaited(_refreshDeviceModel());
  }

  @override
  void dispose() {
    _serverController.dispose();
    _tokenController.dispose();
    _manualTagsController.dispose();
    if (!_running && settings.aiTaggingUseOnDevice && !_isBackgroundJobActive) {
      unawaited(OnDeviceWd14Tagger.unload());
    }
    super.dispose();
  }

  bool get _isBackgroundJobActive => _backgroundJobId != null;

  Future<void> _registerBackgroundEntry() async {
    try {
      await AiTaggingBackground.ensureRegistered();
    } catch (_) {
      // Older native layers do not expose the worker entry point.
    }
  }

  Future<void> _restoreBackgroundJob() async {
    final status = await AiTaggingBackground.readStatus();
    if (!mounted || status == null) return;
    final state = '${status['state'] ?? ''}';
    if (state != 'running' && state != 'starting') return;
    final jobId = '${status['jobId'] ?? ''}';
    if (jobId.isEmpty) return;
    final updatedAt = (status['updatedAt'] as num?)?.toInt() ?? 0;
    if (updatedAt > 0 &&
        DateTime.now().millisecondsSinceEpoch - updatedAt > 2 * 60 * 1000) {
      final checked = await AiTaggingBackground.readJobStatus(jobId);
      if (checked?['state'] != 'starting' && checked?['state'] != 'running') return;
    }
    if (!mounted || _running) return;
    _backgroundJobId = jobId;
    setState(() {
      _running = true;
      _stopRequested = false;
      _done = (status['done'] as num?)?.toInt() ?? 0;
      _total = (status['total'] as num?)?.toInt() ?? _images.length;
      _jobMessage = '${status['message'] ?? ''}';
    });
    try {
      final finalStatus = await _waitForBackgroundJob(jobId);
      await _finishBackgroundJob(finalStatus);
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _backgroundJobId = null;
        });
      }
    }
  }

  void _say(String message) {
    if (!mounted) return;
    setState(() {
      _log.insert(0, message);
      if (_log.length > 200) _log.removeRange(200, _log.length);
    });
  }

  Future<void> _refreshDeviceModel() async {
    final installed = await OnDeviceWd14Tagger.isInstalled();
    if (!settings.aiTaggingUseOnDevice && OnDeviceWd14Tagger.isLoaded) {
      await OnDeviceWd14Tagger.unload();
    }
    if (!mounted) return;
    setState(() {
      _deviceInstalled = installed;
      _deviceModelError = null;
    });
  }

  Future<void> _manageDisabledTags() async {
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final disabled = AiTagTranslation.disabledTags.toList()..sort();
          return AlertDialog(
            title: const Text('已禁用的标签'),
            content: SizedBox(
              width: double.maxFinite,
              height: 300,
              child: disabled.isEmpty
                  ? const Center(child: Text('目前没有禁用的标签。'))
                  : ListView.builder(
                      itemCount: disabled.length,
                      itemBuilder: (context, index) {
                        final tag = disabled[index];
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            AiTagTranslation.display(
                              tag,
                              chinese: settings.aiTaggingUseChinese,
                            ),
                          ),
                          trailing: TextButton(
                            onPressed: () async {
                              await appTags.enableTag(tag);
                              setDialogState(() {});
                              if (mounted) setState(() {});
                            },
                            child: const Text('恢复'),
                          ),
                        );
                      },
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _installDeviceModel() async {
    final confirmed = await showConfirmationDialog(
      context: context,
      message:
          '从互联网下载 WD14 模型？\n\n'
          '约 106 MB，已内置虹龙洞 / 锦上京 9 个新角色，建议连接 Wi-Fi。'
          '只需下载一次；中断后重试会继续下载，完成后断网也能在手机本地打标签。',
      ok: '下载',
      cancel: '取消',
    );
    if (!confirmed) return;
    setState(() {
      _installingDeviceModel = true;
      _installProgress = 0;
      _deviceModelError = null;
    });
    try {
      await OnDeviceWd14Tagger.install(
        onProgress: (progress) {
          if (mounted) setState(() => _installProgress = progress);
        },
      );
      if (mounted) {
        setState(() {
          _deviceInstalled = true;
          _installProgress = 1;
        });
      }
      _say('扩展版 WD14 模型已安装到手机，现在可以离线识别虹龙洞 / 锦上京角色。');
    } catch (error) {
      if (mounted) {
        setState(
          () => _deviceModelError = AiTaggingService.describeError(error),
        );
      }
      _say('模型下载失败：${AiTaggingService.describeError(error)}');
    } finally {
      if (mounted) setState(() => _installingDeviceModel = false);
    }
  }

  Future<void> _testConnection() async {
    settings.aiTaggingServer = _serverController.text.trim();
    settings.aiTaggingToken = _tokenController.text.trim();
    setState(_log.clear);
    try {
      final (base, viaUsb) = await AiTaggingService.resolveReachable(
        settings.aiTaggingServer,
        token: settings.aiTaggingToken,
      );
      _say(viaUsb ? '走 USB（数据线）：$base' : '走局域网：$base');
      final health = await AiTaggingService.health(
        base,
        token: settings.aiTaggingToken,
      );
      _say('连上了：$health');
    } catch (error) {
      _say('连不上：${AiTaggingService.describeError(error)}');
    }
  }

  Future<void> _requestStop() async {
    if (_stopRequested) return;
    setState(() => _stopRequested = true);
    _say('正在停止后台任务：当前这一张处理完就结束…');
    if (settings.aiTaggingUseOnDevice) {
      await AiTaggingBackground.cancelJob();
    }
  }

  Future<Map<String, dynamic>> _waitForBackgroundJob(String jobId) async {
    var lastSeen = DateTime.now();
    while (mounted) {
      final timeout = _stopRequested
          ? const Duration(seconds: 4)
          : const Duration(seconds: 30);
      final checkMissing = DateTime.now().difference(lastSeen) >= timeout;
      final status = await AiTaggingBackground.readJobStatus(
        jobId,
        stopping: _stopRequested,
        checkMissing: checkMissing,
      );
      if (!mounted) break;
      if (status != null) {
        lastSeen = DateTime.now();
        final state = '${status['state'] ?? ''}';
        final done = (status['done'] as num?)?.toInt() ?? _done;
        final total = (status['total'] as num?)?.toInt() ?? _total;
        final message = '${status['message'] ?? ''}';
        if (done != _done || total != _total || message != _jobMessage) {
          setState(() {
            _done = done;
            _total = total;
            _jobMessage = message;
          });
        }
        if (state == 'completed' || state == 'cancelled' || state == 'failed') {
          return status;
        }
      } else if (checkMissing) {
        return {
          'state': 'failed',
          'message': '无法确认后台状态，请检查系统通知，任务可能仍在运行。',
        };
      }
      final updated = (status?['updatedAt'] as num?)?.toInt();
      final stale = updated != null &&
          DateTime.now().millisecondsSinceEpoch - updated >= 15000;
      await Future<void>.delayed(stale
          ? const Duration(seconds: 3)
          : const Duration(milliseconds: 400));
    }
    return const {'state': 'detached', 'message': '页面已关闭，后台任务仍在继续。'};
  }

  Future<void> _finishBackgroundJob(Map<String, dynamic> status) async {
    final state = '${status['state'] ?? ''}';
    final terminal =
        state == 'completed' || state == 'cancelled' || state == 'failed';
    if (terminal) {
      await AiTaggingBackground.reloadLibraryCaches();
    }
    if (!mounted) return;
    if (!terminal) return;
    final tagged = (status['tagged'] as num?)?.toInt() ?? 0;
    final message = '${status['message'] ?? ''}';
    final stats = '${status['stats'] ?? ''}';
    final done = (status['done'] as num?)?.toInt() ?? _done;
    final total = (status['total'] as num?)?.toInt() ?? _total;
    setState(() {
      _done = done;
      _total = total;
      _jobMessage = message;
    });
    if (state == 'failed') {
      _say('出错：$message');
    } else if (state == 'cancelled') {
      if (message.isNotEmpty) _say(message);
      if (tagged > 0) _say('已保存的标签保持不变。');
    } else {
      if (message.isNotEmpty) _say(message);
      if (stats.isNotEmpty) _say(stats);
    }
  }

  Future<void> _run() async {
    settings.aiTaggingServer = _serverController.text.trim();
    settings.aiTaggingToken = _tokenController.text.trim();
    final entries = _images
        .where((e) => !_skipTagged || appTags.tagsOf(e.id).isEmpty)
        .toList();
    if (entries.isEmpty) {
      _say('没有需要处理的图片。');
      return;
    }
    setState(() {
      _running = true;
      _stopRequested = false;
      _done = 0;
      _total = entries.length;
      _jobMessage = '';
      _log.clear();
    });
    _say('开始处理 ${entries.length} 张图片…');
    final useOnDevice = settings.aiTaggingUseOnDevice;
    // exactly the 448 px WD14 eats: a bigger thumbnail is only decoded, encoded
    // and shipped so the server can throw the extra pixels away. The extent is
    // in DIP and the platform multiplies it back by the ratio, hence the division.
    final extentDip = max(1.0, 448 / MediaQuery.of(context).devicePixelRatio);
    final seriesFilter = settings.aiTaggingSeriesFilter.toSet();
    var tagged = 0, empty = 0, failed = 0;
    final stats = AiTaggingStats();
    try {
      // Saved slice by slice instead of at the end: an interrupted run (phone
      // killed, cable pulled, computer gone) then keeps every tag the computer
      // had already answered, which is the difference between losing a batch and
      // losing the session.
      Future<void> save(List<AiTaggingOutcome> outcomes) async {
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
              .selectTags(includeGeneral: _includeGeneral)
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
        // Vectors are stored even when no tag was published: a photo the tagger
        // had nothing to say about is still searchable by meaning.
        if (vectors.isNotEmpty) await appVectors.saveById(vectors);
      }

      if (useOnDevice) {
        if (!_deviceInstalled) {
          throw const AiTaggingException('手机上的 WD14 模型还没安装。先点“下载 WD14 到手机”。');
        }
        final permissionNotice =
            await AiTaggingBackground.prepareBackgroundPermissions();
        if (permissionNotice != null) {
          _say('提示：$permissionNotice');
        }
        final jobId = await AiTaggingBackground.startJob(
          entries: entries,
          threshold: settings.aiTaggingMinScore,
          concurrency: settings.aiTaggingConcurrency,
          maxCharacters: settings.aiTaggingMaxCharacters,
          includeGeneral: _includeGeneral,
          seriesFilter: seriesFilter,
        );
        _backgroundJobId = jobId;
        _say('已交给系统后台任务：切到其他应用、锁屏后也会继续识别。');
        final finalStatus = await _waitForBackgroundJob(jobId);
        await _finishBackgroundJob(finalStatus);
        return;
      } else {
        // What the user typed first, then the USB tunnel: with the cable plugged
        // in (`tools\phone_link.cmd`) the run works with no Wi-Fi at all, without
        // anyone having to retype the address.
        final (base, viaUsb) = await AiTaggingService.resolveReachable(
          settings.aiTaggingServer,
          token: settings.aiTaggingToken,
        );
        _say(viaUsb ? '电脑端在数据线上：$base' : '电脑端：$base');
        await AiTaggingService.tag(
          entries,
          server: base,
          token: settings.aiTaggingToken,
          batchSize: settings.aiTaggingBatchSize,
          concurrency: settings.aiTaggingConcurrency,
          extentDip: extentDip,
          stats: stats,
          isCancelled: () => _stopRequested,
          onNotice: _say,
          onOutcomes: save,
          onProgress: (done, total) {
            if (mounted) setState(() => _done = done);
          },
        );
      }
      _say('完成：$tagged 张写了标签，$empty 张没认出来，$failed 张失败。');
      _say(stats.describe());
      debugPrint('albumcat-stats: ${stats.describe()}');
      if (_stopRequested) _say('（中途停止，已经保存的标签都留着了）');
    } catch (error) {
      _say('出错：${AiTaggingService.describeError(error)}');
      if (tagged > 0 || failed > 0) {
        _say('已经存下来的：$tagged 张写了标签，$empty 张没认出来，$failed 张失败。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _running = false;
          _backgroundJobId = null;
        });
      } else {
        _backgroundJobId = null;
      }
    }
  }

  Future<void> _addManualTags() async {
    final rawTags = _manualTagsController.text
        .split(RegExp(r'[,，;；\n]+'))
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toList();
    if (rawTags.isEmpty) {
      _say('先输入至少一个标签。');
      return;
    }
    final tags = rawTags
        .map(AiTagTranslation.normalizeTag)
        .whereType<String>()
        .toSet();
    if (tags.isEmpty) {
      _say('这些标签已停用，未添加。');
      return;
    }
    final images = _images;
    if (images.isEmpty) {
      _say('当前没有可添加标签的图片。');
      return;
    }

    final writes = <int, Set<String>>{
      for (final entry in images)
        entry.id: {...appTags.tagsOf(entry.id), ...tags},
    };
    await appTags.setTagsById(writes);
    _manualTagsController.clear();
    _say('已给 ${images.length} 张图片添加：${tags.join('、')}');
  }

  String _currentManualTagSegment(String text) {
    final matches = _manualTagDelimiter.allMatches(text);
    if (matches.isEmpty) return text.trim();
    return text.substring(matches.last.end).trim();
  }

  void _applyManualTagSuggestion(String candidate) {
    final text = _manualTagsController.text;
    final matches = _manualTagDelimiter.allMatches(text);
    final prefix = matches.isEmpty ? '' : text.substring(0, matches.last.end);
    final updated = '$prefix$candidate';
    _manualTagsController.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: updated.length),
    );
  }

  Future<void> _deleteEntryTag(AvesEntry entry, String tag) async {
    final shown = AiTagTranslation.display(
      tag,
      chinese: settings.aiTaggingUseChinese,
    );
    final action = await showDialog<_TagDeleteAction>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('删除标签：$shown'),
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('仅删除这个标签'),
              subtitle: const Text('只从这张图片移除'),
              onTap: () => Navigator.pop(context, _TagDeleteAction.remove),
            ),
            ListTile(
              leading: const Icon(Icons.block),
              title: const Text('删除并永久禁用此标签'),
              subtitle: const Text('从图库清除，以后不再自动打这个标签'),
              onTap: () =>
                  Navigator.pop(context, _TagDeleteAction.removeAndDisable),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (action == null || !mounted) return;
    if (action == _TagDeleteAction.removeAndDisable) {
      await appTags.disableTag(tag);
      _say('已删除并永久禁用标签：$shown');
      if (mounted) setState(() {});
      return;
    }
    final tags = {...appTags.tagsOf(entry.id)}..remove(tag);
    await appTags.setTagsById({entry.id: tags});
    _say('已从 ${entry.fileNameWithoutExtension ?? '当前图片'} 删除标签：$shown');
  }

  Future<String?> _askTagName({
    required String title,
    String initialValue = '',
  }) async {
    final value = await showDialog<String>(
      context: context,
      builder: (context) =>
          _TagNameDialog(title: title, initialValue: initialValue),
    );
    if (value == null) return null;
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      _say('标签名不能为空。');
      return null;
    }
    final normalized = AiTagTranslation.normalizeTag(trimmed);
    if (normalized == null) {
      _say('这个标签已停用，不会写入。');
      return null;
    }
    if (normalized.contains(';') || normalized.contains('\n')) {
      _say('标签名不能包含分号或换行。');
      return null;
    }
    return normalized;
  }

  Future<void> _addEntryTag(AvesEntry entry) async {
    final tag = await _askTagName(title: '给这张图片添加标签');
    if (tag == null) return;
    await appTags.addTags(entry.id, {tag});
    _say(
      '已给 ${entry.fileNameWithoutExtension ?? '当前图片'} 添加标签：'
      '${AiTagTranslation.display(tag, chinese: settings.aiTaggingUseChinese)}',
    );
  }

  Future<void> _renameEntryTag(AvesEntry entry, String tag) async {
    final replacement = await _askTagName(
      title: '修改这张图片的标签',
      initialValue: AiTagTranslation.display(
        tag,
        chinese: settings.aiTaggingUseChinese,
      ),
    );
    if (replacement == null) return;
    if (replacement == tag) {
      _say('标签名称没有变化。');
      return;
    }
    final tags = {...appTags.tagsOf(entry.id)}
      ..remove(tag)
      ..add(replacement);
    await appTags.setTagsById({entry.id: tags});
    _say(
      '已把标签 ${AiTagTranslation.display(tag, chinese: settings.aiTaggingUseChinese)} '
      '改成 ${AiTagTranslation.display(replacement, chinese: settings.aiTaggingUseChinese)}',
    );
  }

  Future<void> _clearEntryTags(AvesEntry entry) async {
    final tags = appTags.tagsOf(entry.id);
    if (tags.isEmpty) return;
    final confirmed = await showConfirmationDialog(
      context: context,
      message:
          '删除 ${entry.fileNameWithoutExtension ?? '这张图片'} 的全部 App 标签？\n\n'
          '不会修改照片文件，也不会影响其他图片。',
      ok: '删除',
      cancel: '取消',
    );
    if (!confirmed) return;
    await appTags.setTagsById({entry.id: const <String>{}});
    _say('已删除这张图片的 ${tags.length} 个 App 标签。');
  }

  Future<void> _pickTagEditorEntry() async {
    final current = _tagEditorImageIndex.clamp(0, _images.length - 1);
    final selected = await showDialog<int>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('选择图片'),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: ListView.builder(
            itemCount: _images.length,
            itemExtent: 52,
            itemBuilder: (context, index) {
              final entry = _images[index];
              return ListTile(
                dense: true,
                selected: index == current,
                leading: Text('${index + 1}'),
                title: Text(
                  entry.fileNameWithoutExtension ?? '未命名图片',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => Navigator.pop(context, index),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (selected != null && mounted) {
      setState(() => _tagEditorImageIndex = selected);
    }
  }

  Widget _buildEntryTagEditor(ThemeData theme) {
    final images = _images;
    if (images.isEmpty) return const SizedBox.shrink();
    final index = _tagEditorImageIndex.clamp(0, images.length - 1);
    final entry = images[index];
    final tags = appTags.tagsOf(entry.id).toList()
      ..sort((a, b) {
        final displayA = AiTagTranslation.display(
          a,
          chinese: settings.aiTaggingUseChinese,
        );
        final displayB = AiTagTranslation.display(
          b,
          chinese: settings.aiTaggingUseChinese,
        );
        return displayA.toLowerCase().compareTo(displayB.toLowerCase());
      });

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('编辑单张图片标签', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '添加、改名或删除只影响选中的这一张图片，不改照片文件。',
              style: theme.textTheme.bodySmall,
            ),
            if (images.length > 1)
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '${index + 1} / ${images.length} · ${entry.fileNameWithoutExtension ?? '未命名图片'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _running ? null : _pickTagEditorEntry,
                    icon: const Icon(Icons.list),
                    label: const Text('选择图片'),
                  ),
                ],
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  entry.fileNameWithoutExtension ?? '当前图片',
                  style: theme.textTheme.bodyMedium,
                ),
              ),
            if (tags.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  '这张图片目前没有 App 标签。',
                  style: theme.textTheme.bodySmall,
                ),
              )
            else
              for (final tag in tags)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(
                    AiTagTranslation.display(
                      tag,
                      chinese: settings.aiTaggingUseChinese,
                    ),
                  ),
                  subtitle:
                      settings.aiTaggingUseChinese &&
                          AiTagTranslation.display(tag, chinese: true) != tag
                      ? Text(tag)
                      : null,
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '修改标签',
                        onPressed: _running
                            ? null
                            : () => _renameEntryTag(entry, tag),
                        icon: const Icon(Icons.edit_outlined),
                      ),
                      IconButton(
                        tooltip: '删除标签',
                        onPressed: _running
                            ? null
                            : () => _deleteEntryTag(entry, tag),
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
                ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _running ? null : () => _addEntryTag(entry),
                  icon: const Icon(Icons.add),
                  label: const Text('给这张图片添加标签'),
                ),
                if (tags.isNotEmpty)
                  OutlinedButton.icon(
                    onPressed: _running ? null : () => _clearEntryTags(entry),
                    icon: const Icon(Icons.playlist_remove),
                    label: const Text('删除这张图片的全部 App 标签'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _clearAllTags() async {
    if (appTags.entryCount == 0) {
      _say('当前没有 App 标签可清除。');
      return;
    }
    final confirmed = await showConfirmationDialog(
      context: context,
      message:
          '清除全部 App 内标签（包括 AI 与手动标签）？\n\n'
          '照片、照片文件自带的标签和语义向量不会被删除。',
      ok: '全部清除',
      cancel: '取消',
    );
    if (!confirmed) return;

    final count = appTags.entryCount;
    await appTags.clear();
    _say('已清除 $count 张图片的全部 App 标签。');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('AI 打标签')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('标签识别方式', style: theme.textTheme.titleMedium),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: settings.aiTaggingUseOnDevice,
            onChanged: _running || _installingDeviceModel
                ? null
                : (value) {
                    setState(() => settings.aiTaggingUseOnDevice = value);
                    unawaited(_refreshDeviceModel());
                  },
            title: const Text('手机本机识别（无需电脑）'),
            subtitle: const Text('内置虹龙洞 / 锦上京新角色；下载后断网也能使用，图片不会上传'),
          ),
          if (settings.aiTaggingUseOnDevice) ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _deviceInstalled
                        ? '手机模型已安装${OnDeviceWd14Tagger.tagCount > 0 ? '（${OnDeviceWd14Tagger.tagCount} 个标签，${OnDeviceWd14Tagger.backend}）' : ''}'
                        : '模型尚未安装（本版内置新角色，升级后需重新下载一次）',
                    style: theme.textTheme.bodyMedium,
                  ),
                  if (_deviceModelError != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      _deviceModelError!,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  ],
                  if (_installingDeviceModel) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: _installProgress > 0 ? _installProgress : null,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${(_installProgress * 100).toStringAsFixed(1)}% '
                      '— 请保持网络连接',
                    ),
                  ] else if (!_deviceInstalled ||
                      _deviceModelError != null) ...[
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: _running ? null : _installDeviceModel,
                      icon: const Icon(Icons.download),
                      label: const Text('联网下载扩展模型（约 106 MB）'),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (!settings.aiTaggingUseOnDevice) ...[
            const SizedBox(height: 8),
            Text('电脑端远程模式', style: theme.textTheme.labelMedium),
            TextField(
              controller: _serverController,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                hintText: 'http://192.168.1.10:8899',
              ),
              onChanged: (v) => settings.aiTaggingServer = v.trim(),
            ),
            const SizedBox(height: 12),
            Text('令牌（电脑端没设 --token 就留空）', style: theme.textTheme.labelMedium),
            TextField(
              controller: _tokenController,
              autocorrect: false,
              decoration: const InputDecoration(hintText: '可留空'),
              onChanged: (v) => settings.aiTaggingToken = v.trim(),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                OutlinedButton(
                  onPressed: _running ? null : _testConnection,
                  child: const Text('测试连接'),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '仅关闭手机本机识别时才需要运行电脑服务',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '远端模式仅用于连接电脑端服务；离线使用请开启“手机本机识别”。',
              style: theme.textTheme.bodySmall,
            ),
          ],
          const Divider(height: 32),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: settings.aiTaggingUseChinese,
            onChanged: _running
                ? null
                : (v) => setState(() => settings.aiTaggingUseChinese = v),
            title: const Text('角色标签显示中文'),
            subtitle: const Text('只改变界面显示，内部仍保留英文规范名，筛选和搜索不会失效'),
          ),
          CheckboxListTile(
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _charactersOnly,
            onChanged: _running
                ? null
                : (v) => setState(() {
                    settings.aiTaggingIncludeGeneral = v != true;
                  }),
            title: const Text('只标角色（推荐）'),
            subtitle: const Text('关掉则连场景、服饰等普通标签一起标'),
          ),
          CheckboxListTile(
            controlAffinity: ListTileControlAffinity.leading,
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: _skipTagged,
            onChanged: _running
                ? null
                : (v) => setState(() => _skipTagged = v == true),
            title: const Text('跳过已经有标签的图片'),
          ),
          Row(
            children: [
              const Expanded(child: Text('每张图片最多识别几个角色')),
              DropdownButton<int>(
                key: const ValueKey('ai-max-characters-dropdown'),
                value: settings.aiTaggingMaxCharacters,
                onChanged: _running
                    ? null
                    : (v) {
                        if (v != null) {
                          setState(() => settings.aiTaggingMaxCharacters = v);
                        }
                      },
                items: [
                  for (var value = 1; value <= 20; value++)
                    DropdownMenuItem<int>(
                      value: value,
                      child: Text('$value 个'),
                    ),
                ],
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Text('同时取几张缩略图', style: theme.textTheme.bodyMedium),
              ),
              DropdownButton<int>(
                value: _concurrency,
                onChanged: _running
                    ? null
                    : (v) => setState(
                        () => settings.aiTaggingConcurrency = v ?? 8,
                      ),
                items: const [1, 2, 4, 8, 16]
                    .map(
                      (v) => DropdownMenuItem<int>(value: v, child: Text('$v')),
                    )
                    .toList(),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_running)
            Column(
              children: [
                LinearProgressIndicator(
                  value: _total == 0 ? null : _done / _total,
                ),
                const SizedBox(height: 4),
                Text('$_done / $_total'),
                if (_jobMessage.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    _jobMessage,
                    style: theme.textTheme.bodySmall,
                    textAlign: TextAlign.center,
                  ),
                ],
              ],
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              OutlinedButton(
                onPressed: _running ? null : _run,
                child: Text(
                  _running
                      ? '正在打标签…'
                      : settings.aiTaggingUseOnDevice
                      ? '开始本地打标签'
                      : '开始打标签',
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _running && !_stopRequested ? _requestStop : null,
                child: Text(_stopRequested ? '正在停止…' : '停止'),
              ),
            ],
          ),
          const Divider(height: 32),
          Row(
            children: [
              Expanded(
                child: Text('角色来源大分类筛选', style: theme.textTheme.titleSmall),
              ),
              if (settings.aiTaggingSeriesFilter.isNotEmpty)
                TextButton(
                  onPressed: _running
                      ? null
                      : () => setState(
                          () => settings.aiTaggingSeriesFilter = const [],
                        ),
                  child: const Text('清空筛选'),
                ),
            ],
          ),
          Text(
            '不选 = 识别全部；选中后只会打出所选大分类里的角色标签，普通标签不受影响。',
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final series in aiCharacterSeriesOptions)
                FilterChip(
                  key: ValueKey('ai-series-chip-$series'),
                  label: Text(series),
                  selected: settings.aiTaggingSeriesFilter.contains(series),
                  onSelected: _running
                      ? null
                      : (selected) {
                          final next = settings.aiTaggingSeriesFilter.toSet();
                          if (selected) {
                            next.add(series);
                          } else {
                            next.remove(series);
                          }
                          setState(
                            () =>
                                settings.aiTaggingSeriesFilter = next.toList()
                                  ..sort(),
                          );
                        },
                ),
            ],
          ),
          if (AiTagTranslation.disabledTags.isNotEmpty) ...[
            const SizedBox(height: 8),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: OutlinedButton.icon(
                key: const ValueKey('ai-disabled-tags-manager'),
                onPressed: _running ? null : _manageDisabledTags,
                icon: const Icon(Icons.block),
                label: Text(
                  '管理已禁用的标签（${AiTagTranslation.disabledTags.length}）',
                ),
              ),
            ),
          ],
          const Divider(height: 32),
          Text('手动添加标签', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          TextField(
            key: const ValueKey('ai-manual-tags-field'),
            controller: _manualTagsController,
            enabled: !_running,
            minLines: 1,
            maxLines: 3,
            decoration: const InputDecoration(
              hintText: '例：角色|初音未来；可爱；twintails',
              helperText: '支持中英文逗号、分号或换行分隔；角色标签会自动转换为规范英文保存',
              border: OutlineInputBorder(),
            ),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _manualTagsController,
            builder: (context, value, child) {
              final suggestions = appTags.suggestTags(
                _currentManualTagSegment(value.text),
              );
              if (suggestions.isEmpty) return const SizedBox.shrink();
              return _TagSuggestionList(
                suggestions: suggestions,
                onSelected: _applyManualTagSuggestion,
              );
            },
          ),
          const SizedBox(height: 8),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: FilledButton.icon(
              onPressed: _running ? null : _addManualTags,
              icon: const Icon(Icons.add),
              label: Text('添加到当前 ${_images.length} 张图片'),
            ),
          ),
          const Divider(height: 32),
          _buildEntryTagEditor(theme),
          const Divider(height: 32),
          Text('标签清理', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _running ? null : _clearAllTags,
            icon: const Icon(Icons.delete_sweep_outlined),
            label: Text('清除全部 App 标签（${appTags.entryCount} 张）'),
            style: OutlinedButton.styleFrom(
              foregroundColor: theme.colorScheme.error,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '只清除 Aves 自己保存的 AI/手动标签，不删除照片或照片文件里的原始标签。',
            style: theme.textTheme.bodySmall,
          ),
          const Divider(height: 32),
          SizedBox(
            height: 260,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                border: Border.all(color: theme.dividerColor),
                borderRadius: BorderRadius.circular(4),
              ),
              child: SingleChildScrollView(
                child: Text(
                  _log.isEmpty ? '（还没有输出）' : _log.join('\n'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _TagDeleteAction { remove, removeAndDisable }

class _TagNameDialog extends StatefulWidget {
  final String title;
  final String initialValue;

  const new({required this.title, required this.initialValue});

  @override
  State<_TagNameDialog> createState() => _TagNameDialogState();
}

class _TagNameDialogState extends State<_TagNameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    // The dialog route keeps its text field mounted during the pop animation.
    // Dispose only after the route element itself is gone.
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            controller: _controller,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '标签名',
              hintText: '角色|初音未来；可爱；twintails',
              helperText: '不能包含分号或换行',
            ),
            onFieldSubmitted: (value) => Navigator.pop(context, value),
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _controller,
            builder: (context, value, child) {
              final suggestions = appTags.suggestTags(value.text);
              if (suggestions.isEmpty) return const SizedBox.shrink();
              return _TagSuggestionList(
                suggestions: suggestions,
                onSelected: (candidate) {
                  _controller.value = TextEditingValue(
                    text: candidate,
                    selection: TextSelection.collapsed(
                      offset: candidate.length,
                    ),
                  );
                },
              );
            },
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _TagSuggestionList extends StatelessWidget {
  final List<String> suggestions;
  final ValueChanged<String> onSelected;

  const new({required this.suggestions, required this.onSelected});

  @override
  Widget build(BuildContext context) {
    if (suggestions.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '匹配已有标签（点击填入）',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final suggestion in suggestions)
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  label: Text(suggestion),
                  onPressed: () => onSelected(suggestion),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
