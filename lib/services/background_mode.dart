import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ble/peer_gate.dart';
import '../data/chat_repository.dart';

/// Whether a stored incoming message should become a system
/// notification. Pure so it can be unit-tested without a device:
/// background mode must be on, the app must not be in the
/// foreground (the user is already looking at it), and the
/// conversation must not be muted.
bool backgroundNoticeShouldShow({
  required bool enabled,
  required bool appInForeground,
  required bool muted,
}) =>
    enabled && !appInForeground && !muted;

/// UI-facing state of background mode. `blockedNotifications`
/// means the user wants the mode on but Android denied the
/// notification permission — without it the foreground service
/// cannot post its required persistent notification, so the
/// mode honestly stays off and the UI says why.
enum BackgroundModeState { off, on, blockedNotifications }

/// Background operation (v0.13): keeps BLE chat alive while the
/// app is backgrounded or the screen is off.
///
/// Dart half of the feature. The native half is a
/// `connectedDevice` foreground service (see BackgroundService.kt)
/// that holds the process at foreground priority; this service
/// owns the user's toggle (persisted in SharedPreferences — the
/// native BootReceiver reads the same key to restart after a
/// reboot), talks to the native side over the background
/// MethodChannel, and turns stored incoming messages into system
/// notifications while the UI is not in the foreground.
///
/// The same class runs in the headless background engine
/// (started by the service after a reboot / process kill): there
/// it only listens and notifies — [load] with `headless: true`
/// never tries to (re)start the service that started it.
class BackgroundModeService extends ChangeNotifier
    with WidgetsBindingObserver {
  /// SharedPreferences key. The native BootReceiver reads
  /// `flutter.background_mode_enabled` from the same store, so
  /// the name is part of the platform contract — do not rename.
  static const prefKey = 'background_mode_enabled';

  static const MethodChannel _channel =
      MethodChannel('com.sujithchalla.campusconnect/background');

  /// Injectable for tests; production asks the platform for the
  /// POST_NOTIFICATIONS runtime permission (granted by default
  /// below Android 13).
  final Future<bool> Function() _notificationPermissionRequester;

  BackgroundModeService({
    Future<bool> Function()? notificationPermissionRequester,
  }) : _notificationPermissionRequester =
            notificationPermissionRequester ??
                _requestNotificationPermission;

  static Future<bool> _requestNotificationPermission() async {
    final status = await Permission.notification.request();
    return status.isGranted || status.isLimited;
  }

  bool _loaded = false;
  bool _headless = false;
  bool _enabled = false;
  BackgroundModeState _state = BackgroundModeState.off;
  bool _serviceRunning = false;
  bool _batteryExempt = false;
  String _manufacturer = '';
  bool _appInForeground = true;

  StreamSubscription<IncomingNotice>? _noticeSub;
  StreamSubscription<PendingPeerRequest>? _requestSub;

  bool get enabled => _enabled;
  BackgroundModeState get state => _state;
  bool get serviceRunning => _serviceRunning;

  /// True when Android battery optimization does not apply to
  /// the app (exempt, or an Android version without it). When
  /// false, the platform may stop the background service — the
  /// UI shows that honestly instead of promising delivery.
  bool get batteryExempt => _batteryExempt;

  String get manufacturer => _manufacturer;

  /// OEMs whose autostart manager can silently block boot start
  /// and service restarts; the UI offers their settings screen.
  bool get hasAutostartManager {
    final m = _manufacturer.toLowerCase();
    return m.contains('xiaomi') ||
        m.contains('redmi') ||
        m.contains('poco') ||
        m.contains('oppo') ||
        m.contains('vivo') ||
        m.contains('realme') ||
        m.contains('oneplus') ||
        m.contains('huawei') ||
        m.contains('honor');
  }

  /// Reads the persisted toggle and the native state. Safe to
  /// call in both the UI engine and the headless engine.
  Future<void> load({bool headless = false}) async {
    _headless = headless;
    // A headless engine has no UI: until a view attaches and the
    // lifecycle reports `resumed`, the app counts as backgrounded
    // so message notifications can fire.
    if (headless) _appInForeground = false;
    if (!_loaded) {
      WidgetsBinding.instance.addObserver(this);
      _loaded = true;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(prefKey) ?? false;
    } catch (_) {
      _enabled = false;
    }
    _state = _enabled
        ? BackgroundModeState.on
        : BackgroundModeState.off;
    await refreshNativeState();
    // Self-heal: the user has the mode on but the service is not
    // running (e.g. the app was force-stopped and reopened, which
    // cancels the sticky restart). The headless engine skips
    // this — the service is what started it, so it is running
    // by definition.
    if (_enabled && !_headless && !_serviceRunning) {
      await _invoke('startService');
      await refreshNativeState();
    }
    notifyListeners();
  }

  /// Subscribes to stored incoming messages and posts system
  /// notifications for them while the app is not in the
  /// foreground. Call once per engine, after the repository is
  /// bound to the transport.
  void attach(ChatRepository repository) {
    _noticeSub?.cancel();
    _noticeSub = repository.incomingNotices.listen((notice) {
      if (!backgroundNoticeShouldShow(
        enabled: _enabled,
        appInForeground: _appInForeground,
        muted: notice.muted,
      )) {
        return;
      }
      unawaited(_invoke('showMessageNotification', {
        'id': _notificationIdFor(notice.conversationId),
        'title': notice.title,
        'body': notice.preview,
      }));
    });
    // Connection requests (v0.15): a stranger's link can be
    // held while the app is backgrounded — the user still hears
    // about it, and decides when they open the app (the request
    // waits in the pending list; the in-app prompt shows it).
    _requestSub?.cancel();
    _requestSub = repository.peerRequestNotices.listen((request) {
      if (!backgroundNoticeShouldShow(
        enabled: _enabled,
        appInForeground: _appInForeground,
        muted: false,
      )) {
        return;
      }
      unawaited(_invoke('showMessageNotification', {
        'id': _requestNotificationIdFor(request.userId),
        'title': 'Connection request',
        'body': '${request.displayName} wants to connect on '
            'Campus Connect. Open the app to accept or reject.',
      }));
    });
  }

  /// Stable per-conversation notification id, in a range that
  /// can never collide with the service's own notification.
  static int _notificationIdFor(String conversationId) =>
      100000 + (conversationId.hashCode.abs() % 900000);

  /// Connection-request notifications live in their own id
  /// range so one never replaces a message notification.
  static int _requestNotificationIdFor(String userId) =>
      2000000 + (userId.hashCode.abs() % 900000);

  /// The Profile toggle. Turning on asks for the notification
  /// permission first; if Android refuses, the mode stays off
  /// and [state] reports [BackgroundModeState.blockedNotifications]
  /// so the UI can explain and offer the settings shortcut.
  Future<void> setEnabled(bool value) async {
    if (value) {
      final granted = await _notificationPermissionRequester();
      if (!granted) {
        _state = BackgroundModeState.blockedNotifications;
        notifyListeners();
        return;
      }
      _enabled = true;
      _state = BackgroundModeState.on;
      await _persist();
      await _invoke('startService');
    } else {
      _enabled = false;
      _state = BackgroundModeState.off;
      await _persist();
      await _invoke('stopService');
    }
    await refreshNativeState();
    notifyListeners();
  }

  /// Re-reads the native facts the UI displays (service running,
  /// battery exemption, manufacturer). Missing channel (tests,
  /// other platforms) leaves the defaults in place.
  Future<void> refreshNativeState() async {
    _serviceRunning =
        await _invoke('isServiceRunning') as bool? ?? _serviceRunning;
    _batteryExempt =
        await _invoke('isIgnoringBatteryOptimizations') as bool? ??
            _batteryExempt;
    _manufacturer =
        await _invoke('manufacturer') as String? ?? _manufacturer;
    notifyListeners();
  }

  /// Opens the system battery-exemption dialog (native side).
  /// Returns false when the platform opened nothing.
  Future<bool> requestBatteryExemption() async {
    final opened = await _invoke('requestBatteryExemption') as bool?;
    await refreshNativeState();
    return opened ?? false;
  }

  /// Opens the OEM autostart screen (or the app details page as
  /// a fallback). Returns true when the real autostart screen
  /// was opened.
  Future<bool> openAutostartSettings() async =>
      await _invoke('openAutostartSettings') as bool? ?? false;

  /// Opens the system app settings (used when the notification
  /// permission was denied — Android won't re-ask in-app).
  Future<void> openAppSettingsPage() async {
    try {
      await openAppSettings();
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appInForeground = state == AppLifecycleState.resumed;
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(prefKey, _enabled);
    } catch (_) {}
  }

  Future<Object?> _invoke(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } catch (_) {
      // Channel missing (unit tests, non-Android) or the native
      // side refused: background mode degrades to "off" facts
      // rather than crashing the caller.
      return null;
    }
  }

  @override
  void dispose() {
    _noticeSub?.cancel();
    _requestSub?.cancel();
    if (_loaded) WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
