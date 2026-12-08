import 'package:aves/model/ai_tag_translation.dart';
import 'package:aves/model/filters/container/tag_group.dart';
import 'package:aves/model/filters/covered/covered.dart';
import 'package:aves/model/filters/filters.dart';
import 'package:aves/model/settings/settings.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/widgets/common/extensions/build_context.dart';
import 'package:flutter/widgets.dart';

class TagFilter extends CollectionFilter with CoveredFilter, TagBaseFilter {
  static const type = 'tag';

  final String tag;
  late final EntryPredicate _test;

  @override
  List<Object?> get props => [tag, reversed];

  new(this.tag, {super.reversed = false}) {
    if (tag.isEmpty) {
      _test = (entry) => entry.tags.isEmpty;
    } else {
      _test = (entry) => entry.tags.contains(tag);
    }
  }

  factory fromMap(Map<String, Object?> json) {
    return TagFilter(
      json['tag'] as String,
      reversed: json['reversed'] as bool? ?? false,
    );
  }

  @override
  Map<String, Object?> toJsonMap() => {
    'type': type,
    'tag': tag,
    if (reversed) 'reversed': reversed,
  };

  @override
  EntryPredicate get positiveTest => _test;

  @override
  bool get exclusiveProp => false;

  @override
  String get universalLabel => tag;

  @override
  String getLabel(BuildContext context) {
    if (tag.isEmpty) return context.l10n.filterNoTagLabel;
    return AiTagTranslation.display(tag, chinese: settings.aiTaggingUseChinese);
  }

  @override
  Widget? iconBuilder(
    BuildContext context,
    double size, {
    bool allowGenericIcon = true,
  }) {
    return allowGenericIcon
        ? Icon(tag.isEmpty ? AIcons.tagUntagged : AIcons.tag, size: size)
        : null;
  }

  @override
  String get category => type;

  @override
  String get key => '$type-$reversed-$tag';
}
