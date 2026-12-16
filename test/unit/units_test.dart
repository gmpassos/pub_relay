import 'package:pub_relay/src/config/units.dart';
import 'package:test/test.dart';

void main() {
  test('parseDuration', () {
    expect(parseDuration('500ms'), const Duration(milliseconds: 500));
    expect(parseDuration('30s'), const Duration(seconds: 30));
    expect(parseDuration('10m'), const Duration(minutes: 10));
    expect(parseDuration('2h'), const Duration(hours: 2));
    expect(parseDuration('1d'), const Duration(days: 1));
    expect(parseDuration('1.5s'), const Duration(milliseconds: 1500));
    expect(parseDuration(45), const Duration(seconds: 45));
    expect(parseDuration('0'), Duration.zero);
    expect(parseDuration('soon'), isNull);
    expect(parseDuration(-1), isNull);
    expect(parseDuration('10 years'), isNull);
  });

  test('parseByteSize', () {
    expect(parseByteSize(512), 512);
    expect(parseByteSize('64KB'), 64000);
    expect(parseByteSize('64KiB'), 65536);
    expect(parseByteSize('256MB'), 256000000);
    expect(parseByteSize('1GiB'), 1 << 30);
    expect(parseByteSize('1.5 KiB'), 1536);
    expect(parseByteSize('lots'), isNull);
    expect(parseByteSize(-5), isNull);
  });

  test('formatBytes and formatDuration', () {
    expect(formatBytes(512), '512 B');
    expect(formatBytes(1536), '1.5 KiB');
    expect(formatBytes(300 * 1024 * 1024), '300 MiB');
    expect(formatDuration(Duration.zero), '0s');
    expect(formatDuration(const Duration(milliseconds: 250)), '250ms');
    expect(formatDuration(const Duration(hours: 1, minutes: 30)), '1h30m');
    expect(formatDuration(const Duration(days: 2, seconds: 5)), '2d5s');
  });
}
