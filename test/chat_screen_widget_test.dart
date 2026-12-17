import 'package:campus_connect/ble/ble_protocol.dart';
import 'package:campus_connect/ble/ble_transport.dart';
import 'package:campus_connect/core/identity.dart';
import 'package:campus_connect/core/payload_limits.dart';
import 'package:campus_connect/core/theme/chat_theme_store.dart';
import 'package:campus_connect/data/chat_repository.dart';
import 'package:campus_connect/data/models.dart';
import 'package:campus_connect/ui/chat_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

/// Issue #7: chat-screen widget tests with a fake transport, so
/// the core surface is covered headless — no two phones, no
/// Bluetooth radio, no database.

class _FakeIdentity extends IdentityStore {
  @override
  String get userId => 'me-0000-0000-0000-000000000001';
  @override
  String get displayName => 'Me';
  @override
  String get shortId => 'me000000';
}

/// In-memory repository: the real one needs sqflite, which has
/// no headless implementation in widget tests.
class _FakeRepository extends ChatRepository {
  final List<ChatMessage> messages = [];
  final List<String> retryScheduledFor = [];

  @override
  List<Conversation> get conversations => const [];

  @override
  bool isBlocked(String userId) => false;

  @override
  Future<List<ChatMessage>> messagesFor(String peerUserId) async => messages;

  @override
  Future<void> markOpen(String peerUserId) async {
    openConversationId = peerUserId;
  }

  @override
  void clearOpen() {
    openConversationId = null;
  }

  @override
  Future<void> saveOutgoing({
    required String peerUserId,
    required String peerName,
    required BlePacket packet,
  }) async {
    messages.add(ChatMessage(
      id: packet.id,
      conversationId: peerUserId,
      senderId: 'me-0000-0000-0000-000000000001',
      text: packet.text ?? '',
      ts: packet.ts,
      direction: MessageDirection.outgoing,
      status: MessageStatus.sent,
    ));
    notifyListeners();
  }

  @override
  Future<void> markFailed(String packetId) async {
    final i = messages.indexWhere((m) => m.id == packetId);
    if (i != -1) {
      messages[i] = messages[i].copyWith(status: MessageStatus.failed);
    }
    notifyListeners();
  }

  @override
  void scheduleOutboxRetry(String peerUserId) {
    retryScheduledFor.add(peerUserId);
  }

  @override
  void cancelOutboxRetry(String peerUserId) {}
}

/// Fake BLE transport: records sends, reports a configurable
/// link state, never touches the radio.
class _FakeBle extends BleChatService {
  _FakeBle(super.identity);

  bool connected = false;
  bool sendResult = true;
  final List<BlePacket> sentPackets = [];

  @override
  PeerLink? linkForUser(String userId) => connected
      ? PeerLink(
          shortId: 'peer0001',
          userId: userId,
          displayName: 'Peer',
          iAmCentral: true,
        )
      : null;

  @override
  Future<bool> sendTo(String userId, BlePacket packet) async {
    sentPackets.add(packet);
    return sendResult;
  }

  @override
  double? distanceToUser(String userId) => null;
}

ChatMessage _message(
  String id,
  String text, {
  MessageDirection direction = MessageDirection.incoming,
  MessageStatus status = MessageStatus.delivered,
}) =>
    ChatMessage(
      id: id,
      conversationId: 'peer-1',
      senderId: direction == MessageDirection.incoming ? 'peer-1' : 'me',
      text: text,
      ts: 1700000000000,
      direction: direction,
      status: status,
    );

void main() {
  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  Future<({_FakeRepository repo, _FakeBle ble})> pumpChat(
    WidgetTester tester, {
    bool connected = false,
  }) async {
    tester.view.physicalSize = const Size(800, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final identity = _FakeIdentity();
    final repo = _FakeRepository();
    final ble = _FakeBle(identity)..connected = connected;
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<IdentityStore>.value(value: identity),
          ChangeNotifierProvider<ChatRepository>.value(value: repo),
          ChangeNotifierProvider<BleChatService>.value(value: ble),
          ChangeNotifierProvider<ChatThemeStore>(
            create: (_) => ChatThemeStore(),
          ),
        ],
        child: const MaterialApp(
          home: ChatScreen(peerUserId: 'peer-1', peerName: 'Peer'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    return (repo: repo, ble: ble);
  }

  testWidgets('empty state + disconnected banner', (tester) async {
    await pumpChat(tester, connected: false);
    expect(find.text('Say hi to Peer'), findsOneWidget);
    expect(find.text('Out of range · Tap to reconnect'), findsOneWidget);
  });

  testWidgets('populated list + connected banner', (tester) async {
    final (:repo, ble: _) = await pumpChat(tester, connected: true);
    repo.messages.addAll([
      _message('m1', 'hello from peer'),
      _message('m2', 'reply from me',
          direction: MessageDirection.outgoing,
          status: MessageStatus.delivered),
    ]);
    repo.notifyListeners();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('hello from peer'), findsOneWidget);
    expect(find.text('reply from me'), findsOneWidget);
    expect(find.text('Nearby · connected'), findsOneWidget);
  });

  testWidgets('sending a message goes through the transport', (tester) async {
    final (:repo, :ble) = await pumpChat(tester, connected: true);
    await tester.enterText(find.byType(TextField).first, 'hi there');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(ble.sentPackets, hasLength(1));
    expect(ble.sentPackets.single.text, 'hi there');
    expect(repo.messages.single.text, 'hi there');
    expect(find.text('hi there'), findsOneWidget);
  });

  testWidgets('failed send marks failed and schedules retry', (tester) async {
    final (:repo, :ble) = await pumpChat(tester, connected: false);
    ble.sendResult = false;
    await tester.enterText(find.byType(TextField).first, 'anyone?');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(repo.messages.single.status, MessageStatus.failed);
    expect(repo.retryScheduledFor, ['peer-1']);
    // Drain the snackbar timer.
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('oversized message is rejected, draft kept', (tester) async {
    final (:repo, :ble) = await pumpChat(tester, connected: true);
    final tooLong = 'a' * (PayloadLimits.maxTextBytes + 1);
    await tester.enterText(find.byType(TextField).first, tooLong);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(ble.sentPackets, isEmpty);
    expect(repo.messages, isEmpty);
    expect(find.textContaining('Message too long'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller!.text, tooLong);
    // Drain the snackbar timer.
    await tester.pump(const Duration(seconds: 5));
  });
}
