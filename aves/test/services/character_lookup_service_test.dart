import 'dart:convert';

import 'package:aves/services/character_lookup_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('looks up Touhou characters on THBWiki and strips markup', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'thwiki.cc');
      expect(request.url.queryParameters['srsearch'], '琪露诺');
      return http.Response(
        jsonEncode({
          'query': {
            'search': [
              {
                'title': '琪露诺',
                'snippet': '<span class="searchmatch">琪露诺</span>是东方Project的角色 &quot;冰之妖精&quot;',
              },
            ],
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final result = await CharacterLookupService.lookup(
      '角色|Cirno',
      client: client,
    );
    expect(result, isNotNull);
    expect(result!.source, 'THBWiki');
    expect(result.title, '琪露诺');
    expect(result.summary, contains('冰之妖精'));
    expect(result.summary, isNot(contains('<span')));
  });

  test('falls back to Chinese Wikipedia for other characters', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.url.host, 'zh.wikipedia.org');
      expect(request.url.queryParameters['gsrsearch'], '初音未来');
      return http.Response(
        jsonEncode({
          'query': {
            'pages': {
              '123': {
                'index': 1,
                'title': '初音未来',
                'extract': '初音未来是 Crypton Future Media 推出的虚拟歌手。',
              },
            },
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final result = await CharacterLookupService.lookup(
      '角色|Hatsune Miku',
      client: client,
    );
    expect(calls, 1);
    expect(result?.source, '中文维基百科');
    expect(result?.summary, contains('虚拟歌手'));
  });
}
