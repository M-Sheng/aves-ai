import 'package:aves/model/app_tags.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:aves/widgets/dialogs/ai_tagging_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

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
}
