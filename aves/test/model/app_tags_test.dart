import 'package:aves/model/app_tags.dart';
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
}
