/// `auth.token_from`: tokens read from `onepub login` and `dart pub token
/// add`, through pub's token store.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/pub_relay.dart';
import 'package:pub_relay/src/util/onepub_login.dart';
import 'package:pub_relay/src/util/pub_tokens.dart';
import 'package:test/test.dart';

void main() {
  late Directory home;
  late Map<String, String> env;

  setUp(() {
    home = Directory.systemTemp.createTempSync('pub_relay_tokens_');
    env = {'HOME': home.path, 'APPDATA': p.join(home.path, 'AppData')};
  });
  tearDown(() => home.deleteSync(recursive: true));

  /// Writes pub's token store, where this platform's pub would.
  void writeTokens(List<Map<String, String>> hosted) {
    final dir = dartConfigDirectory(environment: env)!;
    File(p.join(dir, pubTokensFileName))
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode({'version': 1, 'hosted': hosted}));
  }

  /// Writes the settings `onepub login` leaves.
  void writeOnePubLogin({
    String organisationId = 'org123',
    String? onepubUrl = 'https://onepub.dev',
  }) {
    File(p.join(home.path, '.onepub', 'onepub.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '# SettingsYaml settings file\n'
        'version: 3.0.0\n'
        '${onepubUrl == null ? '' : 'onepubUrl: $onepubUrl\n'}'
        'organisationId: $organisationId\n'
        'organisationName: Acme\n'
        'operatorEmail: someone@example.com\n',
      );
  }

  group('dartConfigDirectory', () {
    test('follows pub\'s rules on each platform', () {
      expect(
        dartConfigDirectory(
          environment: {'APPDATA': r'C:\Users\a\AppData\Roaming'},
          operatingSystem: 'windows',
        ),
        r'C:\Users\a\AppData\Roaming\dart',
      );
      expect(
        dartConfigDirectory(
          environment: {'HOME': '/Users/a'},
          operatingSystem: 'macos',
        ),
        '/Users/a/Library/Application Support/dart',
      );
      expect(
        dartConfigDirectory(
          environment: {'HOME': '/home/a', 'XDG_CONFIG_HOME': '/xdg'},
          operatingSystem: 'linux',
        ),
        '/xdg/dart',
      );
      expect(
        dartConfigDirectory(
          environment: {'HOME': '/home/a'},
          operatingSystem: 'linux',
        ),
        '/home/a/.config/dart',
      );
      expect(
        dartConfigDirectory(environment: {}, operatingSystem: 'linux'),
        isNull,
      );
      expect(
        dartConfigDirectory(environment: {}, operatingSystem: 'windows'),
        isNull,
      );
    });
  });

  test('normalizeHostedUrl compares like pub', () {
    expect(
      normalizeHostedUrl(Uri.parse('HTTPS://OnePub.dev:443/api/x')),
      'https://onepub.dev/api/x/',
    );
    expect(normalizeHostedUrl(Uri.parse('http://h:8080/')), 'http://h:8080/');
  });

  group('readPubToken', () {
    final url = Uri.parse('https://onepub.dev/api/org123/');

    test('reads a stored token', () {
      writeTokens([
        {'url': 'https://other.example/', 'token': 'other'},
        {'url': 'https://onepub.dev/api/org123', 'token': ' secret-token\n'},
      ]);
      final token = readPubToken(url, environment: env);
      expect(token.value, 'secret-token');
      expect(token.file, endsWith(pubTokensFileName));
      expect(token.environmentVariable, isNull);
    });

    test('reads a token stored as an environment variable name', () {
      writeTokens([
        {'url': url.toString(), 'env': 'MY_TOKEN'},
      ]);
      final token = readPubToken(url, environment: {...env, 'MY_TOKEN': 'v'});
      expect((token.value, token.environmentVariable), ('v', 'MY_TOKEN'));
      expect(
        () => readPubToken(url, environment: env),
        throwsA(
          isA<PubTokenException>().having(
            (e) => e.message,
            'message',
            contains('MY_TOKEN, which is not set'),
          ),
        ),
      );
    });

    void expectFailure(String contains_, {Map<String, String>? environment}) =>
        expect(
          () => readPubToken(
            url,
            environment: environment ?? env,
            loginHint: 'run `onepub login`',
          ),
          throwsA(
            isA<PubTokenException>().having(
              (e) => '$e',
              'message',
              contains(contains_),
            ),
          ),
        );

    test('explains what is missing', () {
      expectFailure('no pub token store');
      writeTokens([
        {'url': 'https://other.example/', 'token': 'x'},
      ]);
      expectFailure('no token for https://onepub.dev/api/org123/');
      expectFailure('run `onepub login`');
      File(
        p.join(dartConfigDirectory(environment: env)!, pubTokensFileName),
      ).writeAsStringSync('{not json');
      expectFailure('is not valid JSON');
      File(
        p.join(dartConfigDirectory(environment: env)!, pubTokensFileName),
      ).writeAsStringSync('{"version": 1}');
      expectFailure('has no hosted tokens');
      expectFailure('cannot locate', environment: const {});
    });
  });

  group('readOnePubLogin', () {
    test('reads the organisation and builds its hosted URL', () {
      writeOnePubLogin();
      final login = readOnePubLogin(environment: env);
      expect(login.organisationId, 'org123');
      expect(login.organisationName, 'Acme');
      expect('${login.hostedUrl}', 'https://onepub.dev/api/org123/');
    });

    test('a server URL with a trailing slash', () {
      writeOnePubLogin(onepubUrl: 'https://op.example.com/base/');
      expect(
        '${readOnePubLogin(environment: env).hostedUrl}',
        'https://op.example.com/base/api/org123/',
      );
    });

    test('defaults to the process environment', () {
      // The real user's files: only the paths are checked.
      expect(onepubSettingsFile(), anyOf(isNull, endsWith('onepub.yaml')));
      expect(dartConfigDirectory(), anyOf(isNull, endsWith('dart')));
    });

    test('unreadable settings and token store are reported', () async {
      writeOnePubLogin();
      writeTokens([]);
      final settings = p.join(home.path, '.onepub', 'onepub.yaml');
      final tokens = p.join(
        dartConfigDirectory(environment: env)!,
        pubTokensFileName,
      );
      await Process.run('chmod', ['000', settings, tokens]);
      addTearDown(() => Process.run('chmod', ['600', settings, tokens]));
      expect(
        () => readOnePubLogin(environment: env),
        throwsA(
          isA<OnePubLoginException>().having(
            (e) => e.message,
            'message',
            startsWith('cannot read'),
          ),
        ),
      );
      expect(
        () => readPubToken(
          Uri.parse('https://onepub.dev/api/org123/'),
          environment: env,
        ),
        throwsA(
          isA<PubTokenException>().having(
            (e) => e.message,
            'message',
            startsWith('cannot read'),
          ),
        ),
      );
    }, testOn: '!windows');

    test('reads an organisation id that YAML parses as a number', () {
      writeOnePubLogin(organisationId: '20241117');
      expect(
        '${readOnePubLogin(environment: env).hostedUrl}',
        'https://onepub.dev/api/20241117/',
      );
    });

    test('defaults the server, and honours ONEPUB_PATH', () {
      final dir = p.join(home.path, 'elsewhere');
      File(p.join(dir, 'onepub.yaml'))
        ..createSync(recursive: true)
        ..writeAsStringSync('organisationId: abc\n');
      final login = readOnePubLogin(environment: {...env, 'ONEPUB_PATH': dir});
      expect('${login.hostedUrl}', 'https://onepub.dev/api/abc/');
      expect(login.organisationName, isNull);
      expect(
        onepubSettingsFile(environment: {'USERPROFILE': r'C:\u'}),
        p.join(r'C:\u', '.onepub', 'onepub.yaml'),
      );
      expect(onepubSettingsFile(environment: const {}), isNull);
    });

    test('explains what is missing', () {
      Matcher failsWith(String text) => throwsA(
        isA<OnePubLoginException>().having(
          (e) => '$e',
          'message',
          contains(text),
        ),
      );
      expect(
        () => readOnePubLogin(environment: env),
        failsWith('run `onepub login`'),
      );
      expect(
        () => readOnePubLogin(environment: const {}),
        failsWith('HOME is not set'),
      );
      writeOnePubLogin(organisationId: 'OrganisationId_not_set');
      expect(
        () => readOnePubLogin(environment: env),
        failsWith('no OnePub organisation'),
      );
      writeOnePubLogin(onepubUrl: 'ftp://x');
      expect(
        () => readOnePubLogin(environment: env),
        failsWith('invalid onepubUrl'),
      );
      File(
        p.join(home.path, '.onepub', 'onepub.yaml'),
      ).writeAsStringSync('a: [');
      expect(
        () => readOnePubLogin(environment: env),
        failsWith('not valid YAML'),
      );
    });
  });

  group('auth.token_from', () {
    RelayConfig parse(String yaml) => parseRelayConfig(
      yaml,
      environment: env,
      overrides: ConfigOverrides(cacheDirectory: home.path),
    );

    List<String> problems(String yaml) {
      try {
        parse(yaml);
      } on ConfigException catch (e) {
        return e.problems;
      }
      fail('expected the configuration to be refused');
    }

    test('onepub: url and token from the onepub login', () {
      writeOnePubLogin();
      writeTokens([
        {'url': 'https://onepub.dev/api/org123/', 'token': 'onepub-secret'},
      ]);
      final config = parse('''
upstreams:
  - id: onepub
    auth:
      token_from: onepub
''');
      final upstream = config.upstreams['onepub']!;
      expect('${upstream.baseUrl}', 'https://onepub.dev/api/org123/');
      expect(upstream.auth.mode, UpstreamAuthMode.token);
      expect(upstream.auth.token!.value, 'onepub-secret');
      expect(upstream.auth.token!.source, startsWith('onepub login, '));
      // Redacted from logs like every other secret.
      expect(config.secrets.map((s) => s.value), contains('onepub-secret'));
    });

    test('onepub with an explicit url looks that url up', () {
      writeTokens([
        {'url': 'https://onepub.dev/api/other/', 'token': 'other-secret'},
      ]);
      final config = parse('''
upstreams:
  - id: onepub
    url: https://onepub.dev/api/other/
    auth:
      mode: token
      token_from: onepub
''');
      expect(config.upstreams['onepub']!.auth.token!.value, 'other-secret');
    });

    test('dart_pub: the token dart pub token add stored', () {
      writeTokens([
        {'url': 'https://pub.example.com/', 'token': 'pub-secret'},
      ]);
      final config = parse('''
upstreams:
  - id: private
    url: https://pub.example.com
    auth:
      token_from: dart_pub
''');
      final token = config.upstreams['private']!.auth.token!;
      expect(token.value, 'pub-secret');
      expect(token.source, startsWith('dart pub token, '));
    });

    test('dart_pub: a token stored as a variable name', () {
      writeTokens([
        {'url': 'https://pub.example.com/', 'env': 'PRIVATE_PUB_TOKEN'},
      ]);
      env['PRIVATE_PUB_TOKEN'] = 'from-variable';
      final token = parse('''
upstreams:
  - id: private
    url: https://pub.example.com
    auth:
      token_from: dart_pub
''').upstreams['private']!.auth.token!;
      expect(token.value, 'from-variable');
      expect(token.source, endsWith('env:PRIVATE_PUB_TOKEN'));
    });

    test('reports a missing login or token', () {
      expect(
        problems('''
upstreams:
  - id: onepub
    auth:
      token_from: onepub
'''),
        [contains('upstreams[0].url: not set, and no OnePub login')],
      );
      writeOnePubLogin();
      expect(
        problems('''
upstreams:
  - id: onepub
    auth:
      token_from: onepub
'''),
        [allOf(contains('token_from'), contains('run `onepub login`'))],
      );
      expect(
        problems('''
upstreams:
  - id: private
    url: https://pub.example.com/
    auth:
      token_from: dart_pub
'''),
        [contains('dart pub token add https://pub.example.com/')],
      );
    });

    test('refuses an empty token setting instead of an empty token', () {
      for (final key in ['token_from', 'token_env', 'token_file']) {
        expect(
          problems('''
upstreams:
  - id: a
    url: https://pub.example.com/
    auth:
      $key:
'''),
          [contains('auth.$key: must not be empty')],
          reason: key,
        );
      }
      expect(
        problems('''
upstreams:
  - id: a
    url: https://pub.example.com/
    auth:
      token_env: ""
'''),
        [contains('must not be empty')],
      );
    });

    test('refuses an unknown source, a second token and git sources', () {
      expect(
        problems('''
upstreams:
  - id: a
    url: https://pub.example.com/
    auth:
      token_from: keychain
'''),
        [contains('unknown source "keychain"')],
      );
      expect(
        problems('''
upstreams:
  - id: a
    url: https://pub.example.com/
    auth:
      token_from: dart_pub
      token_env: X
'''),
        [contains('use only one of token_from, token_env')],
      );
      expect(
        problems('''
upstreams:
  - id: a
    url: https://pub.example.com/
    auth:
      mode: passthrough
      token_from: dart_pub
'''),
        [contains('a token is only used with mode: token')],
      );
      expect(
        problems('''
git:
  sources:
    - id: gh
      url: https://github.com
      repositories: [acme/*]
      auth:
        token_from: onepub
'''),
        contains(contains('only for hosted upstreams')),
      );
    });
  });
}
