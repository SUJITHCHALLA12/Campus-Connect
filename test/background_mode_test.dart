import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:campus_connect/services/background_mode.dart';

/// Background mode (v0.13): the Dart service's decision logic —
/// toggle persistence, the notification-permission gate, service
/// start/stop calls, self-heal on load, and the pure
/// should-notify rule. The native channel is mocked; the BLE /
/// service behaviour itself is covered by the two-phone checklist
/// in docs/PROTOCOL.md.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(
    'com.sujithchalla.campusconnect/background',
  );
  final calls = <String>[];
  var serviceRunning = false;

  setUp(() {
    calls.clear();
    serviceRunning = false;
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      switch (call.method) {
        case 'startService':
          serviceRunning = true;
          return true;
        case 'stopService':
          serviceRunning = false;
          return true;
        case 'isServiceRunning':
          return serviceRunning;
        case 'isIgnoringBatteryOptimizations':
          return false;
        case 'manufacturer':
          return 'Xiaomi';
        default:
          return null;
      }
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('backgroundNoticeShouldShow', () {
    test('shows only when on, backgrounded and unmuted', () {
      expect(
        backgroundNoticeShouldShow(
            enabled: true, appInForeground: false, muted: false),
        isTrue,
      );
      expect(
        backgroundNoticeShouldShow(
            enabled: false, appInForeground: false, muted: false),
        isFalse,
      );
      expect(
        backgroundNoticeShouldShow(
            enabled: true, appInForeground: true, muted: false),
        isFalse,
      );
      expect(
        backgroundNoticeShouldShow(
            enabled: true, appInForeground: false, muted: true),
        isFalse,
      );
    });
  });

  group('BackgroundModeService', () {
    test('defaults to off', () async {
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => true,
      );
      await service.load();
      expect(service.enabled, isFalse);
      expect(service.state, BackgroundModeState.off);
      expect(service.manufacturer, 'Xiaomi');
      expect(service.hasAutostartManager, isTrue);
      expect(service.batteryExempt, isFalse);
    });

    test('enabling with permission starts the service and persists',
        () async {
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => true,
      );
      await service.load();
      await service.setEnabled(true);
      expect(service.enabled, isTrue);
      expect(service.state, BackgroundModeState.on);
      expect(calls, contains('startService'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(BackgroundModeService.prefKey), isTrue);
    });

    test('enabling without permission is honestly blocked',
        () async {
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => false,
      );
      await service.load();
      await service.setEnabled(true);
      expect(service.enabled, isFalse);
      expect(
        service.state,
        BackgroundModeState.blockedNotifications,
      );
      expect(calls, isNot(contains('startService')));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(BackgroundModeService.prefKey), isNull);
    });

    test('disabling stops the service and persists off', () async {
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => true,
      );
      await service.load();
      await service.setEnabled(true);
      await service.setEnabled(false);
      expect(service.enabled, isFalse);
      expect(service.state, BackgroundModeState.off);
      expect(calls, contains('stopService'));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(BackgroundModeService.prefKey), isFalse);
    });

    test('load self-heals: enabled but service down restarts it',
        () async {
      SharedPreferences.setMockInitialValues({
        BackgroundModeService.prefKey: true,
      });
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => true,
      );
      await service.load();
      expect(service.enabled, isTrue);
      expect(calls, contains('startService'));
    });

    test('headless load never restarts the service', () async {
      SharedPreferences.setMockInitialValues({
        BackgroundModeService.prefKey: true,
      });
      final service = BackgroundModeService(
        notificationPermissionRequester: () async => true,
      );
      await service.load(headless: true);
      expect(service.enabled, isTrue);
      expect(calls, isNot(contains('startService')));
    });
  });
}
