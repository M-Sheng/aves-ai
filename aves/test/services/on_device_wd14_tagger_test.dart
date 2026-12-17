import 'package:aves/model/entry/entry.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('on-device rules mirror the desktop publish policy', () {
    final outcome = OnDeviceWd14Tagger.outcomeFromRaw(42, {
      'characters': [
        {'key': 'hatsune_miku_(vocaloid)', 'score': 0.82},
        {'key': 'kagamine_rin_(vocaloid)', 'score': 0.58},
      ],
      'tags': [
        {'key': 'twintails', 'score': 0.91},
        {'key': 'commentary', 'score': 0.88},
      ],
      'ratings': {'explicit': 0.73, 'questionable': 0.19},
    });

    expect(outcome.ok, isTrue);
    expect(outcome.characters, {'Hatsune Miku'});
    expect(outcome.hierarchical, {'角色|Hatsune Miku'});
    expect(outcome.needsReview, isTrue);
    expect(
      outcome.tags,
      containsAll({
        '角色|Hatsune Miku',
        '作品|Vocaloid',
        '分级|R18',
        'Twintails',
        'Commentary',
      }),
    );
    expect(outcome.selectTags(), {'角色|Hatsune Miku'});
    expect(
      outcome.selectTags(includeGeneral: true),
      containsAll({
        '角色|Hatsune Miku',
        '作品|Vocaloid',
        '分级|R18',
        'Twintails',
        'Commentary',
      }),
    );
  });

  test('local tagging sends several entries in one native batch', () async {
    var batchCalls = 0;
    var singleEntryCalls = 0;
    var inferBytesCalls = 0;
    final batchSizes = <int>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'unload':
          return {'ok': true};
        case 'load':
          return {'ok': true, 'tags': 9083, 'backend': 'CPU'};
        case 'inferBatch':
          batchCalls++;
          final entries = call.arguments['entries'] as List;
          batchSizes.add(entries.length);
          final first = Map<String, dynamic>.from(entries.first as Map);
          expect(
            first['uri'],
            'content://media/external/images/media/${100 + (batchCalls - 1) * 8}',
          );
          expect(first['mimeType'], 'image/jpeg');
          return {
            'ok': true,
            'results': [
              for (var i = 0; i < entries.length; i++)
                {
                  'ok': true,
                  'fetchMs': 12,
                  'ms': 34,
                  'characters': [],
                  'tags': [],
                  'ratings': {},
                },
            ],
          };
        case 'inferEntry':
          singleEntryCalls++;
          return {'ok': false, 'error': 'expected batched native call'};
        case 'infer':
          inferBytesCalls++;
          return {'ok': false, 'error': 'legacy byte path should not be used'};
        default:
          return null;
      }
    });
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null),
    );
    await OnDeviceWd14Tagger.unload();
    AvesEntry entry(int id) => AvesEntry(
      id: id,
      uri: 'content://media/external/images/media/$id',
      path: '/storage/emulated/0/DCIM/photo_$id.jpg',
      contentId: id,
      pageId: null,
      sourceMimeType: 'image/jpeg',
      width: 1080,
      height: 1920,
      sourceRotationDegrees: 0,
      sizeBytes: 1024,
      sourceTitle: 'photo_$id',
      dateAddedSecs: id,
      dateModifiedMillis: id,
      sourceDateTakenMillis: id,
      durationMillis: null,
      trashed: false,
      origin: 0,
    );
    final entries = List.generate(20, (index) => entry(100 + index));
    final stats = AiTaggingStats();

    final outcomes = await OnDeviceWd14Tagger.tag(
      entries,
      extentDip: 448,
      threshold: 0.35,
      concurrency: 8,
      saveBatchSize: 4,
      stats: stats,
    );

    expect(batchCalls, 3);
    expect(batchSizes, [8, 8, 4]);
    expect(singleEntryCalls, 0);
    expect(inferBytesCalls, 0);
    expect(outcomes, hasLength(20));
    expect(outcomes.every((outcome) => outcome.ok), isTrue);
    expect(stats.deviceMs, 34 * 20);
    expect(stats.thumbMs, 12 * 20);
    expect(stats.thumbMethods['native'], 20);
  });
}
