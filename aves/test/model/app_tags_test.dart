import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/app_tags.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/common/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../common.dart';
import '../fake/db.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(setUpAllServices);
  setUp(setUpServices);
  tearDownAll(tearDownAllServices);

  test('migrates old doll tags and merges tanned Cirno on load', () async {
    final db = localMediaDb as FakeAvesDb;
    await appTags.clear();
    addTearDown(appTags.clear);

    db.appTags[1] =
        '角色|Tanned Cirno;角色|Shanghai Doll;角色|Hourai Doll;角色|Cirno;作品|Touhou';
    db.appTags[2] = '角色|Hourai Doll';
    db.appTags[4] = '角色|Hatsune Miku';

    await appTags.init();
    expect(appTags.tagsOf(1), {'角色|Cirno', '作品|Touhou'});
    expect(db.appTags[1], '作品|Touhou;角色|Cirno');
    expect(appTags.tagsOf(2), isEmpty);
    expect(db.appTags.containsKey(2), isFalse);
    expect(appTags.suggestTags('初'), ['角色|初音未来']);

    await appTags.setTagsById({
      3: {'角色|晒黑琪露诺', '角色|姬虫百百世'},
    });
    expect(appTags.tagsOf(3), {'角色|Cirno', '角色|Himemushi Momoyo'});
    expect(appTags.suggestTags('姬'), ['角色|姬虫百百世']);
  });

  test('permanently disables a tag across the library and restores it', () async {
    final db = localMediaDb as FakeAvesDb;
    await appTags.clear();
    settings.aiTaggingDisabledTags = const [];
    AiTagTranslation.setDisabledTags(const []);
    addTearDown(() async {
      settings.aiTaggingDisabledTags = const [];
      AiTagTranslation.setDisabledTags(const []);
      await appTags.clear();
    });

    db.appTags[11] = '角色|Cirno;可爱';
    db.appTags[12] = '角色|Cirno';
    db.appTags[13] = '角色|Hatsune Miku';
    await appTags.init();
    expect(appTags.tagsOf(11), {'角色|Cirno', '可爱'});
    expect(appTags.suggestTags('琪'), ['角色|琪露诺']);

    expect(await appTags.disableTag('角色|琪露诺'), isTrue);
    expect(settings.aiTaggingDisabledTags, ['角色|Cirno']);
    expect(AiTagTranslation.disabledTags, {'角色|Cirno'});
    expect(appTags.tagsOf(11), {'可爱'});
    expect(appTags.tagsOf(12), isEmpty);
    expect(db.appTags.containsKey(12), isFalse);
    expect(appTags.suggestTags('琪'), isEmpty);

    await appTags.setTagsById({
      14: {'角色|Cirno', '角色|Hatsune Miku'},
    });
    expect(appTags.tagsOf(14), {'角色|Hatsune Miku'});

    // Re-opening the library keeps filtering the disabled label from old rows.
    db.appTags[15] = '角色|Cirno;可爱';
    await appTags.init();
    expect(appTags.tagsOf(15), {'可爱'});
    expect(db.appTags[15], '可爱');

    expect(await appTags.enableTag('角色|琪露诺'), isTrue);
    expect(settings.aiTaggingDisabledTags, isEmpty);
    expect(AiTagTranslation.disabledTags, isEmpty);
    await appTags.setTagsById({
      16: {'角色|Cirno'},
    });
    expect(appTags.tagsOf(16), {'角色|Cirno'});
  });
}
