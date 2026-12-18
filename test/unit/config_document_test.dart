import 'package:pub_relay/src/config/config_document.dart';
import 'package:pub_relay/src/config/config_template.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart' show YamlException;

void main() {
  group('starterConfig', () {
    test('is a valid configuration', () {
      final doc = ConfigDocument(starterConfig());
      expect(doc.validate().problems, isEmpty);
      expect(doc.get(['upstreams', 0, 'id']), 'pub-dev');
    });

    test('writes the given server values, upstreams and routes', () {
      final doc = ConfigDocument(
        starterConfig(
          host: '127.0.0.1',
          port: 8888,
          cacheDirectory: '/tmp/c "x"',
          publicUrl: 'http://localhost:8888/',
          upstreams: [
            (id: 'onepub', url: 'https://onepub.dev/api/your-org-id/'),
          ],
        ),
      );
      final validation = doc.validate();
      expect(validation.problems, isEmpty);
      expect(doc.get(['server', 'port']), 8888);
      expect(doc.get(['cache', 'directory']), '/tmp/c "x"');
      expect(doc.get(['routes', 1, 'prefix']), '/onepub/');
      expect(validation.config!.upstreams.keys, ['pub-dev', 'onepub']);
    });
  });

  group('ConfigDocument', () {
    const commented = '''
# My relay.
server:
  # Local only.
  host: 127.0.0.1 # keep
  port: 8080

upstreams:
  - id: pub-dev
    url: https://pub.dev # the default
''';

    test('changes only the touched keys and keeps comments', () {
      final doc = ConfigDocument(commented);
      expect(doc.isDirty, isFalse);
      doc.set(['server', 'port'], 8888);
      expect(doc.isDirty, isTrue);
      expect(doc.text, contains('# My relay.'));
      expect(doc.text, contains('# Local only.'));
      expect(doc.text, contains('host: 127.0.0.1 # keep'));
      expect(doc.text, contains('url: https://pub.dev # the default'));
      expect(doc.text, contains('port: 8888'));
      expect(doc.originalText, commented);
    });

    test('creates missing parents, and removes maps left empty', () {
      final doc = ConfigDocument(commented);
      doc.set(['upstreams', 0, 'cache', 'metadata_ttl'], '2m');
      expect(doc.get(['upstreams', 0, 'cache', 'metadata_ttl']), '2m');
      doc.set(
        ['auth', 'tokens'],
        [
          {'name': 'ci', 'token_env': 'CI_TOKEN'},
        ],
      );
      expect(doc.mapAt(['auth'])['tokens'], hasLength(1));
      doc.remove(['upstreams', 0, 'cache', 'metadata_ttl']);
      expect(doc.get(['upstreams', 0, 'cache']), isNull);
      expect(doc.get(['upstreams', 0, 'id']), 'pub-dev');
      doc.remove(['missing', 'key']);
      doc.remove(const []);
    });

    test('appends to lists, creating them', () {
      final doc = ConfigDocument(commented);
      doc.append(['routes'], {'prefix': '/', 'upstream': 'pub-dev'});
      doc.append(['routes'], {'prefix': '/x/', 'upstream': 'pub-dev'});
      expect(doc.listAt(['routes']), hasLength(2));
      doc.remove(['routes', 0]);
      expect(doc.get(['routes', 0, 'prefix']), '/x/');
      expect(doc.listAt(['server']), isEmpty);
      expect(doc.mapAt(['routes']), isEmpty);
    });

    test('get returns null for paths that do not exist', () {
      final doc = ConfigDocument(commented);
      expect(doc.get(['upstreams', 5, 'id']), isNull);
      expect(doc.get(['upstreams', -1]), isNull);
      expect(doc.get(['server', 0]), isNull);
      expect(doc.get(['server', 'host', 'x']), isNull);
    });

    test('an empty or comment-only file starts as an empty map', () {
      final empty = ConfigDocument('');
      expect(empty.isDirty, isFalse);
      empty.set(['server', 'host'], '0.0.0.0');
      expect(empty.get(['server', 'host']), '0.0.0.0');

      final comments = ConfigDocument('# nothing yet\n');
      comments.set(['logging', 'level'], 'debug');
      expect(comments.text, startsWith('# nothing yet'));
      expect(comments.get(['logging', 'level']), 'debug');
      // Block style, as a person would write it.
      expect(comments.text, contains('logging:\n  level: debug'));
      comments.set(['server', 'port'], 9000);
      expect(comments.text, contains('server:\n  port: 9000'));
    });

    test('a refused edit is retried by rewriting an enclosing node', () {
      final doc = ConfigDocument('''
upstreams:
  - id: a
    url: https://a.example/
  - id: b
    url: https://b.example/
''');
      // set: a missing parent is built in the rewritten node.
      doc.debugRefusedEdits = 1;
      doc.set(['upstreams', 0, 'auth', 'mode'], 'token');
      expect(doc.get(['upstreams', 0, 'auth', 'mode']), 'token');
      // remove: a map key, and a list item.
      doc.debugRefusedEdits = 1;
      doc.remove(['upstreams', 0, 'url']);
      expect(doc.get(['upstreams', 0, 'url']), isNull);
      doc.debugRefusedEdits = 1;
      doc.remove(['upstreams', 1]);
      expect(doc.listAt(['upstreams']), hasLength(1));
      // append to a list.
      doc.debugRefusedEdits = 1;
      doc.append(['upstreams'], {'id': 'c', 'url': 'https://c.example/'});
      expect(doc.get(['upstreams', 1, 'id']), 'c');
      // A nested list item, rewritten from a higher ancestor.
      doc
        ..debugRefusedEdits = 1
        ..debugRefusedRewrites = 1;
      doc.set(['upstreams', 1, 'url'], 'https://c2.example/');
      expect(doc.get(['upstreams', 1, 'url']), 'https://c2.example/');
      // Every rewrite refused: the edit fails, and the text is unchanged.
      final before = doc.text;
      doc
        ..debugRefusedEdits = 1
        ..debugRefusedRewrites = 99;
      expect(() => doc.set(['upstreams', 0, 'id'], 'z'), throwsStateError);
      expect(doc.text, before);
    });

    group('new list items', () {
      /// What the wizard does for a new upstream: an empty item, then each
      /// key.
      void addUpstream(ConfigDocument doc) {
        final i = doc.listAt(const ['upstreams']).length;
        doc
          ..append(const ['upstreams'], <String, Object?>{})
          ..set(['upstreams', i, 'id'], 'onepub')
          ..set(['upstreams', i, 'url'], 'https://onepub.dev/api/your-org-id/')
          ..set(['upstreams', i, 'auth', 'mode'], 'token')
          ..set(['upstreams', i, 'auth', 'token_file'], 'tokens/onepub.token');
      }

      const onepubBlock = '''
  - id: onepub
    url: https://onepub.dev/api/your-org-id/
    auth:
      mode: token
      token_file: tokens/onepub.token''';

      test('are written as a block, not as a flow map', () {
        final doc = ConfigDocument(
          'upstreams:\n  - id: pub-dev\n    url: https://pub.dev\n',
        );
        addUpstream(doc);
        expect(doc.text, isNot(contains('{')));
        expect(
          doc.text,
          'upstreams:\n  - id: pub-dev\n    url: https://pub.dev\n'
          '$onepubBlock\n',
        );
        expect(doc.get(['upstreams', 1, 'auth', 'mode']), 'token');
      });

      test('go after the last item and its own comments, before the next '
          'section\'s', () {
        const before = '''
# My relay.
upstreams:
  - id: pub-dev
    url: https://pub.dev

  - id: a
    url: https://a.example/
    # auth:
    #   mode: token

# Routes: one per upstream.
routes:
  - prefix: /
    upstream: pub-dev
''';
        final doc = ConfigDocument(before);
        addUpstream(doc);
        expect(doc.text, '''
# My relay.
upstreams:
  - id: pub-dev
    url: https://pub.dev

  - id: a
    url: https://a.example/
    # auth:
    #   mode: token
$onepubBlock

# Routes: one per upstream.
routes:
  - prefix: /
    upstream: pub-dev
''');
      });

      test('a key into an empty flow map makes it a block', () {
        final doc = ConfigDocument('upstreams:\n  - id: a\n    auth: {}\n');
        doc.set(['upstreams', 0, 'auth', 'mode'], 'token');
        expect(
          doc.text,
          'upstreams:\n  - id: a\n    auth:\n      mode: token\n',
        );
      });

      test('a flow map the user wrote stays flow', () {
        final doc = ConfigDocument(
          'upstreams:\n  - id: a\n    auth: {mode: token}\n',
        );
        doc.set(['upstreams', 0, 'auth', 'token_env'], 'A');
        expect(doc.text, contains('auth: {mode: token, token_env: A}'));
      });

      test('a scalar appended to a block list', () {
        final doc = ConfigDocument('names:\n  - a\n# after\nx: 1\n');
        doc.append(const ['names'], 'b');
        expect(doc.text, 'names:\n  - a\n  - b\n# after\nx: 1\n');
      });
    });

    group('a Windows (CRLF) file keeps its line endings', () {
      /// Whether every `\n` in [text] ends a `\r\n`.
      bool onlyCrlf(String text) =>
          RegExp(r'(?<!\r)\n').allMatches(text).isEmpty;

      test('through the wizard\'s new item', () {
        final doc = ConfigDocument(
          'upstreams:\r\n  - id: a\r\n    url: b\r\n    # c\r\nroutes: []\r\n',
        );
        doc
          ..append(const ['upstreams'], <String, Object?>{})
          ..set(['upstreams', 1, 'id'], 'x')
          ..set(['upstreams', 1, 'auth', 'mode'], 'token');
        expect(onlyCrlf(doc.text), isTrue, reason: doc.text);
        expect(
          doc.text,
          'upstreams:\r\n  - id: a\r\n    url: b\r\n    # c\r\n'
          '  - id: x\r\n    auth:\r\n      mode: token\r\nroutes: []\r\n',
        );
      });

      test('through the rewrite after a refusal', () {
        final doc = ConfigDocument(
          'a:\r\n  b: 1\r\n  c: 2\r\n# end\r\nz: 1\r\n',
        )..debugRefusedEdits = 1;
        doc.set(['a', 'd'], {'e': 'x'});
        expect(onlyCrlf(doc.text), isTrue, reason: doc.text);
        expect(doc.get(['a', 'd', 'e']), 'x');
        expect(doc.text, contains('# end\r\nz: 1\r\n'));
      });
    });

    test('a map with non-string keys can be written', () {
      final doc = ConfigDocument('a: 1\n')..set(['b'], {1: 'x'});
      expect(doc.get(['b']), {'1': 'x'});
    });

    group('every edit is read back', () {
      const text = '''
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: a
    url: https://a.example/
# end
''';

      test('a misplaced set is redone, nothing stray left', () {
        final doc = ConfigDocument(text)..debugMisplacedEdits = 1;
        doc.set(['upstreams', 1, 'auth', 'mode'], 'token');
        expect(doc.get(['misplaced']), isNull);
        expect(doc.get(['upstreams', 1, 'auth']), {'mode': 'token'});
        expect(doc.get(['upstreams', 0, 'auth']), isNull);
        expect(doc.text, contains('# end'));
      });

      test('a misplaced remove or append is redone', () {
        final doc = ConfigDocument(text)..debugMisplacedEdits = 1;
        doc.remove(['upstreams', 1, 'url']);
        expect(doc.get(['misplaced']), isNull);
        expect(doc.get(['upstreams', 1]), {'id': 'a'});

        // A flow list goes through yaml_edit too.
        final flow = ConfigDocument('names: [a]\n')..debugMisplacedEdits = 1;
        flow.append(const ['names'], 'b');
        expect(flow.get(['misplaced']), isNull);
        expect(flow.get(['names']), ['a', 'b']);
      });

      test('the rewrite after a refusal is a block', () {
        final doc = ConfigDocument(text)..debugRefusedEdits = 1;
        doc.set(['upstreams', 1, 'auth'], {'mode': 'token', 'token_env': 'A'});
        expect(doc.text, isNot(contains('{')));
        expect(doc.get(['upstreams', 1, 'auth', 'token_env']), 'A');
        expect(doc.text, contains('# end'));
      });
    });

    test('set at the root replaces the document', () {
      final doc = ConfigDocument(commented)..set(const [], {'logging': {}});
      expect(doc.get(['server']), isNull);
    });

    test('replaceText swaps the whole text', () {
      final doc = ConfigDocument(commented)
        ..replaceText('logging:\n  level: info\n');
      expect(doc.get(['logging', 'level']), 'info');
      expect(doc.isDirty, isTrue);
    });

    test('validate separates problems from secret warnings', () {
      final invalid = ConfigDocument('server:\n  port: nope\n');
      final v1 = invalid.validate();
      expect(v1.isValid, isFalse);
      expect(v1.problems.single, contains('server.port'));

      final missingSecret = ConfigDocument('''
server:
  host: 0.0.0.0
auth:
  tokens:
    - name: ci
      token_env: PUB_RELAY_TEST_UNSET_TOKEN
''');
      final v2 = missingSecret.validate(environment: const {});
      expect(v2.isValid, isTrue);
      expect(v2.warnings.single, contains('PUB_RELAY_TEST_UNSET_TOKEN'));

      final ok = ConfigDocument(commented).validate(environment: const {});
      expect(ok.isValid, isTrue);
      expect(ok.warnings, isEmpty);
      expect(ok.config, isNotNull);

      // Without reading tokens, their keys are still checked, and each
      // placeholder says where its token would come from.
      final twoKeys = ConfigDocument('''
auth:
  tokens:
    - name: ci
      token_env: A
      token_file: b
''').validate();
      expect(twoKeys.problems.single, contains('use only one of'));
      final sources = ConfigDocument('''
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: a
    url: https://a.example/
    auth: {token_env: A_TOKEN}
  - id: b
    url: https://b.example/
    auth: {token_from: dart_pub}
  - id: c
    url: https://c.example/
    auth: {token_from: nope}
''').validate();
      expect(sources.problems.single, contains('unknown source "nope"'));
      final labels = ConfigDocument('''
upstreams:
  - id: a
    url: https://a.example/
    auth: {token_env: A_TOKEN}
  - id: b
    url: https://b.example/
    auth: {token_from: dart_pub}
  - id: c
    url: https://c.example/
    auth: {token_file: c.token}
''').validate(baseDirectory: '/base', environment: const {});
      final upstreams = labels.config!.upstreams;
      expect(upstreams['a']!.auth.token!.source, 'env:A_TOKEN (not read)');
      expect(upstreams['b']!.auth.token!.source, 'dart pub token (not read)');
      expect(upstreams['c']!.auth.token!.source, startsWith('file:'));

      // Text that is not YAML cannot be edited at all.
      expect(() => ConfigDocument('a: ['), throwsA(isA<YamlException>()));
    });
  });
}
