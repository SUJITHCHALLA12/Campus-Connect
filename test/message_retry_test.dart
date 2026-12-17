import 'dart:math';

import 'package:campus_connect/data/message_retry.dart';
import 'package:flutter_test/flutter_test.dart';

/// Issue #8: exponential backoff schedule + scheduler behaviour.
void main() {
  group('RetryBackoff schedule', () {
    test('delays double from the base, without jitter', () {
      Duration d(int attempt) =>
          RetryBackoff.delayForAttempt(attempt, jitterFraction: 0);
      expect(d(1), const Duration(seconds: 2));
      expect(d(2), const Duration(seconds: 4));
      expect(d(3), const Duration(seconds: 8));
      expect(d(4), const Duration(seconds: 16));
      expect(d(5), const Duration(seconds: 32));
    });

    test('delay is capped at maxDelay', () {
      expect(
        RetryBackoff.delayForAttempt(20, jitterFraction: 0),
        RetryBackoff.maxDelay,
      );
    });

    test('jitter stays within the fraction band', () {
      final random = Random(42);
      for (var i = 0; i < 200; i++) {
        final delay = RetryBackoff.delayForAttempt(3, random: random);
        // Base for attempt 3 is 8 s; ±25% is 6–10 s.
        expect(delay.inMilliseconds, inInclusiveRange(6000, 10000));
      }
    });

    test('attempt budget', () {
      expect(RetryBackoff.shouldRetry(0), isTrue);
      expect(RetryBackoff.shouldRetry(RetryBackoff.maxAttempts - 1), isTrue);
      expect(RetryBackoff.shouldRetry(RetryBackoff.maxAttempts), isFalse);
    });
  });

  group('MessageRetryScheduler', () {
    const tick = Duration(milliseconds: 20);
    Future<void> wait([int ticks = 3]) => Future<void>.delayed(tick * ticks);

    test('runs the action after the delay', () async {
      final scheduler = MessageRetryScheduler(random: Random(1));
      var runs = 0;
      final scheduled = scheduler.schedule('peer', () async {
        runs++;
      }, delayOverride: tick);
      expect(scheduled, isTrue);
      expect(scheduler.isPending('peer'), isTrue);
      await wait();
      expect(runs, 1);
      expect(scheduler.isPending('peer'), isFalse);
    });

    test('scheduling again replaces the pending timer', () async {
      final scheduler = MessageRetryScheduler(random: Random(1));
      var runs = 0;
      scheduler.schedule('peer', () async => runs++, delayOverride: tick);
      scheduler.schedule('peer', () async => runs++, delayOverride: tick);
      expect(scheduler.pendingCount, 1);
      await wait();
      expect(runs, 1); // not 2: no stacked duplicates
    });

    test('stops scheduling after the attempt budget', () async {
      final scheduler = MessageRetryScheduler(random: Random(1));
      var runs = 0;
      for (var i = 0; i < RetryBackoff.maxAttempts; i++) {
        expect(
          scheduler.schedule('peer', () async => runs++, delayOverride: tick),
          isTrue,
        );
        await wait(2);
      }
      expect(runs, RetryBackoff.maxAttempts);
      expect(
        scheduler.schedule('peer', () async => runs++, delayOverride: tick),
        isFalse,
      );
      await wait();
      expect(runs, RetryBackoff.maxAttempts);
    });

    test('cancel prevents the retry and resets attempts', () async {
      final scheduler = MessageRetryScheduler(random: Random(1));
      var runs = 0;
      scheduler.schedule('peer', () async => runs++, delayOverride: tick);
      scheduler.cancel('peer');
      expect(scheduler.attemptsFor('peer'), 0);
      await wait();
      expect(runs, 0);
    });

    test('cancelAll clears every key', () async {
      final scheduler = MessageRetryScheduler(random: Random(1));
      scheduler.schedule('a', () async {}, delayOverride: tick);
      scheduler.schedule('b', () async {}, delayOverride: tick);
      scheduler.cancelAll();
      expect(scheduler.pendingCount, 0);
    });
  });
}
