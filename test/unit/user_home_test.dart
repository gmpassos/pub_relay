import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/src/util/user_home.dart';
import 'package:test/test.dart';

void main() {
  group('pubRelayHome', () {
    test('is ~/.pub_relay on macOS and Linux', () {
      expect(
        pubRelayHome(environment: {'HOME': '/home/ci'}, isWindows: false),
        '/home/ci/.pub_relay',
      );
    });

    test(r'is %USERPROFILE%\pub_relay on Windows', () {
      expect(
        pubRelayHome(
          environment: {'USERPROFILE': r'C:\Users\ci'},
          isWindows: true,
        ),
        r'C:\Users\ci\pub_relay',
      );
    });

    test('PUB_RELAY_HOME overrides it', () {
      final dir = p.join(Directory.systemTemp.path, 'relay-home');
      expect(
        pubRelayHome(
          environment: {'HOME': '/home/ci', pubRelayHomeEnvVar: dir},
          isWindows: false,
        ),
        p.normalize(p.absolute(dir)),
      );
    });

    test('Windows prefers USERPROFILE over HOME (Git Bash, MSYS)', () {
      expect(
        pubRelayHome(
          environment: {'HOME': r'D:\home\me', 'USERPROFILE': r'C:\Users\me'},
          isWindows: true,
        ),
        r'C:\Users\me\pub_relay',
      );
    });

    test('macOS and Linux ignore USERPROFILE', () {
      expect(
        resolveUserHome(
          environment: {'USERPROFILE': '/somewhere'},
          isWindows: false,
          passwdPath: '/nonexistent',
          procStatusPath: '/nonexistent',
        ),
        isNull,
      );
    });

    test('is null without any home directory', () {
      expect(pubRelayHome(environment: const {}, isWindows: true), isNull);
    });
  });

  group('resolveUserHome without HOME (services, containers)', () {
    late File passwd;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('pub_relay_home_');
      addTearDown(() => dir.delete(recursive: true));
      passwd = File(p.join(dir.path, 'passwd'))
        ..writeAsStringSync(
          'root:x:0:0:root:/root:/bin/sh\n'
          'relay:x:998:998::/var/lib/relay:/usr/sbin/nologin\n'
          'nobody:x:65534:65534::/nonexistent:/usr/sbin/nologin\n'
          'www:x:33:33::/var/www:/usr/sbin/nologin\n',
        );
    });

    // The password-database homes are fictional: treat them as existing
    // unless a test says otherwise.
    bool everyDirExists(String _) => true;

    test('looks the user up by name in the password database', () {
      expect(
        resolveUserHome(
          environment: {'USER': 'relay'},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: '/nonexistent',
          directoryExists: everyDirExists,
        ),
        '/var/lib/relay',
      );
    });

    test('falls back to the uid from /proc', () {
      final status = File(p.join(passwd.parent.path, 'status'))
        ..writeAsStringSync('Name:\tpub_relay\nUid:\t998\t998\t998\t998\n');
      expect(
        resolveUserHome(
          environment: const {},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: status.path,
          directoryExists: everyDirExists,
        ),
        '/var/lib/relay',
      );
    });

    test('ignores placeholder and missing homes of system accounts', () {
      expect(
        resolveUserHome(
          environment: {'USER': 'nobody'},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: '/nonexistent',
          directoryExists: everyDirExists,
        ),
        isNull,
        reason: '/nonexistent is a placeholder',
      );
      expect(
        resolveUserHome(
          environment: {'USER': 'www'},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: '/nonexistent',
          directoryExists: (path) => false,
        ),
        isNull,
        reason: 'a home that does not exist is not used',
      );
    });

    test('is null when nothing identifies the user', () {
      expect(
        resolveUserHome(
          environment: const {},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: '/nonexistent',
        ),
        isNull,
      );
    });
  });
}
