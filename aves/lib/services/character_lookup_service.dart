import 'dart:convert';

import 'package:aves/model/ai_tag_translation.dart';
import 'package:http/http.dart' as http;

/// One online reference returned by [CharacterLookupService.lookup].
class CharacterLookupResult {
  final String title;
  final String summary;
  final String source;
  final String url;

  const new({
    required this.title,
    required this.summary,
    required this.source,
    required this.url,
  });
}

/// Looks up a character's public description to help the user confirm who a
/// label refers to before teaching the local prototype learner.
///
/// Only the character name is sent to the public wiki API; the photo, its
/// tags and the device's library never leave the phone.
class CharacterLookupService {
  static const _lookupTimeout = Duration(seconds: 7);
  static const _wikiTimeout = Duration(seconds: 4);
  static const _userAgent = 'AvesAI/1.19 (local character lookup)';
  static const _thbWikiEndpoint = 'https://thwiki.cc/api.php';
  static const _moegirlEndpoint = 'https://zh.moegirl.org.cn/api.php';
  static const _wikipediaEndpoint = 'https://zh.wikipedia.org/w/api.php';

  static Future<CharacterLookupResult?> lookup(
    String tag, {
    http.Client? client,
  }) async {
    final label = AiTagTranslation.characterLabelOf(tag);
    if (label == null || label.isEmpty) return null;
    final shown = AiTagTranslation.display(tag, chinese: true);
    final shownLeaf = shown.contains('|') ? shown.split('|').last : shown;
    final queries = <String>[];
    void addQuery(String value) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty && !queries.contains(trimmed)) {
        queries.add(trimmed);
      }
    }

    addQuery(shownLeaf);
    addQuery(label);
    final isTouhou = AiTagTranslation.seriesOf(tag).contains('东方Project');
    final httpClient = client ?? http.Client();
    final ownsClient = client == null;
    try {
      // THBWiki and Moegirl are directly reachable from mainland China.
      // Wikipedia is kept only as a last resort because it is commonly blocked
      // there and would otherwise make every lookup hang until timeout.
      for (final query in queries) {
        if (isTouhou) {
          final thb = await _lookupThbWiki(httpClient, query);
          if (thb != null) return thb;
        }
        final moegirl = await _lookupMoegirl(httpClient, query);
        if (moegirl != null) return moegirl;
      }
      for (final query in queries) {
        final wikipedia = await _lookupWikipedia(httpClient, query);
        if (wikipedia != null) return wikipedia;
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      if (ownsClient) httpClient.close();
    }
  }

  static Future<CharacterLookupResult?> _lookupThbWiki(
    http.Client client,
    String query,
  ) async {
    final uri = Uri.parse(_thbWikiEndpoint).replace(
      queryParameters: {
        'action': 'query',
        'list': 'search',
        'srsearch': query,
        'srlimit': '8',
        'format': 'json',
        'utf8': '1',
      },
    );
    final response = await client
        .get(uri, headers: const {'User-Agent': _userAgent})
        .timeout(_lookupTimeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final hits = _readList(decoded, const ['query', 'search']);
    CharacterLookupResult? best;
    var bestScore = 0;
    for (var index = 0; index < hits.length; index++) {
      final hit = hits[index];
      if (hit is! Map) continue;
      final title = '${hit['title'] ?? ''}'.trim();
      final snippet = _plainText('${hit['snippet'] ?? ''}');
      if (title.isEmpty || snippet.isEmpty) continue;
      final score =
          _scoreHit(
            title: title,
            text: snippet,
            query: query,
            preferCharacter: true,
          ) -
          index;
      if (score <= bestScore) continue;
      bestScore = score;
      best = CharacterLookupResult(
        title: title,
        summary: _truncate(snippet, 260),
        source: 'THBWiki',
        url: _pageUrl('thwiki.cc', title),
      );
    }
    return bestScore >= 20 ? best : null;
  }

  static Future<CharacterLookupResult?> _lookupMoegirl(
    http.Client client,
    String query,
  ) async {
    final uri = Uri.parse(_moegirlEndpoint).replace(
      queryParameters: {
        'action': 'query',
        'generator': 'search',
        'gsrsearch': query,
        'gsrlimit': '5',
        'prop': 'extracts',
        'exintro': '1',
        'explaintext': '1',
        'redirects': '1',
        'format': 'json',
        'utf8': '1',
        // Moegirl only serves its read API when CORS is requested this way.
        'origin': '*',
      },
    );
    final response = await client
        .get(
          uri,
          headers: const {
            'User-Agent': _userAgent,
            'Accept': 'application/json',
          },
        )
        .timeout(_lookupTimeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final pages = _readMap(decoded, const ['query', 'pages']);
    if (pages == null || pages.isEmpty) return null;
    final entries = pages.values.whereType<Map>().toList()
      ..sort(
        (a, b) => ((a['index'] as num?) ?? 99).compareTo(
          ((b['index'] as num?) ?? 99),
        ),
      );
    CharacterLookupResult? best;
    var bestScore = 0;
    for (var index = 0; index < entries.length; index++) {
      final page = entries[index];
      final title = '${page['title'] ?? ''}'.trim();
      final extract = _plainText('${page['extract'] ?? ''}');
      if (title.isEmpty || extract.isEmpty) continue;
      final score =
          _scoreHit(
            title: title,
            text: extract,
            query: query,
            preferCharacter: true,
            rejectDisambiguation: true,
          ) -
          index;
      if (score <= bestScore) continue;
      bestScore = score;
      best = CharacterLookupResult(
        title: title,
        summary: _truncate(extract, 320),
        source: '萌娘百科',
        url: _pageUrl('zh.moegirl.org.cn', title),
      );
    }
    return bestScore >= 20 ? best : null;
  }

  static Future<CharacterLookupResult?> _lookupWikipedia(
    http.Client client,
    String query,
  ) async {
    final uri = Uri.parse(_wikipediaEndpoint).replace(
      queryParameters: {
        'action': 'query',
        'generator': 'search',
        'gsrsearch': query,
        'gsrlimit': '3',
        'prop': 'extracts',
        'exintro': '1',
        'explaintext': '1',
        'redirects': '1',
        'format': 'json',
        'utf8': '1',
      },
    );
    final response = await client
        .get(uri, headers: const {'User-Agent': _userAgent})
        .timeout(_wikiTimeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final pages = _readMap(decoded, const ['query', 'pages']);
    if (pages == null || pages.isEmpty) return null;
    final entries = pages.values.whereType<Map>().toList()
      ..sort(
        (a, b) => ((a['index'] as num?) ?? 99).compareTo(
          ((b['index'] as num?) ?? 99),
        ),
      );
    for (final page in entries) {
      final title = '${page['title'] ?? ''}'.trim();
      final extract = _plainText('${page['extract'] ?? ''}');
      if (title.isEmpty || extract.isEmpty) continue;
      final score = _scoreHit(
        title: title,
        text: extract,
        query: query,
        preferCharacter: false,
        rejectDisambiguation: true,
      );
      if (score < 15) continue;
      return CharacterLookupResult(
        title: title,
        summary: _truncate(extract, 300),
        source: '中文维基百科',
        url: _pageUrl('zh.wikipedia.org', title),
      );
    }
    return null;
  }

  static int _scoreHit({
    required String title,
    required String text,
    required String query,
    required bool preferCharacter,
    bool rejectDisambiguation = false,
  }) {
    final t = _normalize(title);
    final q = _normalize(query);
    final body = text.toLowerCase();
    var score = 0;
    if (t == q) {
      score += 100;
    } else if (t.startsWith(q)) {
      score += 60;
    } else if (t.contains(q) && q.length >= 2) {
      score += 40;
    } else if (q.contains(t) && t.length >= 2) {
      score += 20;
    }
    if (body.contains(query.toLowerCase())) score += 10;
    if (preferCharacter) {
      if (body.contains('官方角色') ||
          body.contains('登场角色') ||
          body.contains('角色之一') ||
          body.contains('虚拟歌手') ||
          body.contains('拟人化')) {
        score += 25;
      } else if (body.contains('角色') ||
          body.contains('人物') ||
          body.contains('种族') ||
          body.contains('译名') ||
          body.contains('作品')) {
        score += 12;
      }
      if (RegExp(r'(同人聚会|only|thp|消歧义|可以指|网络成句|迷因|角色曲|专辑|社团)').hasMatch(body)) {
        score -= 30;
      }
    }
    if (rejectDisambiguation) {
      if (RegExp(r'(消歧义|可以指|可以指代|用语|成句)').hasMatch(body) &&
          !body.contains('角色之一')) {
        score -= 40;
      }
    }
    return score;
  }

  static String _pageUrl(String host, String title) =>
      Uri(scheme: 'https', host: host, pathSegments: [title]).toString();

  static List _readList(Object? decoded, List<String> path) {
    Object? current = decoded;
    for (final key in path) {
      if (current is Map) {
        current = current[key];
      } else {
        return const [];
      }
    }
    return current is List ? current : const [];
  }

  static Map? _readMap(Object? decoded, List<String> path) {
    Object? current = decoded;
    for (final key in path) {
      if (current is Map) {
        current = current[key];
      } else {
        return null;
      }
    }
    return current is Map ? current : null;
  }

  static String _normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[\s·・•\-_()（）:：,，.。!！?？]'), '');

  static String _plainText(String value) {
    var text = value.replaceAll(RegExp(r'<[^>]*>'), '');
    text = text.replaceAllMapped(
      RegExp(r'&#x([0-9a-fA-F]+);'),
      (match) => String.fromCharCode(int.parse(match[1]!, radix: 16)),
    );
    text = text.replaceAllMapped(
      RegExp(r'&#(\d+);'),
      (match) => String.fromCharCode(int.parse(match[1]!)),
    );
    return text
        .replaceAll('&quot;', '"')
        .replaceAll('&amp;', '&')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String _truncate(String value, int limit) =>
      value.length <= limit ? value : '${value.substring(0, limit)}…';
}
