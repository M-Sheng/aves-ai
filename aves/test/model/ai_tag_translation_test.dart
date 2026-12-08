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
  });
}
