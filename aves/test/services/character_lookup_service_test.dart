import 'dart:convert';

import 'package:aves/services/character_lookup_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('prefers the character page over an event in THBWiki results', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'thwiki.cc');
      expect(request.url.queryParameters['srsearch'], '天弓千亦');
      expect(request.url.queryParameters['srlimit'], '8');
      return http.Response(
        jsonEncode({
          'query': {
            'search': [
              {
                'title': '天弓千亦THP',
                'snippet': '<span class="searchmatch">天弓千亦</span>Only同人聚会类活动。',
              },
              {
                'title': '天弓千亦',
                'snippet':
                    '<span class="searchmatch">天弓千亦</span>（官方角色，新作） - 新作角色。',
              },
            ],
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final result = await CharacterLookupService.lookup(
      '角色|Tenkyuu Chimata',
      client: client,
    );
    expect(result, isNotNull);
    expect(result!.source, 'THBWiki');
    expect(result.title, '天弓千亦');
    expect(result.summary, contains('官方角色'));
  });

  test('looks up non-Touhou characters on Moegirl with origin=*', () async {
    final client = MockClient((request) async {
      expect(request.url.host, 'zh.moegirl.org.cn');
      expect(request.url.queryParameters['origin'], '*');
      expect(request.url.queryParameters['gsrsearch'], '初音未来');
      return http.Response(
        jsonEncode({
          'query': {
            'pages': {
              '2': {
                'index': 2,
                'title': '我去，初音未来！',
                'extract': '我去，初音未来！是网络成句，用来调侃初音未来。',
              },
              '1': {
                'index': 1,
                'title': '初音未来',
                'extract': '初音未来（Hatsune Miku）是 Crypton 推出的虚拟歌手与拟人化形象。',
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
    expect(result, isNotNull);
    expect(result!.source, '萌娘百科');
    expect(result.title, '初音未来');
    expect(result.summary, contains('虚拟歌手'));
  });

  test('falls back to Chinese Wikipedia when the other sources miss', () async {
    var moegirlCalls = 0;
    var wikipediaCalls = 0;
    final client = MockClient((request) async {
      if (request.url.host == 'zh.moegirl.org.cn') {
        moegirlCalls++;
        return http.Response(
          jsonEncode({
            'query': {'pages': <String, Object?>{}},
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      expect(request.url.host, 'zh.wikipedia.org');
      wikipediaCalls++;
      return http.Response(
        jsonEncode({
          'query': {
            'pages': {
              '123': {
                'index': 1,
                'title': 'Some Anime Character',
                'extract': 'Some Anime Character 是作品中的角色。',
              },
            },
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final result = await CharacterLookupService.lookup(
      '角色|Some Anime Character',
      client: client,
    );
    expect(moegirlCalls, 1);
    expect(wikipediaCalls, 1);
    expect(result?.source, '中文维基百科');
    expect(result?.summary, contains('作品中的角色'));
  });
}
