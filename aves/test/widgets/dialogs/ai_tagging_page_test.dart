import 'package:aves/model/app_tags.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:aves/widgets/dialogs/ai_tagging_page.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite/sqflite.dart' as sql;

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

  testWidgets('restores empty results after reopening and retries modified images', (tester) async {
    mockWd14(installed: true, onLoad: () {});
    settings.aiTaggingUseOnDevice = true;
    final profile = 'wd14:${settings.aiTaggingMinScore}:${settings.aiTaggingIncludeGeneral}:${settings.aiTaggingMaxCharacters}';
    sql.databaseFactory = sql.databaseFactorySqflitePlugin;
    addTearDown(() => sql.databaseFactory = null);
    const channel = MethodChannel('com.tekartik.sqflite');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'getDatabasesPath':
          return '/tmp';
        case 'openDatabase':
          return {'id': 1};
        case 'query':
          if (call.arguments['sql'].toString().contains('user_version')) {
            return {
              'columns': ['user_version'],
              'rows': [
                [1],
              ],
            };
          }
          return {
            'columns': ['id', 'modified', 'profile'],
            'rows': [
              [71, 71, profile],
              [72, 1, profile],
              [73, 73, 'other'],
            ],
          };
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    for (var i = 0; i < 2; i++) {
      await tester.pumpWidget(MaterialApp(home: AiTaggingPage(entries: [entry(71), entry(72), entry(73)])));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.text('1 / 3'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });
  testWidgets('opening AI tagging does not load the installed model', (
    tester,
  ) async {
    var loadCalls = 0;
    mockWd14(installed: true, onLoad: () => loadCalls++);
    settings.aiTaggingUseOnDevice = true;

    await tester.pumpWidget(
      MaterialApp(home: AiTaggingPage(entries: [entry(1)])),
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
}
