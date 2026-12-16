import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/upstream/retry_backoff.dart';
import 'package:pub_relay/src/util/in_flight.dart';
import 'package:pub_relay/src/util/semaphore.dart';
import 'package:test/test.dart';

void main() {
  group('InFlight', () {
    test('concurrent calls share one operation', () async {
      final inFlight = InFlight<String, int>();
      var runs = 0;
      final gate = Completer<void>();
      Future<int> op() async {
        runs++;
        await gate.future;
        return 42;
      }

      final futures = [for (var i = 0; i < 5; i++) inFlight.run('k', op)];
      expect(inFlight.isPending('k'), isTrue);
      gate.complete();
      expect(await Future.wait(futures), everyElement(42));
      expect(runs, 1);
      expect(inFlight.isPending('k'), isFalse);
    });

    test('a failure is shared, then forgotten', () async {
      final inFlight = InFlight<String, int>();
      var runs = 0;
      Future<int> failing() async {
        runs++;
        await Future<void>.delayed(Duration.zero);
        throw StateError('boom');
      }

      final a = inFlight.run('k', failing);
      final b = inFlight.run('k', failing);
      await expectLater(a, throwsStateError);
      await expectLater(b, throwsStateError);
      expect(runs, 1);
      expect(await inFlight.run('k', () async => 7), 7);
    });

    test('different keys run independently', () async {
      final inFlight = InFlight<String, String>();
      final results = await Future.wait([
        inFlight.run('a', () async => 'A'),
        inFlight.run('b', () async => 'B'),
      ]);
      expect(results, ['A', 'B']);
    });
  });

  group('Semaphore', () {
    test('limits concurrency', () async {
      final semaphore = Semaphore(2);
      var active = 0;
      var peak = 0;
      await Future.wait([
        for (var i = 0; i < 6; i++)
          semaphore.withPermit(() async {
            active++;
            peak = max(peak, active);
            await Future<void>.delayed(const Duration(milliseconds: 5));
            active--;
          }),
      ]);
      expect(peak, 2);
      expect(semaphore.inUse, 0);
    });

    test('releases on error', () async {
      final semaphore = Semaphore(1);
      await expectLater(
        semaphore.withPermit<void>(() async => throw StateError('x')),
        throwsStateError,
      );
      expect(await semaphore.withPermit(() async => 1), 1);
    });
  });

  group('backoff', () {
    const policy = RetryPolicy(
      initialDelay: Duration(milliseconds: 100),
      maxDelay: Duration(seconds: 1),
    );

    test('grows exponentially within jitter bounds and is capped', () {
      final random = Random(1);
      for (var retry = 1; retry <= 6; retry++) {
        final base = min(100 * pow(2, retry - 1), 1000);
        final delay = backoffDelay(
          policy,
          retry,
          random: random,
        ).inMilliseconds;
        expect(
          delay,
          inInclusiveRange(base ~/ 2, base),
          reason: 'retry $retry',
        );
      }
    });

    test('Retry-After is honoured but capped', () {
      expect(
        backoffDelay(policy, 1, retryAfter: const Duration(milliseconds: 300)),
        const Duration(milliseconds: 300),
      );
      expect(
        backoffDelay(policy, 1, retryAfter: const Duration(hours: 1)),
        const Duration(seconds: 1),
      );
    });

    test('retryable statuses', () {
      expect(isRetryableStatus(500), isTrue);
      expect(isRetryableStatus(503), isTrue);
      expect(isRetryableStatus(429), isTrue);
      expect(isRetryableStatus(408), isTrue);
      expect(isRetryableStatus(404), isFalse);
      expect(isRetryableStatus(401), isFalse);
      expect(isRetryableStatus(200), isFalse);
    });
  });

  group('Redactor', () {
    test('removes known secrets and credential patterns', () {
      final redactor = Redactor([
        const Secret('very-secret-token', source: 'env:X'),
      ]);
      expect(
        redactor.redact('failed with very-secret-token in it'),
        'failed with *** in it',
      );
      expect(
        redactor.redact('Authorization: Bearer abc.def-123'),
        'Authorization: Bearer ***',
      );
      expect(
        redactor.redact('https://user:pw@host/path'),
        'https://***@host/path',
      );
      expect(
        redactor.redact('https://storage/x?X-Goog-Signature=abcdef&ok=1'),
        'https://storage/x?X-Goog-Signature=***&ok=1',
      );
    });
  });

  group('IpNetwork', () {
    test('matches IPv4 and IPv6 networks', () {
      final net = IpNetwork.parse('10.1.0.0/16');
      expect(net.contains(InternetAddress('10.1.200.3')), isTrue);
      expect(net.contains(InternetAddress('10.2.0.1')), isFalse);
      expect(net.contains(InternetAddress('::ffff:10.1.2.3')), isTrue);
      expect(
        IpNetwork.parse('::1').contains(InternetAddress.loopbackIPv6),
        isTrue,
      );
      expect(
        IpNetwork.parse('fd00::/8').contains(InternetAddress('fd12::1')),
        isTrue,
      );
      expect(
        IpNetwork.parse('0.0.0.0/0').contains(InternetAddress('8.8.8.8')),
        isTrue,
      );
      expect(net.toString(), '10.1.0.0/16');
    });

    test('rejects invalid input', () {
      expect(() => IpNetwork.parse('10.0.0.0/33'), throwsFormatException);
      expect(() => IpNetwork.parse('hello'), throwsFormatException);
      expect(() => IpNetwork.parse('1.2.3.4/8/9'), throwsFormatException);
    });
  });
}
