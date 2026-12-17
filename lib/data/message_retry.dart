import 'dart:async';
import 'dart:math';

/// Exponential-backoff retry for failed outgoing messages
/// (issue #8).
///
/// What already existed: failed text messages were retried when
/// the peer's link next completed its handshake (the v0.13
/// outbox flush), and a tap on a failed bubble resent manually.
/// What was missing: a brief disconnect — the link drops, the
/// write fails, the link is back seconds later but the HELLO
/// that triggers the flush already happened or races it — left
/// the message sitting failed until the next reconnect or a
/// manual tap.
///
/// This scheduler retries the outbox flush for a peer with
/// exponential backoff and jitter, a bounded attempt count,
/// and explicit cancellation (message deleted, peer blocked,
/// repository disposed). After the last attempt the message
/// stays `failed` with its manual tap-to-retry, and the next
/// real link-up still flushes it — backoff is an accelerator,
/// never a replacement for the outbox.

/// Pure backoff schedule, unit-tested without timers.
abstract final class RetryBackoff {
  /// Delay before the first automatic retry.
  static const Duration baseDelay = Duration(seconds: 2);

  /// Delays never grow past this, however many attempts.
  static const Duration maxDelay = Duration(seconds: 60);

  /// Automatic retries per failure episode. With the schedule
  /// below that spans roughly 2+4+8+16+32 ≈ 62 s — long enough
  /// to ride out a brief disconnect, short enough not to hammer
  /// a peer who has genuinely left.
  static const int maxAttempts = 5;

  /// Delay before retry number [attempt] (1-based: the first
  /// retry is attempt 1). Doubles each time, capped at
  /// [maxDelay], with ±[jitterFraction] jitter so two phones
  /// retrying each other do not synchronise. [random] is
  /// injectable for deterministic tests; production passes a
  /// real [Random].
  static Duration delayForAttempt(
    int attempt, {
    double jitterFraction = 0.25,
    Random? random,
  }) {
    assert(attempt >= 1);
    final shift = min(attempt - 1, 10);
    var millis = baseDelay.inMilliseconds * (1 << shift);
    if (millis > maxDelay.inMilliseconds) {
      millis = maxDelay.inMilliseconds;
    }
    if (jitterFraction > 0) {
      final r = (random ?? Random()).nextDouble() * 2 - 1; // -1..1
      millis = (millis * (1 + r * jitterFraction)).round();
    }
    return Duration(milliseconds: millis);
  }

  /// True when another automatic retry is allowed after
  /// [attemptsSoFar] retries have already run.
  static bool shouldRetry(int attemptsSoFar) => attemptsSoFar < maxAttempts;
}

/// Keyed one-shot timers for outbox retries. One pending retry
/// per key (peer user id): scheduling again replaces the old
/// timer, so reconnect storms cannot stack duplicate flushes.
class MessageRetryScheduler {
  final Map<String, Timer> _timers = {};
  final Map<String, int> _attempts = {};
  final Random _random;

  MessageRetryScheduler({Random? random}) : _random = random ?? Random();

  /// Keys with a retry currently counting down.
  int get pendingCount => _timers.length;

  bool isPending(String key) => _timers.containsKey(key);

  /// Retries already scheduled in this episode for [key].
  int attemptsFor(String key) => _attempts[key] ?? 0;

  /// Schedules [action] as the next retry for [key], unless
  /// the attempt budget is spent. Returns true when a retry
  /// was scheduled. [delayOverride] exists for tests.
  bool schedule(
    String key,
    Future<void> Function() action, {
    Duration? delayOverride,
  }) {
    final attempts = attemptsFor(key);
    if (!RetryBackoff.shouldRetry(attempts)) return false;
    _attempts[key] = attempts + 1;
    _timers[key]?.cancel();
    final delay = delayOverride ??
        RetryBackoff.delayForAttempt(attempts + 1, random: _random);
    _timers[key] = Timer(delay, () {
      _timers.remove(key);
      unawaited(action());
    });
    return true;
  }

  /// Cancels any pending retry for [key] and forgets its
  /// attempt count. Called when the message is deleted, the
  /// peer is blocked (permanent disconnect), or a flush
  /// succeeds / a fresh link-up starts a new episode.
  void cancel(String key) {
    _timers.remove(key)?.cancel();
    _attempts.remove(key);
  }

  /// Cancels everything (repository dispose).
  void cancelAll() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _attempts.clear();
  }
}
