import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yesplaymusic/data.dart';
import 'package:yesplaymusic/pages/artist.dart';
import 'package:yesplaymusic/state.dart';

import 'pages_smoke_test.dart' show appFor, prepareEnv;

void main() {
  late AppState app;

  setUp(() async {
    await prepareEnv();
    app = AppState();
  });

  tearDown(() => app.dispose());

  testWidgets('sticky header aligns action buttons to the right edge', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final data = ArtistData(
      name: 'MeLo_绿萝组',
      avatar: '',
      follow: (_) async {},
      hot: [
        for (var i = 0; i < 12; i++)
          Track(
            title: 'Song $i',
            artist: 'MeLo_绿萝组',
            album: 'Album',
            cover: '',
            seconds: 180,
          ),
      ],
    );

    await tester.pumpWidget(
      appFor(
        app,
        locale: const Locale('en'),
        child: ArtistPage(data: data),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    // Scroll down past the 200px threshold so the sticky header slides in.
    final scroll = find.byType(SingleChildScrollView);
    await tester.drag(scroll, const Offset(0, -400));
    await tester.pump(const Duration(milliseconds: 300));

    final pageRight = tester.getRect(find.byType(ArtistPage)).right;

    // Two 'Follow' buttons exist: hero header and sticky header.
    final followButtons = find.text('Follow');
    expect(followButtons, findsNWidgets(2));

    // The sticky header button sits near the top (height 80).
    Rect? stickyFollowRect;
    for (var i = 0; i < 2; i++) {
      final rect = tester.getRect(followButtons.at(i));
      if (rect.top >= 0 && rect.bottom <= 80) {
        stickyFollowRect = rect;
      }
    }
    expect(stickyFollowRect, isNotNull);
    // Horizontal padding is 40px on each side; the Follow button's right edge
    // (including its horizontal button padding) should sit near pageRight - 40.
    expect(stickyFollowRect!.right, greaterThan(pageRight - 90));
  });
}
