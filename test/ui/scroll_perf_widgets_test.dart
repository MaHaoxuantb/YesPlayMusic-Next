import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yesplaymusic/cover_color.dart';
import 'package:yesplaymusic/ui.dart';

void main() {
  group('PopOnChange', () {
    testWidgets('does not animate on initial mount, animates on value change', (
      tester,
    ) async {
      var liked = true;
      late StateSetter setHostState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: StatefulBuilder(
            builder: (_, setState) {
              setHostState = setState;
              return PopOnChange(
                value: liked,
                begin: liked ? 1.4 : 0.8,
                duration: const Duration(milliseconds: 400),
                child: const SizedBox(width: 16, height: 16),
              );
            },
          ),
        ),
      );

      // On initial mount no Ticker or Transform is created.
      expect(tester.binding.transientCallbackCount, 0);
      expect(find.byType(Transform), findsNothing);

      setHostState(() => liked = false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(Transform), findsOneWidget);

      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
    });
  });

  group('Tap scroll-deferred hover', () {
    testWidgets(
      'defers hover rebuilds while scrolling and applies hover once settled',
      (tester) async {
        final controller = ScrollController();
        addTearDown(controller.dispose);
        final hoveredRows = <int>{};
        var hoverBuilds = 0;

        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: const MediaQueryData(size: Size(400, 300)),
              child: ListView.builder(
                controller: controller,
                itemCount: 100,
                itemExtent: 40,
                itemBuilder: (_, i) => Tap(
                  onTap: () {},
                  onHover: (h) {
                    if (h) {
                      hoveredRows.add(i);
                    } else {
                      hoveredRows.remove(i);
                    }
                  },
                  builder: (_, h, _) {
                    if (h) hoverBuilds++;
                    return SizedBox(height: 40, child: Text('Row $i'));
                  },
                ),
              ),
            ),
          ),
        );

        final pointer = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
        );
        await pointer.addPointer(location: const Offset(100, 100));
        await tester.pump();
        expect(hoveredRows, {2});
        final buildsBeforeScroll = hoverBuilds;

        // Start a fling scroll while the mouse remains stationary over the list.
        await tester.fling(find.byType(ListView), const Offset(0, -1200), 4000);
        // Mid-fling: rows passing under the stationary pointer must not trigger
        // hover rebuilds while scrolling is active.
        await tester.pump(const Duration(milliseconds: 16));
        await tester.pump(const Duration(milliseconds: 16));
        expect(hoverBuilds, buildsBeforeScroll);

        // Once momentum settles, hover catches up on the single row under the cursor.
        await tester.pumpAndSettle();
        expect(hoveredRows.length, 1);
      },
    );
  });

  group('CoverPaletteBuilder', () {
    testWidgets('rebuilds only when its own cover resolves', (tester) async {
      CoverColors.instance.clear();
      CoverColors.instance.debugExtractor = (id) async =>
          CoverPalette.fromColor(const Color(0xFF335577));
      addTearDown(() {
        CoverColors.instance.debugExtractor = null;
        CoverColors.instance.clear();
      });

      var buildsA = 0;
      var buildsB = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              CoverPaletteBuilder(
                coverId: 'cover-a',
                builder: (_, p) {
                  buildsA++;
                  return Text('A:${p != null}');
                },
              ),
              CoverPaletteBuilder(
                coverId: 'cover-b',
                builder: (_, p) {
                  buildsB++;
                  return Text('B:${p != null}');
                },
              ),
            ],
          ),
        ),
      );
      expect(buildsA, 1);
      expect(buildsB, 1);

      // Let both resolve, then trigger an unrelated cover extraction.
      await tester.pump(const Duration(milliseconds: 100));
      final resolvedBuildsA = buildsA;
      final resolvedBuildsB = buildsB;

      CoverColors.instance.peek('cover-unrelated');
      await tester.pump(const Duration(milliseconds: 100));
      expect(buildsA, resolvedBuildsA);
      expect(buildsB, resolvedBuildsB);
    });
  });
}
