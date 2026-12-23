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
  static const _timeout = Duration(seconds: 8);
  static const _userAgent = 'AvesAI/1.19 (local character lookup)';
  static const _thbWikiEndpoint = 'https://thwiki.cc/api.php';
  static const _wikipediaEndpoint = 'https://zh.wikipedia.org/w/api.php';

  static Future<CharacterLookupResult?> lookup(
    String tag, {
    http.Client? client,
  }) async {
    final label = AiTagTranslation.characterLabelOf(tag);
    if (label == null || label.isEmpty) return null;
    final shown = AiTagTranslation.display(tag, chinese: true);
    final shownLeaf = shown.contains('|') ? shown.split('|').last : shown;
    final query = shownLeaf.trim().isEmpty ? label : shownLeaf.trim();
    final isTouhou = AiTagTranslation.seriesOf(tag).contains('东方Project');
    final httpClient = client ?? http.Client();
    final ownsClient = client == null;
    try {
      if (isTouhou) {
        final thb = await _lookupThbWiki(httpClient, query);
        if (thb != null) return thb;
      }
      final wikipedia = await _lookupWikipedia(httpClient, query);
      if (wikipedia != null) return wikipedia;
      if (!isTouhou) {
        return await _lookupThbWiki(httpClient, query);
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
        'srlimit': '1',
        'format': 'json',
        'utf8': '1',
      },
    );
    final response = await client
        .get(uri, headers: const {'User-Agent': _userAgent})
        .timeout(_timeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final hits = _readList(decoded, const ['query', 'search']);
    if (hits.isEmpty) return null;
    final first = hits.first;
    if (first is! Map) return null;
    final title = '${first['title'] ?? ''}'.trim();
    final summary = _plainText('${first['snippet'] ?? ''}');
    if (title.isEmpty || summary.isEmpty) return null;
    return CharacterLookupResult(
      title: title,
      summary: _truncate(summary, 260),
      source: 'THBWiki',
      url: 'https://thwiki.cc/${Uri.encodeComponent(title)}',
    );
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
        'gsrlimit': '1',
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
        .timeout(_timeout);
    if (response.statusCode != 200) return null;
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    final pages = _readMap(decoded, const ['query', 'pages']);
    if (pages == null || pages.isEmpty) return null;
    final ordered = pages.values.whereType<Map>().toList()
      ..sort(
        (a, b) =>
            ((a['index'] as num?) ?? 0).compareTo(((b['index'] as num?) ?? 0)),
      );
    for (final page in ordered) {
      final title = '${page['title'] ?? ''}'.trim();
      final extract = _plainText('${page['extract'] ?? ''}').trim();
      if (title.isEmpty || extract.isEmpty) continue;
      return CharacterLookupResult(
        title: title,
        summary: _truncate(extract, 300),
        source: '中文维基百科',
        url: 'https://zh.wikipedia.org/wiki/${Uri.encodeComponent(title)}',
      );
    }
    return null;
  }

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

  static String _plainText(String value) => value
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll('&quot;', '"')
      .replaceAll('&amp;', '&')
      .replaceAll('&#39;', "'")
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  static String _truncate(String value, int limit) =>
      value.length <= limit ? value : '${value.substring(0, limit)}…';
}
