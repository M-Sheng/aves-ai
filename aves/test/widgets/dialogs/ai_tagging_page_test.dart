import 'dart:convert';
import 'dart:io';

import 'package:aves/model/app_tags.dart';
import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:aves/widgets/dialogs/ai_tagging_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../common.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(setUpAllServices);
  setUp(setUpServices);
  tearDownAll(tearDownAllServices);

  AvesEntry entry(int id) => AvesEntry(
    id: id,
    uri: 'content://media/external/images/media/$id',
    path: '/storage/emulated/0/DCIM/image_$id.jpg',
    contentId: id,
    pageId: null,
    sourceMimeType: 'image/jpeg',
    width: 1080,
    height: 1920,
    sourceRotationDegrees: 0,
    sizeBytes: 1024,
    sourceTitle: 'image_$id',
    dateAddedSecs: id,
    dateModifiedMillis: id,
    sourceDateTakenMillis: id,
    durationMillis: null,
    trashed: false,
    origin: 0,
  );

  void mockWd14({required bool installed, required void Function() onLoad}) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'status':
          return {
            'installed': installed,
            'loaded': false,
            'dir': '/tmp/wd14',
            'model': OnDeviceWd14Tagger.modelFile,
            'tags': OnDeviceWd14Tagger.tagsFile,
          };
        case 'load':
          onLoad();
          return {'ok': false, 'error': 'load should be deferred'};
        case 'unload':
          return {'ok': true};
        default:
          return null;
      }
    });
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null),
    );
  }

  void mockWd14Learning({
    required void Function(Map<dynamic, dynamic> args) onLearn,
  }) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'status':
          return {
            'installed': true,
            'loaded': false,
            'dir': '/tmp/wd14',
            'model': OnDeviceWd14Tagger.modelFile,
            'tags': OnDeviceWd14Tagger.tagsFile,
          };
        case 'load':
          return {'ok': true, 'tags': 10870, 'backend': 'CPU'};
        case 'unload':
        case 'beginBackground':
        case 'endBackground':
          return {'ok': true};
        case 'learningStatus':
          return {'ok': true, 'labels': []};
        case 'learnExample':
          onLearn(Map<dynamic, dynamic>.from(call.arguments as Map));
          return {'ok': true, 'positive': 1, 'negative': 0};
        default:
          return null;
      }
    });
    addTearDown(() async {
      await OnDeviceWd14Tagger.unload();
      messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null);
    });
  }

  testWidgets('opening AI tagging does not load the installed model', (
    tester,
  ) async {
    var loadCalls = 0;
    mockWd14(installed: true, onLoad: () => loadCalls++);
    settings.aiTaggingUseOnDevice = true;

    await tester.pumpWidget(
      ChangeNotifierProvider<Settings>.value(
        value: settings,
        child: MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(loadCalls, 0);
  });

  testWidgets('large collections do not eagerly build every filename', (
    tester,
  ) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;
    final entries = List.generate(3000, entry);

    await tester.pumpWidget(MaterialApp(home: AiTaggingPage(entries: entries)));
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('编辑单张图片标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    final filenameLabels = find.byWidgetPredicate(
      (widget) => widget is Text && (widget.data?.contains('image_') ?? false),
      skipOffstage: false,
    );
    expect(filenameLabels.evaluate().length, lessThan(50));
  });

  testWidgets('max character count can be changed by the user', (tester) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
    );
    await tester.pump();
    final dropdown = find.byKey(const ValueKey('ai-max-characters-dropdown'));
    await tester.scrollUntilVisible(
      dropdown,
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    expect(tester.widget<DropdownButton<int>>(dropdown).value, 3);

    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('8 个').last);
    await tester.pumpAndSettle();
    expect(settings.aiTaggingMaxCharacters, 8);
  });

  testWidgets('editing a tag dismisses the dialog without framework errors', (
    tester,
  ) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;
    await appTags.setTags(1, {'long_hair'});
    addTearDown(() => appTags.setTags(1, const <String>{}));

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('编辑单张图片标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    await tester.tap(find.byTooltip('修改标签'));
    await tester.pumpAndSettle();
    expect(find.text('修改这张图片的标签'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField), 'short_hair');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(appTags.tagsOf(1), {'short_hair'});
    expect(find.text('short_hair'), findsWidgets);
  });

  testWidgets('Chinese prefix suggestion fills the add-tag dialog', (
    tester,
  ) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;
    settings.aiTaggingUseChinese = true;
    await appTags.clear();
    await appTags.setTags(2, {'角色|Hatsune Miku'});
    addTearDown(appTags.clear);

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1), entry(2)])),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('编辑单张图片标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();

    await tester.tap(find.text('给这张图片添加标签'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '初');
    await tester.pump();

    final suggestion = find.widgetWithText(ActionChip, '角色|初音未来');
    expect(suggestion, findsOneWidget);
    await tester.ensureVisible(suggestion);
    await tester.pumpAndSettle();
    await tester.tap(suggestion);
    await tester.pump();
    expect(
      tester.widget<TextFormField>(find.byType(TextFormField)).controller?.text,
      '角色|初音未来',
    );

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(appTags.tagsOf(1), contains('角色|Hatsune Miku'));
  });

  testWidgets('Chinese prefix suggestion replaces the active bulk tag token', (
    tester,
  ) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;
    settings.aiTaggingUseChinese = true;
    await appTags.clear();
    await appTags.setTags(2, {'角色|Hatsune Miku'});
    addTearDown(appTags.clear);

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1), entry(2)])),
    );
    await tester.pump();
    final fieldFinder = find.byKey(const ValueKey('ai-manual-tags-field'));
    await tester.scrollUntilVisible(
      fieldFinder,
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.enterText(fieldFinder, '角色|古明地觉；初');
    await tester.pump();

    final suggestion = find.widgetWithText(ActionChip, '角色|初音未来');
    expect(suggestion, findsOneWidget);
    await tester.ensureVisible(suggestion);
    await tester.pumpAndSettle();
    await tester.tap(suggestion);
    await tester.pump();
    await tester.scrollUntilVisible(
      fieldFinder,
      -500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(fieldFinder).controller?.text,
      '角色|古明地觉；角色|初音未来',
    );
  });

  testWidgets('deleting a wrong tag can teach the model a negative example', (
    tester,
  ) async {
    final learnCalls = <Map<dynamic, dynamic>>[];
    mockWd14Learning(onLearn: learnCalls.add);
    settings.aiTaggingUseOnDevice = true;
    settings.aiTaggingLearningEnabled = true;
    settings.aiTaggingUseChinese = true;
    settings.aiTaggingSeriesFilter = const [];
    settings.aiTaggingDisabledTags = const [];
    AiTagTranslation.setDisabledTags(const []);
    await appTags.clear();
    await appTags.setTags(1, {'角色|Cirno'});
    addTearDown(() async {
      settings.aiTaggingDisabledTags = const [];
      AiTagTranslation.setDisabledTags(const []);
      await appTags.clear();
    });

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('编辑单张图片标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(find.byTooltip('删除标签'));
    await tester.pumpAndSettle();
    expect(find.text('删除并告诉模型不是这个角色'), findsOneWidget);
    await tester.tap(find.text('删除并告诉模型不是这个角色'));
    await tester.pumpAndSettle();

    expect(appTags.tagsOf(1), isEmpty);
    expect(learnCalls, hasLength(1));
    expect(learnCalls.single['label'], '角色|Cirno');
    expect(learnCalls.single['positive'], isFalse);
  });

  testWidgets('deleting a tag can permanently disable it for all images', (
    tester,
  ) async {
    mockWd14Learning(onLearn: (_) {});
    settings.aiTaggingUseOnDevice = true;
    settings.aiTaggingLearningEnabled = true;
    settings.aiTaggingUseChinese = true;
    settings.aiTaggingSeriesFilter = const [];
    settings.aiTaggingDisabledTags = const [];
    AiTagTranslation.setDisabledTags(const []);
    await appTags.clear();
    await appTags.setTags(1, {'角色|Cirno', '可爱'});
    await appTags.setTags(2, {'角色|Cirno'});
    addTearDown(() async {
      settings.aiTaggingDisabledTags = const [];
      AiTagTranslation.setDisabledTags(const []);
      await appTags.clear();
    });

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('编辑单张图片标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    final row = find.ancestor(
      of: find.text('角色|琪露诺'),
      matching: find.byType(ListTile),
    );
    await tester.tap(
      find.descendant(of: row, matching: find.byTooltip('删除标签')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除并永久禁用此标签'));
    await tester.pumpAndSettle();

    expect(appTags.tagsOf(1), {'可爱'});
    expect(appTags.tagsOf(2), isEmpty);
    expect(settings.aiTaggingDisabledTags, ['角色|Cirno']);
    expect(AiTagTranslation.disabledTags, {'角色|Cirno'});
  });

  testWidgets('adding an unknown character offers prototype learning', (
    tester,
  ) async {
    final learnCalls = <Map<dynamic, dynamic>>[];
    mockWd14Learning(onLearn: learnCalls.add);
    settings.aiTaggingUseOnDevice = true;
    settings.aiTaggingLearningEnabled = true;
    settings.aiTaggingUseChinese = true;
    settings.aiTaggingSeriesFilter = const [];
    settings.aiTaggingDisabledTags = const [];
    AiTagTranslation.setDisabledTags(const []);
    await appTags.clear();
    addTearDown(() async {
      settings.aiTaggingDisabledTags = const [];
      AiTagTranslation.setDisabledTags(const []);
      await appTags.clear();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<Settings>.value(
        value: settings,
        child: MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(
      find.text('给这张图片添加标签'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(find.text('给这张图片添加标签'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '角色|尘塚姥芽');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(appTags.tagsOf(1), {'角色|Chirizuka Ubame'});
    expect(find.text('保存并学习'), findsOneWidget);
    await tester.tap(find.text('保存并学习'));
    await tester.pumpAndSettle();
    expect(learnCalls, hasLength(1));
    expect(learnCalls.single['label'], '角色|Chirizuka Ubame');
    expect(learnCalls.single['positive'], isTrue);
  });

  testWidgets('source group filter chips toggle the stored selection', (
    tester,
  ) async {
    mockWd14(installed: false, onLoad: () {});
    settings.aiTaggingUseOnDevice = false;
    settings.aiTaggingSeriesFilter = const [];
    addTearDown(() => settings.aiTaggingSeriesFilter = const []);

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
    );
    await tester.pump();
    final chip = find.byKey(const ValueKey('ai-series-chip-东方Project'));
    await tester.scrollUntilVisible(
      chip,
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(chip);
    await tester.pump();
    expect(settings.aiTaggingSeriesFilter, ['东方Project']);
    await tester.tap(chip);
    await tester.pump();
    expect(settings.aiTaggingSeriesFilter, isEmpty);
  });

  testWidgets('delegates local tagging to a system foreground worker', (
    tester,
  ) async {
    final events = <String>[];
    final tempDir = Directory.systemTemp.createTempSync('aves-ai-worker-test-');
    Map<String, dynamic>? jobArgs;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      final method = call.method;
      if (method != 'learningStatus') events.add(method);
      switch (method) {
        case 'dir':
          return tempDir.path;
        case 'status':
          return {
            'installed': true,
            'loaded': false,
            'dir': tempDir.path,
            'model': OnDeviceWd14Tagger.modelFile,
            'tags': OnDeviceWd14Tagger.tagsFile,
          };
        case 'learningStatus':
          return {'ok': true, 'labels': []};
        case 'registerBackgroundCallback':
          return {'ok': true};
        case 'startBackgroundTagging':
          jobArgs = Map<String, dynamic>.from(call.arguments as Map);
          final statusFile = File(jobArgs!['statusPath'] as String);
          statusFile.writeAsStringSync(
            jsonEncode({
              'jobId': jobArgs!['jobId'],
              'state': 'completed',
              'done': 1,
              'total': 1,
              'tagged': 1,
              'empty': 0,
              'failed': 0,
              'message': '完成：1 张写了标签，0 张没认出来，0 张失败。',
              'stats': '耗时：手机本地模型 12ms',
              'updatedAt': DateTime.now().millisecondsSinceEpoch,
            }),
          );
          return {'ok': true};
        case 'cancelBackgroundTagging':
          return {'ok': true};
        case 'unload':
          return {'ok': true};
        default:
          return null;
      }
    });
    addTearDown(() async {
      await OnDeviceWd14Tagger.unload();
      messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null);
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    settings.aiTaggingUseOnDevice = true;
    settings.aiTaggingLearningEnabled = false;
    settings.aiTaggingSeriesFilter = const [];
    await appTags.clear();
    await OnDeviceWd14Tagger.unload();
    await tester.pumpWidget(
      ChangeNotifierProvider<Settings>.value(
        value: settings,
        child: MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
      ),
    );
    await tester.pumpAndSettle();
    final start = find.text('开始本地打标签');
    await tester.scrollUntilVisible(
      start,
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    events.clear();
    await tester.tap(start);
    await tester.pumpAndSettle();

    final register = events.indexOf('registerBackgroundCallback');
    final enqueue = events.indexOf('startBackgroundTagging');
    expect(register, greaterThanOrEqualTo(0));
    expect(enqueue, greaterThan(register));
    expect(
      events.where((event) => event == 'startBackgroundTagging'),
      hasLength(1),
    );
    expect(jobArgs, isNotNull);
    final jobFile = File(jobArgs!['jobPath'] as String);
    final job = jsonDecode(jobFile.readAsStringSync()) as Map<String, dynamic>;
    expect(job['entries'], hasLength(1));
    expect((job['entries'] as List).single['id'], 1);
    final jobSettings = job['settings'] as Map<String, dynamic>;
    expect(jobSettings['concurrency'], settings.aiTaggingConcurrency);
    expect(jobSettings['maxCharacters'], settings.aiTaggingMaxCharacters);
    final startButton = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, '开始本地打标签'),
    );
    expect(startButton.onPressed, isNotNull);
    expect(OnDeviceWd14Tagger.isLoaded, isFalse);
  });

  testWidgets('learns prototypes from already tagged library images', (
    tester,
  ) async {
    final learnCalls = <Map<dynamic, dynamic>>[];
    mockWd14Learning(onLearn: learnCalls.add);
    settings.aiTaggingUseOnDevice = true;
    settings.aiTaggingLearningEnabled = true;
    settings.aiTaggingUseChinese = true;
    settings.aiTaggingSeriesFilter = const [];
    settings.aiTaggingDisabledTags = const [];
    AiTagTranslation.setDisabledTags(const []);
    await appTags.clear();
    await appTags.setTags(1, {'角色|Chirizuka Ubame'});
    addTearDown(() async {
      settings.aiTaggingDisabledTags = const [];
      AiTagTranslation.setDisabledTags(const []);
      await appTags.clear();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<Settings>.value(
        value: settings,
        child: MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
      ),
    );
    await tester.pumpAndSettle();
    final learnButton = find.byKey(const ValueKey('ai-learn-existing'));
    await tester.scrollUntilVisible(
      learnButton,
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    await tester.tap(learnButton);
    await tester.pumpAndSettle();
    expect(find.text('开始学习'), findsOneWidget);
    await tester.tap(find.text('开始学习'));
    await tester.pumpAndSettle();

    expect(learnCalls, hasLength(1));
    expect(learnCalls.single['label'], '角色|Chirizuka Ubame');
    expect(learnCalls.single['positive'], isTrue);
    await tester.scrollUntilVisible(
      find.textContaining('图库角色学习完成'),
      500,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump();
    expect(find.textContaining('图库角色学习完成'), findsOneWidget);
    expect(OnDeviceWd14Tagger.isLoaded, isFalse);
  });
}
