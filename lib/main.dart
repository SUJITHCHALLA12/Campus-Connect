import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'ble/ble_transport.dart';
import 'core/bootstrap.dart';
import 'core/identity.dart';
import 'core/theme/chat_theme_store.dart';
import 'data/chat_repository.dart';
import 'services/background_mode.dart';
import 'transfer/fast_file_transfer.dart';

Future<void> main() async {
  // Safety net: an unhandled async error in a release build kills
  // the process instantly (the app "opens" and comes straight back).
  // Log stray errors instead of dying on them; startup's own work is
  // additionally guarded inside AppBootstrap, which surfaces real
  // failures on an error screen.
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    await _startApp();
  }, (error, stack) {
    if (kDebugMode) {
      // ignore: avoid_print
      print('Campus Connect unhandled error: $error\n$stack');
    }
  });
}

/// The app's service set, created identically by the UI
/// entrypoint and the headless background entrypoint (v0.13) so
/// both run the exact same stack — one BLE service, one
/// repository, one database.
class _Services {
  final IdentityStore identity;
  final ChatRepository repository;
  final BleChatService ble;
  final ChatThemeStore chatThemes;
  final FastFileTransferService fastTransfer;
  final BackgroundModeService backgroundMode;
  final AppBootstrap bootstrap;

  _Services._({
    required this.identity,
    required this.repository,
    required this.ble,
    required this.chatThemes,
    required this.fastTransfer,
    required this.backgroundMode,
    required this.bootstrap,
  });

  factory _Services.create() {
    final identity = IdentityStore();
    final repository = ChatRepository();
    final ble = BleChatService(identity);
    final chatThemes = ChatThemeStore();
    // Fast file transfer (Nearby → Wi-Fi Direct → BLE). Created
    // here so the chat screens can read it; started from the home
    // screen once the identity exists (see HomeScreen._startBle),
    // or from backgroundMain in the headless engine.
    final fastTransfer = FastFileTransferService(
      identity: identity,
      repository: repository,
      ble: ble,
    );
    final backgroundMode = BackgroundModeService();
    final bootstrap = AppBootstrap(
      identity: identity,
      repository: repository,
      ble: ble,
      chatThemes: chatThemes,
    );
    return _Services._(
      identity: identity,
      repository: repository,
      ble: ble,
      chatThemes: chatThemes,
      fastTransfer: fastTransfer,
      backgroundMode: backgroundMode,
      bootstrap: bootstrap,
    );
  }
}

Widget _buildApp(_Services services) {
  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: services.identity),
      ChangeNotifierProvider.value(value: services.repository),
      ChangeNotifierProvider.value(value: services.ble),
      ChangeNotifierProvider.value(value: services.bootstrap),
      ChangeNotifierProvider.value(value: services.chatThemes),
      ChangeNotifierProvider.value(value: services.backgroundMode),
      // Plain provider: the service holds no UI state of its own.
      Provider.value(value: services.fastTransfer),
    ],
    child: const CampusConnectApp(),
  );
}

Future<void> _startApp() async {
  // Instances are created up front; the heavy async work (database,
  // identity load) runs after the splash screen is on screen, via
  // AppBootstrap, so startup shows the loading page immediately.
  final services = _Services.create();
  // Background mode (v0.13): read the persisted toggle + native
  // state, and listen for incoming messages to notify about.
  // The subscription only fires once the repository is bound
  // (inside AppBootstrap), so attaching now is safe.
  services.backgroundMode.attach(services.repository);
  unawaited(services.backgroundMode.load());
  runApp(_buildApp(services));
}

/// Headless entrypoint for background operation (v0.13).
///
/// The native BackgroundService starts a Flutter engine on this
/// entrypoint when the process was (re)started without a UI —
/// after a reboot, or when Android restarts the killed service.
/// It brings up the same stack as the UI path (database, identity,
/// repository, BLE, fast-transfer receivers) minus the screens,
/// so nearby messages are received, stored, flushed and notified
/// with the screen off.
///
/// If the user then opens the app, MainActivity attaches to this
/// same cached engine; the watcher below notices the view (or
/// the `resumed` lifecycle) and runs the full UI on these very
/// service instances — no second engine, no second BLE stack.
@pragma('vm:entry-point')
Future<void> backgroundMain() async {
  runZonedGuarded(() async {
    WidgetsFlutterBinding.ensureInitialized();
    final services = _Services.create();
    await services.bootstrap.init();
    services.backgroundMode.attach(services.repository);
    await services.backgroundMode.load(headless: true);
    // Without an identity there is nothing to advertise as and
    // no chats to receive — stay idle (the engine still exits
    // cleanly when the service stops). A bootstrap error leaves
    // BLE off too; the UI path will surface it on next open.
    if (services.bootstrap.error == null &&
        services.identity.hasIdentity) {
      try {
        await services.ble.start();
      } catch (_) {
        // Bluetooth off / permissions revoked while away: the
        // next UI open re-runs the normal permission + adapter
        // flow. Background mode must not crash the engine.
      }
      try {
        await services.fastTransfer.start();
      } catch (_) {
        // Best effort, exactly as in HomeScreen._startBle.
      }
    }
    // Bring the UI up if a view ever attaches to this engine.
    Timer.periodic(const Duration(milliseconds: 500), (timer) {
      final hasView = PlatformDispatcher.instance.views.isNotEmpty;
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      final resumed = lifecycle == AppLifecycleState.resumed;
      if (hasView || resumed) {
        timer.cancel();
        if (lifecycle != null) {
          services.backgroundMode.didChangeAppLifecycleState(lifecycle);
        }
        runApp(_buildApp(services));
      }
    });
  }, (error, stack) {
    if (kDebugMode) {
      // ignore: avoid_print
      print('Campus Connect background error: $error\n$stack');
    }
  });
}
