import 'package:aves/model/source/section_keys.dart';
import 'package:aves/widgets/common/grid/sections/layout/fixed_extent_section_layout.dart';
import 'package:aves/widgets/common/grid/sections/layout/fixed_extent_sectioned_list_layout.dart';
import 'package:aves/widgets/common/grid/sections/list_layout.dart';
import 'package:aves/widgets/common/grid/sections/section_layout.dart';
import 'package:aves/widgets/common/grid/sliver.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

SectionedListLayout<int> _buildLayout(Map<SectionKey, List<int>> sections) {
  const columnCount = 4;
  const tileHeight = 100.0;
  const spacing = 2.0;
  var currentIndex = 0;
  var currentOffset = 0.0;
  final sectionLayouts = <SectionLayout>[];

  for (final entry in sections.entries) {
    final rowCount = (entry.value.length / columnCount).ceil();
    final firstIndex = currentIndex;
    currentIndex += 1 + rowCount;
    final lastIndex = currentIndex - 1;
    final minOffset = currentOffset;
    currentOffset += rowCount * tileHeight + (rowCount - 1) * spacing;
    final maxOffset = currentOffset;
    sectionLayouts.add(
      FixedExtentSectionLayout(
        sectionKey: entry.key,
        firstIndex: firstIndex,
        lastIndex: lastIndex,
        minOffset: minOffset,
        maxOffset: maxOffset,
        headerExtent: 0,
        tileHeight: tileHeight,
        spacing: spacing,
        builder: (context, index) => const SizedBox(height: tileHeight),
      ),
    );
  }

  return FixedExtentSectionedListLayout<int>(sections: sections, showHeaders: false, columnCount: columnCount, tileWidth: 100, tileHeight: tileHeight, spacing: spacing, horizontalPadding: 0, sectionLayouts: sectionLayouts);
}

void main() {
  testWidgets('sectioned sliver survives shrinking a large collection while scrolled', (tester) async {
    final sections = <SectionKey, List<int>>{};
    for (var section = 0; section < 20; section++) {
      sections[EntryAlbumSectionKey('album-$section')] = List.generate(100, (i) => section * 100 + i);
    }
    final layout = ValueNotifier(_buildLayout(sections));
    final controller = ScrollController();
    addTearDown(() {
      controller.dispose();
      layout.dispose();
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<ValueNotifier<SectionedListLayout<int>>>.value(
        value: layout,
        child: Consumer<ValueNotifier<SectionedListLayout<int>>>(
          builder: (context, layoutNotifier, _) => Provider<SectionedListLayout<int>>.value(
            value: layoutNotifier.value,
            child: MaterialApp(
              home: CustomScrollView(controller: controller, slivers: const [SectionedListSliver<int>()]),
            ),
          ),
        ),
      ),
    );

    controller.jumpTo(3200);
    await tester.pump();
    expect(controller.offset, greaterThan(0));

    layout.value = _buildLayout({
      const EntryAlbumSectionKey('remaining'): [1, 2, 3],
    });
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(controller.offset, lessThanOrEqualTo(controller.position.maxScrollExtent));
    expect(find.byType(SizedBox), findsWidgets);
  });
}
