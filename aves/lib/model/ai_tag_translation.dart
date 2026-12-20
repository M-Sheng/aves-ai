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

  /// Alice Margatroid's dolls are frequently fired as separate characters.
  /// They are not useful character categories here, so drop them on input,
  /// on-device inference and existing-library migration.
  static const _discardedCharacterLabels = {'shanghai doll', 'hourai doll'};

  /// WD14 can fire a costume/category variant alongside the base character.
  /// Keep both the recognition result and stored tags under one canonical name.
  static const _characterAliases = {'tanned cirno': 'Cirno'};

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
    final trimmed = tag.trim();
    if (trimmed.isEmpty) return null;
    final normalized = canonical(trimmed);
    if (isDiscarded(normalized)) return null;
    return normalized;
  }

  static Set<String> normalizeTags(Iterable<String> tags) =>
      tags.map(normalizeTag).whereType<String>().toSet();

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
    final exact = aiCharacterTagZh[leaf];
    if (exact != null) return exact;
    final base = _withoutVariantSuffix(leaf);
    return base == leaf ? null : aiCharacterTagZh[base];
  }

  static String _canonicalEnglish(String leaf) {
    final base = _withoutVariantSuffix(leaf);
    final mapped =
        aiCharacterTagEnglish[leaf] ?? aiCharacterTagEnglish[base] ?? base;
    return _characterAliases[_normalizedKey(mapped)] ?? mapped;
  }
}
