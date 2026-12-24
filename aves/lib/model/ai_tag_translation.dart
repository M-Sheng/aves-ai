import 'package:aves/model/ai_character_series.g.dart';
import 'package:aves/model/ai_experimental_tags.dart';
import 'package:aves/model/ai_tag_zh.g.dart';

/// Localized presentation for the character labels stored in `appTags`.
///
/// The stored value remains canonical English (`角色|Hatsune Miku`) so filters,
/// semantic search and future re-tagging keep a stable key. Only the UI label
/// changes when the user selects Chinese.
class AiTagTranslation {
  static const characterRoot = '角色';
  static const _separator = '|';
  static final _variantSuffix = RegExp(r'\s*[（(][^()（）]*[)）]\s*$');
  static final _chineseCharacters = RegExp(r'[\u3400-\u9FFF\uF900-\uFAFF]');

  /// Alice Margatroid's dolls are frequently fired as separate characters.
  /// They are not useful character categories here, so drop them on input,
  /// on-device inference and existing-library migration.
  static const _discardedCharacterLabels = {'shanghai doll', 'hourai doll'};

  /// WD14 can fire a costume/category variant alongside the base character.
  /// Keep both the recognition result and stored tags under one canonical name.
  static const _characterAliases = {'tanned cirno': 'Cirno'};

  /// Experimental build: characters the user chose to permanently block.
  /// They are removed from the library and dropped again on every write.
  static Set<String> _disabledTags = <String>{};

  static const seriesOther = '其他';

  static String _normalizedKey(String value) => value
      .trim()
      .toLowerCase()
      .replaceAll('_', ' ')
      .replaceAll(RegExp(r'\s+'), ' ');

  static String _withoutVariantSuffix(String leaf) =>
      leaf.replaceFirst(_variantSuffix, '').trimRight();

  static ({String root, String leaf})? _split(String tag) {
    final index = tag.indexOf(_separator);
    if (index <= 0 || index == tag.length - 1) return null;
    return (root: tag.substring(0, index), leaf: tag.substring(index + 1));
  }

  static String display(String tag, {required bool chinese}) {
    if (!chinese) return tag;
    final parts = _split(tag);
    if (parts == null || parts.root != characterRoot) return tag;
    final translated = _lookupChinese(parts.leaf);
    return translated == null ? tag : '$characterRoot$_separator$translated';
  }

  /// Converts a manually entered character tag to the canonical stored form.
  ///
  /// Both `角色|初音未来` and `角色|Hatsune Miku` are accepted. Ambiguous names
  /// are left untouched rather than guessed.
  static String canonical(String tag) {
    final parts = _split(tag);
    if (parts == null || parts.root != characterRoot) return tag;
    final english = _canonicalEnglish(parts.leaf);
    return '$characterRoot$_separator$english';
  }

  /// Canonicalizes one tag and removes retired character categories.
  static String? normalizeTag(String tag) {
    final normalized = _normalizeBasics(tag);
    if (normalized == null || _disabledTags.contains(normalized)) return null;
    return normalized;
  }

  static String? _normalizeBasics(String tag) {
    final trimmed = tag.trim();
    if (trimmed.isEmpty) return null;
    final normalized = canonical(trimmed);
    if (isDiscarded(normalized)) return null;
    return normalized;
  }

  /// Canonicalizes a tag without consulting the disabled set. Used when a
  /// tag is added to the disabled list or re-enabled from it.
  static String? canonicalizeTag(String tag) => _normalizeBasics(tag);

  static Set<String> normalizeTags(Iterable<String> tags) =>
      tags.map(normalizeTag).whereType<String>().toSet();

  /// Replaces the disabled-tag set from stored settings. Entries are
  /// normalized so `角色|中文` and `角色|English Name` refer to one label.
  static void setDisabledTags(Iterable<String> tags) {
    _disabledTags = tags.map(_normalizeBasics).whereType<String>().toSet();
  }

  static Set<String> get disabledTags => Set.unmodifiable(_disabledTags);

  static bool isDisabled(String tag) {
    final normalized = _normalizeBasics(tag);
    return normalized != null && _disabledTags.contains(normalized);
  }

  /// Returns the canonical English leaf of a character tag, or `null` for
  /// non-character tags such as `作品|...` or `可爱`.
  static String? characterLabelOf(String tag) {
    final parts = _split(tag);
    if (parts == null || parts.root != characterRoot) return null;
    return _canonicalEnglish(parts.leaf);
  }

  static bool isCharacterTag(String tag) {
    final parts = _split(tag);
    return parts != null && parts.root == characterRoot;
  }

  /// Whether the shipped WD14 tables or the test build's bundled catalogue
  /// know this character. The extended test model now contains nine of the
  /// recent Touhou characters directly, so they no longer need a learned
  /// prototype before being treated as known.
  static bool isKnownCharacter(String tag) {
    final label = characterLabelOf(tag);
    if (label == null) return false;
    return aiCharacterTagZh.containsKey(label) ||
        aiCharacterSeries.containsKey(label) ||
        aiExperimentalCharacterTagZh.containsKey(label) ||
        aiExperimentalCharacterSeries.containsKey(label);
  }

  /// Broad source groups of a character tag. Non-character tags return an
  /// empty set; unknown characters fall into [seriesOther].
  static Set<String> seriesOf(String tag) {
    final label = characterLabelOf(tag);
    if (label == null) return const {};
    final groups = <String>{
      ...?aiExperimentalCharacterSeries[label],
      ...?aiCharacterSeries[label],
    };
    return groups.isEmpty ? const {seriesOther} : groups;
  }

  /// Applies the experimental source-group filter. Only character tags are
  /// restricted; general tags and an empty filter pass through unchanged.
  static bool matchesSeriesFilter(String tag, Iterable<String> filter) {
    final selected = filter.toSet();
    if (selected.isEmpty || !isCharacterTag(tag)) return true;
    return seriesOf(tag).any(selected.contains);
  }

  static bool containsChinese(String value) =>
      _chineseCharacters.hasMatch(value);

  /// Returns existing tags whose localized Chinese label starts with [query].
  /// Only tags already present in the library are offered as suggestions.
  static List<String> suggestExistingTags(
    Map<String, int> usage,
    String query, {
    int limit = 6,
  }) {
    final prefix = query.trim();
    if (limit <= 0 || prefix.isEmpty || !containsChinese(prefix)) {
      return const [];
    }
    final scores = <String, int>{};
    for (final entry in usage.entries) {
      final shown = display(entry.key, chinese: true);
      final leaf = _split(shown)?.leaf ?? shown;
      if (shown == prefix || leaf == prefix) continue;
      if (!shown.startsWith(prefix) && !leaf.startsWith(prefix)) continue;
      scores[shown] = (scores[shown] ?? 0) + entry.value;
    }
    final candidates = scores.keys.toList()
      ..sort((a, b) {
        final aLeaf = _split(a)?.leaf ?? a;
        final bLeaf = _split(b)?.leaf ?? b;
        final byScore = (scores[b] ?? 0).compareTo(scores[a] ?? 0);
        if (byScore != 0) return byScore;
        final byLength = aLeaf.length.compareTo(bLeaf.length);
        if (byLength != 0) return byLength;
        return a.compareTo(b);
      });
    return candidates.take(limit).toList(growable: false);
  }

  static bool isDiscarded(String tag) {
    final parts = _split(tag);
    if (parts == null || parts.root != characterRoot) return false;
    final english = _canonicalEnglish(parts.leaf);
    return _discardedCharacterLabels.contains(_normalizedKey(english));
  }

  /// Older builds could preserve a costume/PC-98 suffix in a stored tag.
  /// Canonical WD14 names drop that suffix, but translating the stored value
  /// with a base-name fallback still gives the expected Chinese display name.
  static String? _lookupChinese(String leaf) {
    final exact = aiCharacterTagZh[leaf] ?? aiExperimentalCharacterTagZh[leaf];
    if (exact != null) return exact;
    final base = _withoutVariantSuffix(leaf);
    if (base == leaf) return null;
    return aiCharacterTagZh[base] ?? aiExperimentalCharacterTagZh[base];
  }

  static String _canonicalEnglish(String leaf) {
    final base = _withoutVariantSuffix(leaf);
    final mapped =
        aiCharacterTagEnglish[leaf] ??
        aiExperimentalCharacterTagEnglish[leaf] ??
        aiCharacterTagEnglish[base] ??
        aiExperimentalCharacterTagEnglish[base] ??
        base;
    return _characterAliases[_normalizedKey(mapped)] ?? mapped;
  }
}
