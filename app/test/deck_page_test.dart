import 'dart:io';

import 'package:firefight/deck/deck_page.dart';
import 'package:firefight/theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('shows a banner with a settings shortcut when the server is unreachable', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var settingsOpened = false;
    // The deck connects through its own HttpClient; use a real one rather than the test binding's mock.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    // Port 1 on loopback refuses connections.
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: DeckPage(server: '127.0.0.1:1', token: 't', onSettings: () => settingsOpened = true),
      ),
    );
    expect(find.textContaining("Can't reach"), findsNothing, reason: 'no banner during the first attempt');

    // Connecting takes a few real-IO steps (resolve and check the address, then connect), each
    // continuing in the test's fake-async zone, so pump between them.
    for (var i = 0; i < 20 && find.textContaining("Can't reach").evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(find.textContaining("Can't reach the server at 127.0.0.1:1"), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Settings'));
    expect(settingsOpened, isTrue);

    // Dispose the deck so its reconnect task is cancelled.
    await tester.pumpWidget(const SizedBox());
  });
}
