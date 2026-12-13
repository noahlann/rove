import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rove/core/pairing.dart';
import 'package:rove/features/live/connection.dart';

Map<String, Object> invitation() => {
  'rove_pair': 1,
  'endpoint': 'https://desktop.example:4783',
  'ticket': 'a' * 64,
  'scope': 'read',
  'expires_at_ms': DateTime.now().millisecondsSinceEpoch + 300000,
};

void main() {
  test(
    'only bounded single-purpose invitations; emulator requires loopback',
    () {
      final source = invitation();
      String launch() =>
          base64Url.encode(utf8.encode(jsonEncode(source))).replaceAll('=', '');
      expect(PairingInvitation.parse(jsonEncode(source)).scope, 'read');
      expect(
        () => PairingInvitation.parse(launch(), emulator: true),
        throwsFormatException,
      );
      source['endpoint'] = 'http://127.0.0.1:24867';
      expect(
        PairingInvitation.parse(launch(), emulator: true).expired,
        isFalse,
      );
      for (final value in [
        {'scope': 'admin'},
        {'ticket': 'bad'},
        {'endpoint': 'http://host'},
        {'endpoint': 'https://a@b'},
        {'endpoint': 'https://example.com/#notice'},
        {'endpoint': 'https://example.com?q=1'},
        {'endpoint': 'https://example.com/path'},
        {'rove_pair': 2},
        {'token': 'private'},
        {'expires_at_ms': 'never'},
      ]) {
        expect(
          () => PairingInvitation.parse(jsonEncode({...source, ...value})),
          throwsFormatException,
        );
      }
      source['expires_at_ms'] = 0;
      expect(PairingInvitation.parse(jsonEncode(source)).expired, isTrue);
      expect(() => PairingInvitation.parse('x' * 1024), throwsFormatException);
    },
  );

  testWidgets(
    'a scan waits for consent and cancellation preserves existing identity',
    (tester) async {
      const channel = MethodChannel('com.lan.rove/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var scans = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'readDeviceCredential':
            return jsonEncode({
              'endpoint': 'https://original.example',
              'token': 'private',
            });
          case 'scanPairing':
            scans++;
            return jsonEncode(invitation());
          case 'hasLaunchRequest':
            return false;
          case 'consumePairing':
            return null;
          default:
            fail('unexpected operation: ${call.method}');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(home: ConnectionPage(onToggleTheme: () {})),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('扫码配对'));
      await tester.tap(find.text('扫码配对'));
      await tester.pumpAndSettle();
      expect(scans, 1);
      expect(find.text('https://desktop.example:4783'), findsOneWidget);
      expect(find.textContaining('仅可查看'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('https://original.example'), findsOneWidget);
      expect(find.text('https://desktop.example:4783'), findsNothing);
    },
  );
}
