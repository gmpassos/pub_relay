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
          'relay:x:998:998::/var/lib/relay:/usr/sbin/nologin\n',
        );
    });

    test('looks the user up by name in the password database', () {
      expect(
        resolveUserHome(
          environment: {'USER': 'relay'},
          isWindows: false,
          passwdPath: passwd.path,
          procStatusPath: '/nonexistent',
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
        ),
        '/var/lib/relay',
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
