import 'package:aves/model/ai_tag_translation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AiTagTranslation', () {
    test('keeps English as the canonical character label', () {
      expect(AiTagTranslation.canonical('角色|初音未来'), '角色|Hatsune Miku');
      expect(AiTagTranslation.canonical('角色|Hatsune Miku'), '角色|Hatsune Miku');
    });

    test('localizes only the display form', () {
      expect(
        AiTagTranslation.display('角色|Hatsune Miku', chinese: true),
        '角色|初音未来',
      );
      expect(
        AiTagTranslation.display('角色|Alice Margatroid', chinese: true),
        '角色|爱丽丝·玛格特罗伊德',
      );
      expect(
        AiTagTranslation.display('角色|Alice Margatroid (PC-98)', chinese: true),
        '角色|爱丽丝·玛格特罗伊德',
      );
      expect(
        AiTagTranslation.display('角色|Hatsune Miku', chinese: false),
        '角色|Hatsune Miku',
      );
    });

    test('does not translate non-character tags', () {
      expect(
        AiTagTranslation.display('作品|VOCALOID', chinese: true),
        '作品|VOCALOID',
      );
      expect(AiTagTranslation.display('可爱', chinese: true), '可爱');
    });

    test('leaves ambiguous character names in English', () {
      expect(AiTagTranslation.display('角色|Albedo', chinese: true), '角色|Albedo');
    });

    test('translates Himemushi Momoyo in both directions', () {
      expect(
        AiTagTranslation.display('角色|Himemushi Momoyo', chinese: true),
        '角色|姬虫百百世',
      );
      expect(AiTagTranslation.canonical('角色|姬虫百百世'), '角色|Himemushi Momoyo');
    });

    test('drops retired doll labels and merges tanned Cirno', () {
      expect(AiTagTranslation.normalizeTag('角色|Tanned Cirno'), '角色|Cirno');
      expect(AiTagTranslation.normalizeTag('角色|晒黑琪露诺'), '角色|Cirno');
      expect(
        AiTagTranslation.normalizeTag('角色|Tanned Cirno (Touhou)'),
        '角色|Cirno',
      );
      expect(AiTagTranslation.normalizeTag('角色|Shanghai Doll'), isNull);
      expect(AiTagTranslation.normalizeTag('角色|上海人形'), isNull);
      expect(AiTagTranslation.normalizeTag('角色|Hourai Doll'), isNull);
      expect(AiTagTranslation.normalizeTag('角色|蓬莱人形'), isNull);
      expect(AiTagTranslation.normalizeTag('作品|Touhou'), '作品|Touhou');
    });

    test('suggests existing Chinese tag prefixes by library usage', () {
      final usage = {
        '角色|Hatsune Miku': 3,
        '角色|Hatsune Miku (Vocaloid)': 1,
        '角色|Himemushi Momoyo': 2,
        '可爱': 5,
        '可丽饼': 2,
        'long_hair': 99,
      };
      expect(AiTagTranslation.suggestExistingTags(usage, '初'), ['角色|初音未来']);
      expect(AiTagTranslation.suggestExistingTags(usage, '角色|初'), ['角色|初音未来']);
      expect(AiTagTranslation.suggestExistingTags(usage, '姬'), ['角色|姬虫百百世']);
      expect(AiTagTranslation.suggestExistingTags(usage, '可', limit: 2), [
        '可爱',
        '可丽饼',
      ]);
      expect(AiTagTranslation.suggestExistingTags(usage, 'long'), isEmpty);
    });

    test('translates Touhou 18 and 20 characters in both directions', () {
      const pairs = {
        'Goutokuji Mike': '豪德寺三花',
        'Yamashiro Takane': '山城高岭',
        'Komakusa Sannyo': '驹草山如',
        'Tamatsukuri Misumaru': '玉造魅须丸',
        'Chirizuka Ubame': '尘塚姥芽',
        'Houjuu Chimi': '封兽魑魅',
        'Michigami Nareko': '道神驯子',
        'Asama Yuiman': '维缦·浅间',
        'Iwanaga Ariya': '磐永阿梨夜',
        'Watari Nina': '渡里妮娜',
      };
      pairs.forEach((english, chinese) {
        expect(
          AiTagTranslation.display('角色|$english', chinese: true),
          '角色|$chinese',
        );
        expect(AiTagTranslation.canonical('角色|$chinese'), '角色|$english');
      });
    });

    test('treats bundled Touhou 18 and 20 catalogue as known characters', () {
      for (final english in const [
        'Yamashiro Takane',
        'Komakusa Sannyo',
        'Tamatsukuri Misumaru',
        'Chirizuka Ubame',
        'Houjuu Chimi',
        'Michigami Nareko',
        'Asama Yuiman',
        'Iwanaga Ariya',
        'Watari Nina',
      ]) {
        expect(AiTagTranslation.isKnownCharacter('角色|$english'), isTrue);
      }
    });

    test('groups characters into broad source categories', () {
      expect(
        AiTagTranslation.seriesOf('角色|Hakurei Reimu'),
        contains('东方Project'),
      );
      expect(AiTagTranslation.seriesOf('角色|Chirizuka Ubame'), {'东方Project'});
      expect(
        AiTagTranslation.seriesOf('角色|Hatsune Miku'),
        contains('VOCALOID'),
      );
      expect(AiTagTranslation.seriesOf('角色|Albedo'), contains('原神'));
      expect(AiTagTranslation.seriesOf('角色|Unknown Character'), {'其他'});
      expect(AiTagTranslation.seriesOf('可爱'), isEmpty);
      expect(
        AiTagTranslation.matchesSeriesFilter('角色|Hakurei Reimu', {'东方Project'}),
        isTrue,
      );
      expect(
        AiTagTranslation.matchesSeriesFilter('角色|Hakurei Reimu', {'原神'}),
        isFalse,
      );
      expect(AiTagTranslation.matchesSeriesFilter('可爱', {'原神'}), isTrue);
      expect(
        AiTagTranslation.matchesSeriesFilter('角色|Hakurei Reimu', const {}),
        isTrue,
      );
    });

    test('drops permanently disabled tags and their aliases', () {
      addTearDown(() => AiTagTranslation.setDisabledTags(const []));
      AiTagTranslation.setDisabledTags(['角色|琪露诺', '可爱']);
      expect(AiTagTranslation.normalizeTag('角色|Cirno'), isNull);
      expect(AiTagTranslation.normalizeTag('角色|Tanned Cirno'), isNull);
      expect(AiTagTranslation.normalizeTag('可爱'), isNull);
      expect(
        AiTagTranslation.normalizeTag('角色|Hatsune Miku'),
        '角色|Hatsune Miku',
      );
      expect(AiTagTranslation.disabledTags, contains('角色|Cirno'));
      expect(AiTagTranslation.disabledTags, contains('可爱'));
    });
  });
}
