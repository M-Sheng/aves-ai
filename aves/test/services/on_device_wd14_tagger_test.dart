import 'package:aves/services/on_device_wd14_tagger.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
}
