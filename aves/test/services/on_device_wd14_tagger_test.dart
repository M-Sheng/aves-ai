import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/entry/entry.dart';
import 'package:aves/services/ai_tagging_service.dart';
import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:flutter_test/flutter_test.dart';

AvesEntry _entry(int id) => AvesEntry(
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
    var backgroundStarts = 0;
    var backgroundStops = 0;
    final batchSizes = <int>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'beginBackground':
          backgroundStarts++;
          return {'ok': true};
        case 'endBackground':
          backgroundStops++;
          return {'ok': true};
        case 'unload':
          return {'ok': true};
        case 'load':
          return {'ok': true, 'tags': 10870, 'backend': 'CPU×4线程（节能）'};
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
          expect(first['targetPixels'], 256);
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
    final entries = List.generate(20, (index) => _entry(100 + index));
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
    expect(backgroundStarts, 1);
    expect(backgroundStops, 1);
  });

  test('filters Alice dolls and merges tanned Cirno before ranking', () {
    final outcome = OnDeviceWd14Tagger.outcomeFromRaw(7, {
      'characters': [
        {'key': 'shanghai_doll', 'score': 0.99},
        {'key': 'hourai_doll', 'score': 0.98},
        {'key': 'tanned_cirno', 'score': 0.93},
        {'key': 'cirno', 'score': 0.87},
        {'key': 'himemushi_momoyo', 'score': 0.76},
        {'key': 'hatsune_miku_(vocaloid)', 'score': 0.75},
      ],
      'tags': const [],
      'ratings': const {},
    });

    expect(outcome.characters, {'Cirno', 'Himemushi Momoyo', 'Hatsune Miku'});
    expect(outcome.hierarchical, {
      '角色|Cirno',
      '角色|Himemushi Momoyo',
      '角色|Hatsune Miku',
    });
    expect(outcome.selectTags(), {
      '角色|Cirno',
      '角色|Himemushi Momoyo',
      '角色|Hatsune Miku',
    });
    expect(
      outcome.tags,
      isNot(
        anyOf(
          contains('角色|Shanghai Doll'),
          contains('角色|Hourai Doll'),
          contains('角色|Tanned Cirno'),
        ),
      ),
    );
  });

  test('recognises bundled Touhou 18 and 20 characters directly', () {
    final outcome = OnDeviceWd14Tagger.outcomeFromRaw(9, {
      'characters': [
        {'key': 'yamashiro_takane', 'score': 0.93},
        {'key': 'komakusa_sannyo', 'score': 0.91},
        {'key': 'tamatsukuri_misumaru', 'score': 0.89},
        {'key': 'chirizuka_ubame', 'score': 0.88},
        {'key': 'houjuu_chimi', 'score': 0.86},
        {'key': 'michigami_nareko', 'score': 0.85},
        {'key': 'asama_yuiman', 'score': 0.84},
        {'key': 'iwanaga_ariya', 'score': 0.83},
        {'key': 'watari_nina', 'score': 0.82},
      ],
      'tags': const [],
      'ratings': const {},
    }, maxCharacters: 9);

    expect(outcome.characters, {
      'Yamashiro Takane',
      'Komakusa Sannyo',
      'Tamatsukuri Misumaru',
      'Chirizuka Ubame',
      'Houjuu Chimi',
      'Michigami Nareko',
      'Asama Yuiman',
      'Iwanaga Ariya',
      'Watari Nina',
    });
    expect(outcome.hierarchical, contains('角色|Chirizuka Ubame'));
    expect(AiTagTranslation.isKnownCharacter('角色|Chirizuka Ubame'), isTrue);
  });

  test('allows more than three characters when configured', () {
    final raw = {
      'characters': [
        {'key': 'hatsune_miku_(vocaloid)', 'score': 0.95},
        {'key': 'kagamine_rin_(vocaloid)', 'score': 0.94},
        {'key': 'kagamine_len_(vocaloid)', 'score': 0.93},
        {'key': 'megurine_luka_(vocaloid)', 'score': 0.92},
        {'key': 'meiko_(vocaloid)', 'score': 0.91},
        {'key': 'kaito_(vocaloid)', 'score': 0.90},
      ],
      'tags': const [],
      'ratings': const {},
    };

    expect(OnDeviceWd14Tagger.outcomeFromRaw(8, raw).characters, hasLength(3));
    expect(
      OnDeviceWd14Tagger.outcomeFromRaw(8, raw, maxCharacters: 6).characters,
      hasLength(6),
    );
  });

  test('native cancellation stops a batch after the current image', () async {
    var batchCalls = 0;
    var cancelCalls = 0;
    var backgroundStarts = 0;
    var backgroundStops = 0;
    final progress = <int>[];
    final saved = <AiTaggingOutcome>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'beginBackground':
          backgroundStarts++;
          return {'ok': true};
        case 'endBackground':
          backgroundStops++;
          return {'ok': true};
        case 'unload':
          return {'ok': true};
        case 'load':
          return {'ok': true, 'tags': 10870, 'backend': 'CPU×4线程（节能）'};
        case 'cancel':
          cancelCalls++;
          return {'ok': true};
        case 'inferBatch':
          batchCalls++;
          final entries = call.arguments['entries'] as List;
          expect(entries, hasLength(16));
          return {
            'ok': true,
            'cancelled': true,
            'results': [
              {
                'ok': true,
                'fetchMs': 5,
                'ms': 40,
                'characters': [],
                'tags': [],
                'ratings': {},
              },
            ],
          };
        default:
          return null;
      }
    });
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null),
    );
    await OnDeviceWd14Tagger.unload();
    final entries = List.generate(16, (index) => _entry(200 + index));

    final outcomes = await OnDeviceWd14Tagger.tag(
      entries,
      extentDip: 256,
      threshold: 0.35,
      concurrency: 16,
      saveBatchSize: 4,
      onProgress: (done, total) => progress.add(done),
      onOutcomes: (batch) async => saved.addAll(batch),
    );
    await OnDeviceWd14Tagger.cancel();

    expect(batchCalls, 1);
    expect(cancelCalls, 1);
    expect(outcomes, hasLength(1));
    expect(saved, hasLength(1));
    expect(progress, [1]);
    expect(backgroundStarts, 1);
    expect(backgroundStops, 1);
  });

  test('applies learned positives, negatives and source filtering', () {
    final outcome = OnDeviceWd14Tagger.outcomeFromRaw(20, {
      'characters': [
        {'key': 'hakurei_reimu_(touhou)', 'score': 0.93},
        {'key': 'cirno', 'score': 0.91},
        {'key': 'hatsune_miku_(vocaloid)', 'score': 0.90},
      ],
      'tags': const [],
      'ratings': const {},
      'learned': ['角色|Chirizuka Ubame', '角色|Hatsune Miku'],
      'suppressed': ['角色|Cirno'],
    });
    expect(outcome.characters, {
      'Hakurei Reimu',
      'Hatsune Miku',
      'Chirizuka Ubame',
    });
    expect(outcome.tags, isNot(contains('角色|Cirno')));

    final touhouOnly = OnDeviceWd14Tagger.outcomeFromRaw(
      21,
      {
        'characters': [
          {'key': 'hakurei_reimu_(touhou)', 'score': 0.93},
          {'key': 'hatsune_miku_(vocaloid)', 'score': 0.90},
        ],
        'tags': const [],
        'ratings': const {},
        'learned': ['角色|Chirizuka Ubame'],
        'suppressed': const [],
      },
      seriesFilter: {'东方Project'},
    );
    expect(touhouOnly.characters, {'Hakurei Reimu', 'Chirizuka Ubame'});
  });

  test(
    'batch tagging forwards the learning flag and parses learned results',
    () async {
      Map<String, dynamic>? batchArgs;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
        call,
      ) async {
        switch (call.method) {
          case 'unload':
          case 'beginBackground':
          case 'endBackground':
            return {'ok': true};
          case 'load':
            return {'ok': true, 'tags': 10870, 'backend': 'CPU'};
          case 'inferBatch':
            batchArgs = Map<String, dynamic>.from(call.arguments as Map);
            return {
              'ok': true,
              'results': [
                {
                  'ok': true,
                  'fetchMs': 1,
                  'ms': 2,
                  'characters': [],
                  'tags': [],
                  'ratings': {},
                  'learned': ['角色|Chirizuka Ubame'],
                  'suppressed': [],
                },
              ],
            };
          default:
            return null;
        }
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          OnDeviceWd14Tagger.channel,
          null,
        ),
      );
      await OnDeviceWd14Tagger.unload();

      final outcomes = await OnDeviceWd14Tagger.tag(
        [_entry(300)],
        extentDip: 256,
        threshold: 0.35,
        learning: true,
        seriesFilter: {'东方Project'},
      );
      expect(batchArgs?['learning'], isTrue);
      expect(outcomes.single.characters, {'Chirizuka Ubame'});
    },
  );

  test('learnExample sends the canonical label and polarity', () async {
    Map<dynamic, dynamic>? learnArgs;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'unload':
          return {'ok': true};
        case 'load':
          return {'ok': true, 'tags': 10870, 'backend': 'CPU'};
        case 'learnExample':
          learnArgs = Map<dynamic, dynamic>.from(call.arguments as Map);
          return {'ok': true, 'positive': 1, 'negative': 0};
        default:
          return null;
      }
    });
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null),
    );
    await OnDeviceWd14Tagger.unload();

    final result = await OnDeviceWd14Tagger.learnExample(
      _entry(301),
      '角色|Chirizuka Ubame',
      positive: true,
    );
    expect(result['positive'], 1);
    expect(learnArgs?['label'], '角色|Chirizuka Ubame');
    expect(learnArgs?['positive'], isTrue);
    expect((learnArgs?['entry'] as Map)['targetPixels'], 256);
  });

  test('foreground-service session is idempotent and ends once', () async {
    var starts = 0;
    var stops = 0;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, (
      call,
    ) async {
      switch (call.method) {
        case 'beginBackground':
          starts++;
          return {'ok': true};
        case 'endBackground':
          stops++;
          return {'ok': true};
        default:
          return null;
      }
    });
    addTearDown(() async {
      await OnDeviceWd14Tagger.endBackground();
      messenger.setMockMethodCallHandler(OnDeviceWd14Tagger.channel, null);
    });
    await OnDeviceWd14Tagger.endBackground();
    starts = 0;
    stops = 0;

    expect(await OnDeviceWd14Tagger.beginBackground(), isTrue);
    expect(await OnDeviceWd14Tagger.beginBackground(), isFalse);
    await OnDeviceWd14Tagger.endBackground();
    await OnDeviceWd14Tagger.endBackground();
    expect(starts, 1);
    expect(stops, 1);
  });
}
