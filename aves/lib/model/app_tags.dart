import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/services/common/services.dart';
import 'package:flutter/foundation.dart';

final AppTags appTags = AppTags._private();

/// Tags the app derives by itself - typically from an AI tagger - kept
/// deliberately *out* of the media files.
///
/// Aves has no tag store of its own: [AvesEntry.fileTags] is parsed from the
/// file's `dc:subject`, and the tag editor writes any change straight back into
/// the file (see `metadata_edition.dart`). That is exactly what this class
/// avoids. App tags live in their own DB table, are unioned in for display and
/// filtering, and are never part of what gets written back - so tagging a photo
/// leaves its bytes, its mtime and its inode untouched.
class AppTags with ChangeNotifier {
  /// the separator Aves itself uses for `dc:subject`
  static const separator = ';';

  Map<int, Set<String>> _byEntry = {};
  Map<String, int>? _usageCountsCache;

  /// bumped on every change, so an [AvesEntry] can tell whether the tags it
  /// cached are still valid without having to listen to this store
  int _generation = 0;

  int get generation => _generation;

  new _private() {
    if (kFlutterMemoryAllocationsEnabled) {
      ChangeNotifier.maybeDispatchObjectCreation(this);
    }
  }

  Future<void> init() async {
    _usageCountsCache = null;
    if (settings.initialized) {
      AiTagTranslation.setDisabledTags(settings.aiTaggingDisabledTags);
    }
    final stored = await localMediaDb.loadAppTags();
    final normalized = <int, Set<String>>{};
    final toSave = <int, String>{};
    final toRemove = <int>{};
    stored.forEach((id, raw) {
      final previous = raw.split(separator).where((v) => v.isNotEmpty).toSet();
      final current = AiTagTranslation.normalizeTags(previous);
      if (current.isEmpty) {
        if (previous.isNotEmpty) toRemove.add(id);
        return;
      }
      normalized[id] = current;
      final encoded = (current.toList()..sort()).join(separator);
      if (encoded != raw) toSave[id] = encoded;
    });
    _byEntry = normalized;
    if (toSave.isNotEmpty) await localMediaDb.saveAppTags(toSave);
    if (toRemove.isNotEmpty) await localMediaDb.removeAppTags(toRemove);
  }

  /// Reloads tags written by another engine/isolate sharing the same DB.
  Future<void> reload() async {
    await init();
    _generation++;
    notifyListeners();
  }

  int get entryCount => _byEntry.length;

  /// every tag in the store, for the tag filter grid
  Set<String> get allTags =>
      Set.unmodifiable(_byEntry.values.expand((v) => v).toSet());

  Set<String> tagsOf(int entryId) => _byEntry[entryId] ?? const {};

  bool anyOf(int entryId) => _byEntry[entryId]?.isNotEmpty ?? false;

  Map<String, int> get _usageCounts {
    final cached = _usageCountsCache;
    if (cached != null) return cached;
    final counts = <String, int>{};
    for (final tags in _byEntry.values) {
      for (final tag in tags) {
        counts[tag] = (counts[tag] ?? 0) + 1;
      }
    }
    return _usageCountsCache = counts;
  }

  /// Existing tags with a Chinese display prefix, ordered by library usage.
  List<String> suggestTags(String input, {int limit = 6}) =>
      AiTagTranslation.suggestExistingTags(_usageCounts, input, limit: limit);

  Future<void> setTags(int entryId, Set<String> tags) =>
      setTagsById({entryId: tags});

  Future<void> addTags(int entryId, Set<String> tags) =>
      addTagsById({entryId: tags});

  /// Permanently blocks [tag]: removes it from every entry, persists the
  /// disabled list in settings and filters it out of all future tagging,
  /// manual writes and suggestions.
  Future<bool> disableTag(String tag) async {
    final normalized = AiTagTranslation.canonicalizeTag(tag);
    if (normalized == null) return false;
    final stored = settings.initialized
        ? settings.aiTaggingDisabledTags
        : AiTagTranslation.disabledTags;
    final disabled = {...stored, normalized}.toList()..sort();
    if (settings.initialized) {
      settings.aiTaggingDisabledTags = disabled;
    }
    AiTagTranslation.setDisabledTags(disabled);
    final writes = <int, Set<String>>{};
    _byEntry.forEach((id, tags) {
      if (tags.contains(normalized)) {
        writes[id] = {...tags}..remove(normalized);
      }
    });
    if (writes.isEmpty) {
      _generation++;
      notifyListeners();
    } else {
      await setTagsById(writes);
    }
    return true;
  }

  /// Removes [tag] from the disabled list so it can be tagged again.
  Future<bool> enableTag(String tag) async {
    final normalized = AiTagTranslation.canonicalizeTag(tag);
    if (normalized == null) return false;
    final stored = settings.initialized
        ? settings.aiTaggingDisabledTags
        : AiTagTranslation.disabledTags;
    final current = stored
        .map(AiTagTranslation.canonicalizeTag)
        .whereType<String>()
        .toSet();
    if (!current.remove(normalized)) return false;
    final disabled = current.toList()..sort();
    if (settings.initialized) {
      settings.aiTaggingDisabledTags = disabled;
    }
    AiTagTranslation.setDisabledTags(disabled);
    return true;
  }

  /// Batch variant, used by the tagger so a whole run commits as few times as
  /// possible. An empty set removes the row.
  Future<void> setTagsById(Map<int, Set<String>> tagsById) async {
    final toSave = <int, String>{};
    final toRemove = <int>{};
    tagsById.forEach((id, tags) {
      final cleaned = AiTagTranslation.normalizeTags(tags);
      if (cleaned.isEmpty) {
        if (_byEntry.remove(id) != null) {
          toRemove.add(id);
        }
      } else {
        _byEntry[id] = cleaned;
        toSave[id] = (cleaned.toList()..sort()).join(separator);
      }
    });
    if (toSave.isEmpty && toRemove.isEmpty) return;
    _usageCountsCache = null;

    if (toSave.isNotEmpty) {
      await localMediaDb.saveAppTags(toSave);
    }
    if (toRemove.isNotEmpty) {
      await localMediaDb.removeAppTags(toRemove);
    }

    _generation++;
    notifyListeners();
  }

  Future<void> addTagsById(Map<int, Set<String>> tagsById) => setTagsById(
    tagsById.map((id, tags) => MapEntry(id, {...tagsOf(id), ...tags})),
  );

  Future<void> removeEntries(Iterable<int> entryIds) =>
      removeIds(entryIds.toSet());

  Future<void> removeIds(Set<int> entryIds) async {
    final removed = entryIds.where(_byEntry.containsKey).toSet();
    if (removed.isEmpty) return;
    _usageCountsCache = null;

    await localMediaDb.removeAppTags(removed);
    removed.forEach(_byEntry.remove);

    _generation++;
    notifyListeners();
  }

  Future<void> clear() async {
    await localMediaDb.clearAppTags();
    _byEntry.clear();
    _usageCountsCache = null;

    _generation++;
    notifyListeners();
  }
}
