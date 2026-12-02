import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yesplaymusic/l10n/l10n.dart';
import 'package:yesplaymusic/pages/library.dart';
import 'package:yesplaymusic/pages/profile.dart';
import 'package:yesplaymusic/pages/remote.dart';
import 'package:yesplaymusic/state.dart';

import 'pages_smoke_test.dart' show prepareEnv;

class _TestApp extends AppState {
  _TestApp({this.testLibrary});
  final SourceLibrary? testLibrary;

  @override
  SourceLibrary? get library => testLibrary;

  @override
  bool get pluginsLoaded => true;
}

Widget _wrap(AppState app, Widget child) => WidgetsApp(
  color: const Color(0xFF0B0B0D),
  locale: const Locale('en'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: const [
    AppLocalizations.delegate,
    GlobalWidgetsLocalizations.delegate,
  ],
  builder: (context, _) {
    syncGlobalL10n(context);
    return AppScope(state: app, child: child);
  },
);

void main() {
  setUpAll(prepareEnv);

  testWidgets('Notice centers text and action button', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final app = _TestApp();
    addTearDown(app.dispose);

    await tester.pumpWidget(
      _wrap(app, Notice('Network error', action: 'Retry', onAction: () {})),
    );
    await tester.pumpAndSettle();

    final textCenter = tester.getCenter(find.text('Network error'));
    final btnCenter = tester.getCenter(find.text('Retry'));
    expect(textCenter.dx, closeTo(600, 1));
    expect(btnCenter.dx, closeTo(600, 1));
    expect(textCenter.dy, greaterThan(300));
    expect(textCenter.dy, lessThan(500));
  });

  testWidgets('LibraryPage centers error Notice', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final lib = SourceLibrary()..errors['albums'] = 'Connection failed';
    final app = _TestApp(testLibrary: lib);
    addTearDown(app.dispose);

    await tester.pumpWidget(_wrap(app, const LibraryPage(tab: 'albums')));
    await tester.pumpAndSettle();

    final textCenter = tester.getCenter(find.text('Connection failed'));
    final retryCenter = tester.getCenter(find.text('Retry'));
    expect(textCenter.dx, closeTo(600, 1));
    expect(retryCenter.dx, closeTo(600, 1));
    expect(textCenter.dy, greaterThan(300));
    expect(textCenter.dy, lessThan(550));
  });

  testWidgets('RemoteHomePage centers missing-source Notice', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final app = _TestApp();
    addTearDown(app.dispose);

    await tester.pumpWidget(
      _wrap(app, const RemoteHomePage(source: 'netease')),
    );
    await tester.pumpAndSettle();

    final noticeFinder = find.byType(Notice);
    expect(noticeFinder, findsOneWidget);
    final noticeCenter = tester.getCenter(noticeFinder);
    expect(noticeCenter.dx, closeTo(600, 1));
    expect(noticeCenter.dy, greaterThan(280));
    expect(noticeCenter.dy, lessThan(500));
  });

  testWidgets('ProfilePage centers unsupported Notice', (tester) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final app = _TestApp();
    addTearDown(app.dispose);

    await tester.pumpWidget(_wrap(app, const ProfilePage()));
    await tester.pumpAndSettle();

    final noticeFinder = find.byType(Notice);
    expect(noticeFinder, findsOneWidget);
    final noticeCenter = tester.getCenter(noticeFinder);
    expect(noticeCenter.dx, closeTo(600, 1));
    expect(noticeCenter.dy, greaterThan(280));
    expect(noticeCenter.dy, lessThan(500));
  });
}
