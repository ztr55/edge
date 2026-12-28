// The status bar's icons keep opposing the surface on a window the app opened
// after its first style went out: with none open (a background sync started the
// app), or to one that is gone.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/theme/theme_controller.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (choice, icons) in [
    ('light', 'Brightness.dark'),
    ('dark', 'Brightness.light'),
  ]) {
    test('$choice: coming back sends the style again', () async {
      SharedPreferences.setMockInitialValues({'theme_choice': choice});
      final sent = <Object?>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemChrome.setSystemUIOverlayStyle') {
          sent.add((call.arguments as Map)['statusBarIconBrightness']);
        }
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));

      final theme = await ThemeController.bootstrap();
      await pumpEventQueue();
      sent.clear();
      for (var i = 0; i < 2; i++) {
        theme.reapplySystemChrome();
        await pumpEventQueue();
        expect(sent.last, icons, reason: 'the window that is open now');
      }
      expect(sent, hasLength(4));
    });
  }
}
