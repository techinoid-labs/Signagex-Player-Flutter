import 'dart:io';

import 'package:digital_signage/services/windows_configuration.dart';
import 'package:digital_signage/utils/configuration_policy.dart';
import 'package:digital_signage/widgets/configured_surface.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The closed screen must follow the configuration while it is already on
/// screen. Found in the live run on a PC: "Show selected content" stayed
/// black, because the picture finished downloading after the screen had
/// closed, and switching black -> content while closed changed nothing.
class _Config extends WindowsConfiguration {
  void changed() => notifyListeners();
}

void main() {
  testWidgets('off-hours content appears once its download finishes',
      (tester) async {
    if (!Platform.isWindows) return; // OffHoursView is Windows-only.
    final config = _Config()
      ..hours = const WorkingHoursState.closed(mode: 'content');
    await tester.pumpWidget(MaterialApp(home: OffHoursView(config: config)));
    expect(find.byType(Image), findsNothing);

    // The download completes while the screen is closed.
    final dir = Directory.systemTemp.createTempSync('offhours');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}\\picture')..writeAsBytesSync([0, 1, 2]);
    config
      ..offHoursMediaPath = file.path
      ..offHoursVideo = false
      ..changed();
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets('a new mode or message saved while closed is shown',
      (tester) async {
    if (!Platform.isWindows) return;
    final config = _Config()
      ..hours = const WorkingHoursState.closed(mode: 'black_screen');
    await tester.pumpWidget(MaterialApp(home: OffHoursView(config: config)));
    expect(find.text('Closed for stocktaking'), findsNothing);

    config
      ..hours = const WorkingHoursState.closed(
          mode: 'message', message: 'Closed for stocktaking')
      ..changed();
    await tester.pump();
    expect(find.text('Closed for stocktaking'), findsOneWidget);

    config
      ..hours = const WorkingHoursState.closed(
          mode: 'message', message: 'Back on Monday')
      ..changed();
    await tester.pump();
    expect(find.text('Back on Monday'), findsOneWidget);
    expect(find.text('Closed for stocktaking'), findsNothing);
  });
}
