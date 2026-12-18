import 'dart:async';
import 'dart:io';

import 'package:omnytui/testing.dart';
import 'package:path/path.dart' as p;
import 'package:pub_relay/src/config/config_document.dart';
import 'package:pub_relay/src/config/config_template.dart';
import 'package:pub_relay/src/dashboard/config_session.dart';
import 'package:pub_relay/src/dashboard/config_wizard_view.dart';
import 'package:pub_relay/src/dashboard/text_diff.dart';
import 'package:pub_relay/src/util/env_file.dart';
import 'package:test/test.dart';

/// A running [ConfigWizardApp] on a [FakeTerminal].
class Wizard {
  final FakeTerminal term;
  final ConfigWizardApp app;
  final Future<void> done;

  Wizard._(this.term, this.app, this.done);

  ConfigWizardView get view => app.view;

  static Future<Wizard> start(ConfigSession session) async {
    final term = FakeTerminal(cols: 120, rows: 36);
    final app = ConfigWizardApp(terminal: term, session: session);
    final done = app.run();
    await pump();
    return Wizard._(term, app, done);
  }

  String get screen => frameText(term.lastFrame);

  /// Sends [keys] (strings are typed, lists are raw sequences, `#esc` is a
  /// bare Escape) one by one.
  Future<void> press(List<Object> keys) async {
    for (final key in keys) {
      if (key == #esc) {
        await escape();
        continue;
      }
      if (key is String) {
        term.sendKeys(key);
      } else {
        term.send(key as List<int>);
      }
      await pump(12);
    }
  }

  /// Moves the focus of an open form down [n] fields.
  Future<void> down(int n) => press([for (var i = 0; i < n; i++) Keys.down]);

  /// Submits the open form (End goes to the Submit row).
  Future<void> submitFromTop() => press([Keys.end, Keys.enter]);

  Future<void> escape() => pressEscape(term);
}

void main() {
  late Directory dir;
  late String configPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_wizard_');
    addTearDown(() => dir.delete(recursive: true));
    configPath = p.join(dir.path, 'pub_relay.yaml');
  });

  ConfigSession session(
    String? text, {
    String? path,
    String? home,
    Map<String, String> environment = const {},
    Map<String, String> processEnvironment = const {},
  }) => ConfigSession(
    path: path ?? configPath,
    document: ConfigDocument(text ?? starterConfig()),
    isNew: text == null,
    environment: environment,
    processEnvironment: processEnvironment,
    home: home ?? dir.path,
    defaultCacheDirectory: p.join(dir.path, 'cache'),
    describe: (config) => ['Listening on ${config.server.port}'],
  );

  test('a new file: guided setup of a reachable relay with a token', () async {
    final w = await Wizard.start(session(null));
    // Guided: the Server form opens first.
    expect(w.screen, contains('Host:'));
    await w.press(['0.0.0.0']);
    await w.submitFromTop();
    // The relay is now reachable by others: offered a client token.
    expect(w.screen, contains('Clients will need a token'));
    await w.press(['y']);
    expect(w.screen, contains('New client token'));
    expect(w.screen, contains('generate → env var'));
    await w.press(['ci']);
    await w.submitFromTop();
    expect(w.screen, contains('written to \$PUB_RELAY_TOKEN_CI'));
    // The guided walk goes on (Cache); Esc ends it, back at the menu.
    expect(w.screen, contains('Directory:'));
    await w.escape();
    await w.press(['s']);
    expect(w.screen, contains('Listening on 8080'));
    expect(w.screen, contains('\$PUB_RELAY_TOKEN_CI in pub_relay.env'));
    expect(w.screen, contains('+   host: 0.0.0.0'));
    await w.press([Keys.enter, 'y']);
    await w.done;
    expect(w.app.saved, isTrue);
    expect(w.app.backupPath, isNull);

    final saved = ConfigDocument(File(configPath).readAsStringSync());
    expect(saved.get(['server', 'host']), '0.0.0.0');
    expect(saved.get(['auth', 'tokens', 0, 'token_env']), 'PUB_RELAY_TOKEN_CI');
    final envFile = readEnvFile(envFilePath(dir.path))!;
    expect(envFile.values['PUB_RELAY_TOKEN_CI'], hasLength(64));
    // The saved configuration loads with the generated token.
    expect(saved.validate(environment: envFile.values).problems, isEmpty);
  });

  test('guided mode walks on to the next section, Esc stops it', () async {
    final w = await Wizard.start(session(null));
    await w.submitFromTop(); // Server, unchanged (local only: no offer)
    expect(w.screen, contains('Directory:')); // Cache
    await w.submitFromTop();
    expect(w.screen, contains('Level:')); // Logging
    await w.submitFromTop();
    expect(w.screen, contains(' Client auth')); // the token list
    await w.press(['n']);
    expect(w.screen, contains(' Upstreams'));
    await w.press(['n', 'n']); // Routes, Git sources
    expect(w.screen, contains(' Git sources'));
    await w.press(['n']);
    expect(w.screen, contains('Networks:')); // Security
    await w.escape();
    expect(w.screen, contains('Configuration wizard'));
    await w.press(['q', 'y']);
    await w.done;
    expect(w.app.saved, isFalse);
    expect(File(configPath).existsSync(), isFalse);
  });

  test('upstreams: add with a route, rename, remove with references', () async {
    File(configPath).writeAsStringSync(starterConfig());
    final s = session(starterConfig())
      ..isNew = false
      ..document.set(['default_upstream'], 'pub-dev');
    final w = await Wizard.start(s);
    await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter]);
    expect(w.screen, contains(' Upstreams'));
    expect(w.screen, contains('pub-dev'));
    await w.press(['a']);
    expect(w.screen, contains('Add an upstream'));
    await w.press([Keys.down, Keys.enter]); // Submit: hosted repository
    expect(w.screen, contains('New hosted upstream'));
    await w.press(['onepub', Keys.down, 'https://onepub.dev/api/your-org-id/']);
    await w.down(2); // Token from
    await w.press([Keys.right, Keys.right, Keys.right]); // onepub login
    await w.submitFromTop();
    expect(w.screen, contains('Serve onepub at /onepub/?'));
    await w.press(['y']);
    expect(w.screen, contains('Added onepub and its route /onepub/'));
    var doc = s.document;
    expect(doc.get(['upstreams', 1, 'auth', 'token_from']), 'onepub');
    expect(doc.get(['routes', 1, 'upstream']), 'onepub');
    // Written as block YAML, the way a person would, not `- {id: …}`.
    expect(doc.text, contains('\n  - id: onepub\n'));
    expect(doc.text, contains('\n    auth:\n      token_from: onepub'));
    expect(doc.text, isNot(contains('- {')));

    // Rename pub-dev: its route and default_upstream follow.
    await w.press([Keys.home, Keys.enter]);
    await w.press([for (var i = 0; i < 7; i++) Keys.backspace, 'pubdev']);
    await w.submitFromTop();
    expect(doc.get(['upstreams', 0, 'id']), 'pubdev');
    expect(doc.get(['routes', 0, 'upstream']), 'pubdev');
    expect(doc.get(['default_upstream']), 'pubdev');

    // Remove it: its route and default_upstream go too.
    await w.press(['x']);
    expect(w.screen, contains('Remove pubdev?'));
    await w.press(['y']);
    expect(w.screen, contains('Also removed it from route /'));
    doc = s.document;
    expect(doc.listAt(['upstreams']), hasLength(1));
    expect(doc.listAt(['routes']), hasLength(1));
    expect(doc.get(['default_upstream']), isNull);
    await w.escape();
    await w.press(['q', 'y']);
    await w.done;
  });

  test('git sources, a git view and its packages', () async {
    final s = session('upstreams:\n  - id: pub-dev\n    url: https://pub.dev\n')
      ..isNew = false;
    final w = await Wizard.start(s);
    // Git sources.
    await w.press([for (var i = 0; i < 6; i++) Keys.down, Keys.enter, 'a']);
    expect(w.screen, contains('New git source'));
    await w.press(['gh', Keys.down, 'https://github.com', Keys.down, 'acme/*']);
    await w.down(2); // Token from
    await w.press([Keys.right, Keys.down, 'GH_TOKEN']); // env var GH_TOKEN
    await w.submitFromTop();
    expect(
      s.document.get(['git', 'sources', 0, 'auth', 'token_env']),
      'GH_TOKEN',
    );
    await w.escape();

    // A git packages upstream.
    await w.press([Keys.up, Keys.up, Keys.enter, 'a']);
    await w.press([Keys.right, Keys.down, Keys.enter]); // git packages
    expect(w.screen, contains('New git packages upstream'));
    await w.press(['acme', Keys.down, 'gh', Keys.down, 'acme/{{package}}']);
    await w.press([Keys.down, 'acme_*']);
    await w.submitFromTop();
    expect(s.document.get(['upstreams', 1, 'git', 'source']), 'gh');

    // Its packages.
    await w.press([Keys.end, Keys.up, 'p']);
    expect(w.screen, contains('Packages of acme'));
    await w.press(['a', 'tools', Keys.down, 'acme/tools']);
    await w.submitFromTop();
    expect(
      s.document.get(['upstreams', 1, 'git', 'packages', 'tools']),
      'acme/tools',
    );
    await w.press([Keys.home, Keys.enter, Keys.down, Keys.down, 'pkgs/tools']);
    await w.submitFromTop();
    expect(s.document.get(['upstreams', 1, 'git', 'packages', 'tools']), {
      'repository': 'acme/tools',
      'path': 'pkgs/tools',
    });
    expect(w.screen, contains('tools'));
    expect(w.screen, contains('acme/tools / pkgs/tools'));
    await w.press(['x', 'y']);
    expect(s.document.get(['upstreams', 1, 'git', 'packages']), isNull);
    await w.escape();

    // Removing the git source warns about the view still using it.
    await w.escape();
    await w.press([Keys.down, Keys.down, Keys.enter, 'x', 'y']);
    expect(w.screen, contains('Still used by acme'));
    final validation = s.validate();
    expect(validation.isValid, isFalse);
    await w.escape();
    await w.press(['s']);
    expect(w.screen, contains('Problems: fix them before saving'));
    await w.press([Keys.enter, 'q', 'y']);
    await w.done;
  });

  test('a client token generated into a private file', () async {
    final s = session('server:\n  host: 127.0.0.1\n')..isNew = false;
    final w = await Wizard.start(s);
    await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
    await w.press(['alice', Keys.down]);
    // Token from: none, env var, file, generate → env var (where a new token
    // starts), generate → file.
    expect(w.screen, contains('generate → env var'));
    await w.press([Keys.right]);
    await w.submitFromTop();
    // Stored relative to the config, which sits in the home here.
    expect(
      s.document.get(['auth', 'tokens', 0, 'token_file']),
      p.join('tokens', 'client-alice.token'),
    );
    final file = p.join(dir.path, 'tokens', 'client-alice.token');
    expect(File(file).existsSync(), isFalse); // written on save
    await w.escape();
    await w.press(['s', Keys.enter, 'y']);
    await w.done;
    expect(File(file).readAsStringSync().trim(), hasLength(64));
    if (!Platform.isWindows) {
      expect(File(file).statSync().modeString(), 'rw-------');
    }
  });

  test('token forms say how to choose, and suggest where tokens go', () async {
    final s = session('server:\n  host: 127.0.0.1\n')..isNew = false;
    final w = await Wizard.start(s);
    await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
    expect(w.screen, contains('Space/←→ choose'));
    // Nothing to suggest until the token has a name.
    await w.press([Keys.down, Keys.down]);
    expect(w.screen, isNot(contains('PUB_RELAY_TOKEN_')));
    await w.press([Keys.home, 'build bot', Keys.down]);
    expect(w.screen, contains('Space/←→ picks the source'));
    // The suggestion shows in the empty field, after the caret.
    await w.press([Keys.down]);
    expect(w.screen, contains('▏PUB_RELAY_TOKEN_BUILD_BOT'));
    // It follows the source.
    await w.press([Keys.up, Keys.right, Keys.down]); // generate → file
    expect(
      w.screen,
      contains('▏${p.join('tokens', 'client-build_bot.token')}'),
    );

    // An existing variable must be named: blank is refused, → names it.
    await w.press([Keys.up, Keys.left, Keys.left, Keys.left]); // env var
    await w.submitFromTop();
    expect(w.screen, contains('enter the variable name'));
    expect(s.document.get(['auth']), isNull);
    await w.press([Keys.home, Keys.down, Keys.down, Keys.right]);
    await w.submitFromTop();
    expect(
      s.document.get(['auth', 'tokens', 0, 'token_env']),
      'PUB_RELAY_TOKEN_BUILD_BOT',
    );

    // Editing: clear the field, pick file, and → fills in the suggestion.
    await w.press([Keys.enter, Keys.down, Keys.down]);
    await w.press([for (var i = 0; i < 25; i++) Keys.backspace]);
    await w.press([Keys.up, Keys.right, Keys.down, Keys.right]); // file, →
    expect(
      w.screen,
      contains('${p.join('tokens', 'client-build_bot.token')}▏'),
    );
    await w.submitFromTop();
    expect(
      s.document.get(['auth', 'tokens', 0, 'token_file']),
      p.join('tokens', 'client-build_bot.token'),
    );
    expect(s.document.get(['auth', 'tokens', 0, 'token_env']), isNull);
    await w.press([#esc, 'q', 'y']);
    await w.done;
  });

  test('an upstream token variable: suggested, refused blank', () async {
    final s = session(starterConfig())..isNew = false;
    final w = await Wizard.start(s);
    await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'a']);
    await w.press([Keys.down, Keys.enter]); // Submit: hosted repository
    expect(w.screen, contains('Space/←→ choose'));
    await w.press(['onepub', Keys.down, 'https://onepub.dev/api/your-org-id/']);
    await w.down(2); // Token from
    // The URL is typed as one key per character; let the form catch up.
    await pump(60);
    expect(w.screen, contains('Space/←→ picks the source'));
    await w.press([Keys.right]); // env var
    await w.down(1);
    expect(w.screen, contains('▏PUB_RELAY_UPSTREAM_ONEPUB_TOKEN'));
    await w.submitFromTop();
    expect(w.screen, contains('enter the variable name'));
    // Id, URL, Auth mode, Token, then Var / file.
    await w.press([Keys.home, for (var i = 0; i < 4; i++) Keys.down]);
    expect(w.screen, contains('▏PUB_RELAY_UPSTREAM_ONEPUB_TOKEN'));
    await w.press([Keys.right]);
    await w.submitFromTop();
    await w.press(['n']); // no route
    expect(
      s.document.get(['upstreams', 1, 'auth', 'token_env']),
      'PUB_RELAY_UPSTREAM_ONEPUB_TOKEN',
    );
    await w.press([#esc, 'q', 'y']);
    await w.done;
  });

  test('form errors keep the form open', () async {
    final s = session('server:\n  port: 8080\n')..isNew = false;
    final w = await Wizard.start(s);
    await w.press([Keys.enter, Keys.down, 'x']);
    await w.submitFromTop();
    expect(w.screen, contains('"8080x" is not a whole number'));
    expect(w.screen, contains('Port:'));
    await w.escape();
    await w.press(['A']);
    expect(w.screen, contains('Advanced fields shown'));
    await w.press(['q']);
    await w.done; // nothing changed: quits at once
  });

  group('suggestions', () {
    test('built-in defaults and the cache directory; → accepts', () async {
      final s = session('server:\n  port: 8080\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.enter]); // Server
      // Host is empty: its default is offered, with how to take it.
      expect(w.screen, contains('▏127.0.0.1'));
      expect(w.screen, contains('→ accepts the suggestion'));
      await w.press([Keys.right]);
      expect(w.screen, contains('127.0.0.1▏'));
      // Public URL has no default and nothing to suggest.
      await w.press([Keys.down, Keys.down]);
      expect(w.screen, isNot(contains('→ accepts the suggestion')));
      await w.submitFromTop();
      expect(s.document.get(['server', 'host']), '127.0.0.1');

      // A blank field still means "the default": nothing is written.
      await w.press([Keys.down, Keys.enter]); // Cache
      expect(w.screen, contains('▏cache')); // relative to the config
      await w.submitFromTop();
      expect(s.document.get(['cache', 'directory']), isNull);
      await w.press(['q', 'y']);
      await w.done;
    });

    test('upstream URL, route prefix and upstream, default upstream', () async {
      final s = session(
        'upstreams:\n'
        '  - id: pub-dev\n'
        '    url: https://pub.dev\n'
        '  - id: onepub\n'
        '    url: https://onepub.example/\n'
        'routes:\n'
        '  - prefix: /\n'
        '    upstream: pub-dev\n',
      )..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'a']);
      await w.press([Keys.down, Keys.enter]); // hosted repository
      await w.press(['pubdev', Keys.down]);
      expect(w.screen, contains('▏https://pub.dev'));
      await w.press(['x', Keys.backspace]); // typed text hides it
      await w.press([#esc, #esc]);

      // Routes: the upstream no route serves yet.
      await w.press([Keys.down, Keys.enter, 'a']);
      expect(w.screen, contains('▏/onepub/'));
      await w.press([Keys.right, Keys.down]);
      expect(w.screen, contains('▏onepub'));
      await w.press([Keys.right]);
      await w.submitFromTop();
      expect(s.document.get(['routes', 1, 'prefix']), '/onepub/');
      expect(
        '${s.document.get(['routes', 1, 'upstream'])}',
        contains('onepub'),
      );

      // The default upstream: pub-dev, being listed.
      await w.press(['d']);
      expect(w.screen, contains('▏pub-dev'));
      await w.press([#esc, #esc, 'q', 'y']);
      await w.done;
    });

    test('git source URL and username, view source and repositories', () async {
      final s = session(
        'git:\n'
        '  sources:\n'
        '    - id: gh\n'
        '      url: https://github.com\n'
        '      repositories: [acme/*]\n',
      )..isNew = false;
      final w = await Wizard.start(s);
      await w.press(['A']); // advanced fields: the username is one
      await w.press([for (var i = 0; i < 6; i++) Keys.down, Keys.enter, 'a']);
      await w.press(['gitlab-corp', Keys.down]);
      expect(w.screen, contains('▏https://gitlab.com'));
      await w.press([Keys.right]);
      expect(w.screen, contains('oauth2')); // the username, unfocused
      // Repositories: the owner the file already uses.
      await w.press([Keys.down]);
      expect(w.screen, contains('▏acme/*'));
      await w.press([#esc, #esc]);

      // A git packages upstream: its source and convention repository.
      await w.press([Keys.up, Keys.up, Keys.enter, 'a']);
      await w.press([Keys.right, Keys.down, Keys.enter]); // git packages
      expect(w.screen, contains('acme/{{package}}'));
      expect(w.screen, contains('v{{version}}')); // the tag pattern default
      await w.press(['acme', Keys.down, Keys.right]);
      await w.press([Keys.down, Keys.right]);
      await w.submitFromTop();
      expect(s.document.get(['upstreams', 1, 'git', 'source']), 'gh');
      expect(
        s.document.get(['upstreams', 1, 'git', 'convention', 'repository']),
        'acme/{{package}}',
      );

      // A package: the repository follows its name.
      await w.press([Keys.end, Keys.up, 'p', 'a', 'tools', Keys.down]);
      expect(w.screen, contains('▏acme/tools'));
      await w.press([Keys.right]);
      await w.submitFromTop();
      expect(
        s.document.get(['upstreams', 1, 'git', 'packages', 'tools']),
        'acme/tools',
      );
      await w.press([#esc, #esc, 'q', 'y']);
      await w.done;
    });

    test('an upstream cache field suggests the inherited value', () async {
      final s = session(
        'cache:\n'
        '  metadata_ttl: 1h\n'
        'upstreams:\n'
        '  - id: onepub\n'
        '    url: https://onepub.example/\n',
      )..isNew = false;
      final w = await Wizard.start(s);
      await w.press(['A']); // every cache field
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter]);
      await w.press([Keys.enter]); // edit onepub
      final screen = w.screen;
      // The file's own policy (1h), not the built-in 10m; the not-found TTL
      // is not set globally, so it offers the built-in 1m.
      expect(screen, contains('1h'));
      expect(screen, isNot(contains('10m')));
      expect(screen, contains('1m'));
      await w.press([#esc, #esc, 'q']);
      await w.done;
    });

    test('no /pub-dev/ route suggested: pub-dev is served at /', () async {
      final s = session('server:\n  port: 8080\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 5; i++) Keys.down, Keys.enter, 'a']);
      expect(w.screen, contains('Prefix'));
      expect(w.screen, isNot(contains('/pub-dev/')));
      await w.press([#esc, #esc, 'q']);
      await w.done;
    });

    test("security: this machine's networks", () async {
      final s = session('server:\n  port: 8080\n')
        ..isNew = false
        ..localNetworks = const ['192.168.1.0/24'];
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 7; i++) Keys.down, Keys.enter]);
      expect(w.screen, contains('▏127.0.0.1/32, ::1/128, 192.168.1.0/24'));
      await w.press([Keys.right]);
      await w.submitFromTop();
      expect(s.document.get(['security', 'allowed_networks']), [
        '127.0.0.1/32',
        '::1/128',
        '192.168.1.0/24',
      ]);
      await w.press(['q', 'y']);
      await w.done;
    });
  });

  group('review fixes', () {
    test('a failed submit leaves nothing behind (upstreams)', () async {
      final s = session('logging:\n  level: info\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'a']);
      await w.submitFromTop(); // hosted repository
      await w.submitFromTop(); // no id: refused
      expect(w.screen, contains('Id is required'));
      expect(s.document.get(['upstreams']), isNull);
      await w.press([Keys.home, 'onepub', Keys.down, 'https://o.example/']);
      await w.submitFromTop();
      // pub.dev was kept once, and the new upstream added once.
      expect(
        [
          for (final u in s.document.listAt(['upstreams'])) (u as Map)['id'],
        ],
        ['pub-dev', 'onepub'],
      );
      await w.press([#esc, 'q', 'y']);
      await w.done;
    });

    test('a failed submit leaves nothing behind (client tokens)', () async {
      final s = session('server:\n  port: 8080\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      // env var (two steps back from generate → env var), a bad name.
      await w.press(['ci', Keys.down, Keys.left, Keys.left, Keys.down, 'C I']);
      await w.submitFromTop();
      expect(w.screen, contains('is not a valid environment variable name'));
      expect(s.document.get(['auth']), isNull);
      await w.press([Keys.home, Keys.down, Keys.down]);
      await w.press([for (var i = 0; i < 3; i++) Keys.backspace, 'CI_TOKEN']);
      await w.submitFromTop();
      expect(s.document.listAt(['auth', 'tokens']), [
        {'name': 'ci', 'token_env': 'CI_TOKEN'},
      ]);
      await w.press([Keys.home, 'x', 'y', #esc]);
      await w.press(['q', 'y']);
      await w.done;
    });

    test('a git view as the first upstream keeps pub.dev', () async {
      final s = session('git:\n  sources: []\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'a']);
      await w.press([Keys.right]);
      await w.submitFromTop(); // git packages
      await w.press(['acme', Keys.down, 'gh']);
      await w.submitFromTop();
      expect(
        [
          for (final u in s.document.listAt(['upstreams'])) (u as Map)['id'],
        ],
        ['pub-dev', 'acme'],
      );
      await w.press([#esc, 'q', 'y']);
      await w.done;
    });

    test('a value the table does not list is kept, untouched', () async {
      const text = 'logging:\n  level: warn # quiet\n';
      final s = session(text)..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.enter]);
      expect(w.screen, contains('warn'));
      await w.submitFromTop();
      expect(s.document.text, text);
      expect(s.hasChanges, isFalse);
      await w.press(['q']);
      await w.done;
    });

    test('renaming and removing a git source updates token scopes', () async {
      final s = session('''
git:
  sources:
    - id: gh
      url: https://github.com
      repositories: [acme/*]
auth:
  tokens:
    - name: ci
      token_env: CI_TOKEN
      upstreams: [gh]
''')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 6; i++) Keys.down, Keys.enter]);
      await w.press([Keys.enter, Keys.backspace, Keys.backspace, 'github']);
      await w.submitFromTop();
      expect(s.document.get(['auth', 'tokens', 0, 'upstreams']), ['github']);
      await w.press(['x', 'y']);
      expect(w.screen, contains('the scope of token ci'));
      expect(s.document.get(['auth', 'tokens', 0, 'upstreams']), isEmpty);
      await w.press([#esc, 'q', 'y']);
      await w.done;
    });

    test('generating into an existing token file is refused', () async {
      final existing = File(p.join(dir.path, 'tokens', 'client-alice.token'))
        ..createSync(recursive: true)
        ..writeAsStringSync('in-use\n');
      final s = session('server:\n  port: 8080\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      await w.press(['alice', Keys.down, Keys.right]); // generate → file
      await w.submitFromTop();
      expect(w.screen, contains('already exists'));
      expect(s.document.get(['auth']), isNull);
      expect(s.pendingSecrets, isEmpty);
      expect(existing.readAsStringSync(), 'in-use\n');
      await w.press([#esc, #esc, 'q']);
      await w.done;
    });

    test('a generated token that was removed again is not written', () async {
      final s = session('server:\n  port: 8080\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      await w.press(['ci']);
      await w.submitFromTop(); // generate → env var, where a new token starts
      expect(s.pendingSecrets, hasLength(1));
      await w.press([Keys.home, 'x', 'y', #esc]);
      await w.press(['s']);
      expect(w.screen, isNot(contains('Generated tokens')));
      await w.press([Keys.enter, 'y']);
      await w.done;
      expect(File(envFilePath(dir.path)).existsSync(), isFalse);
    });

    test('a relative token file is written next to the config', () async {
      // The config is not in the home, so "next to the config" and "in the
      // home" are different places.
      final elsewhere = p.join(dir.path, 'etc', 'pub_relay.yaml');
      final s = session(
        'server:\n  port: 8080\n',
        path: elsewhere,
        home: p.join(dir.path, 'home'),
      )..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      await w.press(['bob', Keys.down, Keys.right]); // generate → file
      await w.press([Keys.down, 'secrets/bob.token']);
      await w.submitFromTop();
      expect(
        s.document.get(['auth', 'tokens', 0, 'token_file']),
        'secrets/bob.token',
      );
      await w.press([#esc, 's', Keys.enter, 'y']);
      await w.done;
      final file = File(p.join(dir.path, 'etc', 'secrets', 'bob.token'));
      expect(file.readAsStringSync().trim(), hasLength(64));
      expect(
        File(p.join(dir.path, 'home', 'secrets', 'bob.token')).existsSync(),
        isFalse,
      );
    });

    test('a generated env token never takes a variable in use', () async {
      final s = session(
        'server:\n  port: 8080\n',
        environment: const {'ONEPUB_TOKEN': 'in-use', 'SHELL_TOKEN': 'x'},
        processEnvironment: const {'SHELL_TOKEN': 'x'},
      )..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      await w.press(['ci', Keys.down, Keys.down, 'ONEPUB_TOKEN']);
      await w.submitFromTop();
      expect(w.screen, contains('already set in pub_relay.env'));
      await w.press([Keys.home, Keys.down, Keys.down]);
      await w.press([for (var i = 0; i < 12; i++) Keys.backspace]);
      await w.press(['SHELL_TOKEN']);
      await w.submitFromTop();
      expect(w.screen, contains('set in the environment'));
      expect(s.pendingSecrets, isEmpty);
      expect(s.document.get(['auth']), isNull);
      await w.press([#esc, #esc, 'q']);
      await w.done;
    });

    test('a package cannot replace another one', () async {
      final s = session('''
upstreams:
  - id: acme
    git:
      source: gh
      packages:
        tools: acme/tools
        core: acme/core
''')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'p']);
      await w.press([Keys.enter]); // tools
      await w.press([for (var i = 0; i < 5; i++) Keys.backspace, 'core']);
      await w.submitFromTop();
      expect(w.screen, contains('Package core is already listed.'));
      expect(
        s.document.get(['upstreams', 0, 'git', 'packages', 'tools']),
        'acme/tools',
      );
      expect(
        s.document.get(['upstreams', 0, 'git', 'packages', 'core']),
        'acme/core',
      );
      await w.press([#esc, #esc, #esc, 'q']);
      await w.done;
    });

    test('numbers shown unchanged are not rewritten as strings', () async {
      const text = 'cache:\n  metadata_ttl: 600\n  max_archive_size: 1048576\n';
      final s = session(text)..isNew = false;
      final w = await Wizard.start(s);
      await w.press(['A', Keys.down, Keys.enter]); // advanced on, Cache
      await w.submitFromTop();
      expect(s.document.text, text);
      await w.press(['q']);
      await w.done;
    });

    test('adding pub-dev itself first does not duplicate it', () async {
      final s = session('logging:\n  level: info\n')..isNew = false;
      final w = await Wizard.start(s);
      await w.press([for (var i = 0; i < 4; i++) Keys.down, Keys.enter, 'a']);
      await w.submitFromTop(); // hosted
      await w.press(['pub-dev', Keys.down, 'https://mirror.example/']);
      await w.submitFromTop();
      expect(s.document.listAt(['upstreams']), [
        {'id': 'pub-dev', 'url': 'https://mirror.example/'},
      ]);
      await w.press([#esc, 'q', 'y']);
      await w.done;
    });

    test('Esc in the offered token form ends the guided walk', () async {
      final w = await Wizard.start(session(null));
      await w.press(['0.0.0.0']);
      await w.submitFromTop();
      await w.press(['y']); // generate a token
      expect(w.screen, contains('New client token'));
      await w.escape();
      await w.press([Keys.down, Keys.down, Keys.enter]); // Logging
      await w.submitFromTop();
      // Back at the menu, not walked on to Client auth.
      expect(w.screen, contains('Configuration wizard'));
      expect(w.screen, isNot(contains('n next')));
      await w.press(['q', 'y']);
      await w.done;
    });

    test('a failed save can be retried', () async {
      // The home is a file, so writing pub_relay.env in it fails.
      final notADir = File(p.join(dir.path, 'not-a-dir'))
        ..writeAsStringSync('');
      final s = session('server:\n  port: 8080\n', home: notADir.path)
        ..isNew = false;
      final tokenFile = p.join(dir.path, 'ci.token');
      s.pendingSecrets
        ..add(PendingSecret.file(tokenFile, 'a' * 64))
        ..add(const PendingSecret.env('CI_TOKEN', 'b'));
      s.document.set(
        ['auth', 'tokens'],
        [
          {'name': 'ci', 'token_file': tokenFile},
          {'name': 'ci2', 'token_env': 'CI_TOKEN'},
        ],
      );
      await expectLater(s.save(), throwsA(anything));
      expect(File(tokenFile).existsSync(), isTrue);
      expect(File(configPath).existsSync(), isFalse);
      // The written token file is no longer pending: a retry does not
      // refuse it; the env token still is.
      expect(s.pendingSecrets.map((x) => x.where), [
        '\$CI_TOKEN in pub_relay.env',
      ]);
    });
  });

  group('routes and references', () {
    const text = '''
git:
  sources:
    - id: gh
      url: https://github.com
      repositories: [acme/*]
upstreams:
  - id: acme
    git:
      source: gh
      convention: {repository: 'acme/{{package}}', names: [acme_*]}
  - id: main
    url: https://pub.dev
routes:
  - prefix: /
    upstreams: [acme, main]
auth:
  tokens:
    - name: legacy
      token: inline-token-0123456789
security:
  allow_inline_secrets: true
''';

    test('routes with several upstreams follow renames and removals', () async {
      final s = session(text)..isNew = false;
      final w = await Wizard.start(s);
      // Routes: edit "/" to a single upstream, then back to two.
      await w.press([for (var i = 0; i < 5; i++) Keys.down, Keys.enter]);
      expect(w.screen, contains('acme, main'));
      await w.press([Keys.enter, Keys.down]);
      await w.press([for (var i = 0; i < 10; i++) Keys.backspace, 'main']);
      await w.submitFromTop();
      expect(s.document.get(['routes', 0, 'upstream']), 'main');
      expect(s.document.get(['routes', 0, 'upstreams']), isNull);
      await w.press([Keys.enter, Keys.down]);
      await w.press([for (var i = 0; i < 4; i++) Keys.backspace, 'acme, main']);
      await w.submitFromTop();
      expect(s.document.get(['routes', 0, 'upstreams']), ['acme', 'main']);
      // Add a route, and set the default upstream ('d').
      await w.press(['a', '/m/', Keys.down, 'main']);
      await w.submitFromTop();
      expect(s.document.get(['routes', 1, 'prefix']), '/m/');
      await w.press(['d', 'main']);
      await w.submitFromTop();
      expect(s.document.get(['default_upstream']), 'main');
      await w.press([#esc]);

      // Rename "main": the route list, the single route and the default.
      await w.press([Keys.up, Keys.enter, Keys.down, Keys.enter]);
      await w.press([for (var i = 0; i < 4; i++) Keys.backspace, 'hosted']);
      await w.submitFromTop();
      expect(s.document.get(['routes', 0, 'upstreams']), ['acme', 'hosted']);
      expect(s.document.get(['routes', 1, 'upstream']), 'hosted');
      expect(s.document.get(['default_upstream']), 'hosted');
      // Remove "acme": dropped from the list route, which keeps "hosted".
      await w.press([Keys.up, 'x', 'y']);
      expect(s.document.get(['routes', 0, 'upstreams']), ['hosted']);
      await w.press([#esc]);

      // Rename the git source: nothing uses it now but the check runs.
      await w.press([Keys.down, Keys.down, Keys.enter, Keys.enter]);
      await w.press([Keys.backspace, Keys.backspace, 'github']);
      await w.submitFromTop();
      expect(s.document.get(['git', 'sources', 0, 'id']), 'github');
      await w.press([#esc]);

      // Client auth: the inline token is shown and kept; 'r' sets required.
      await w.press([Keys.up, Keys.up, Keys.up, Keys.enter]);
      expect(w.screen, contains('inline token'));
      await w.press([Keys.enter]);
      expect(w.screen, contains('inline (keep)'));
      await w.submitFromTop();
      expect(
        s.document.get(['auth', 'tokens', 0, 'token']),
        'inline-token-0123456789',
      );
      await w.press(['r', Keys.right, Keys.right]); // (default) → false
      await w.submitFromTop();
      expect(s.document.get(['auth', 'required']), false);
      await w.press(['A']);
      expect(w.screen, contains('Advanced fields shown'));
      await w.press([#esc]);
      // The menu summaries, then Review & save and Quit from the menu.
      expect(w.screen, contains('not required'));
      await w.press([Keys.end, Keys.up, Keys.enter]); // Review & save
      expect(w.screen, contains('Review'));
      await w.press([Keys.enter, 'n', Keys.end, Keys.enter, 'y']); // Quit
      await w.done;
      expect(w.app.saved, isFalse);
    });

    test('form errors in token and package forms', () async {
      final s = session(text)..isNew = false;
      final w = await Wizard.start(s);
      await w.press([Keys.down, Keys.down, Keys.down, Keys.enter, 'a']);
      // Back three steps from generate → env var to none.
      await w.press(['x', Keys.down, Keys.left, Keys.left, Keys.left]);
      await w.submitFromTop(); // source none
      expect(w.screen, contains('A client token needs a source.'));
      // Forward three steps to generate → env var again.
      await w.press([Keys.home, Keys.down, Keys.right, Keys.right, Keys.right]);
      await w.press([Keys.down, 'bad name']);
      await w.submitFromTop();
      expect(w.screen, contains('"bad name" is not a valid'));
      await w.press([Keys.home, Keys.end, Keys.up, Keys.up]); // upstreams
      await w.press([#esc, #esc]);
      // A package without a repository.
      await w.press([Keys.down, Keys.enter, 'p', 'a', 'tools']);
      await w.submitFromTop();
      expect(w.screen, contains('Repository is required'));
      await w.press([#esc, #esc, #esc, 'q', 'y']);
      await w.done;
    });

    test('declining the token offer walks on; public_url exposes', () async {
      final w = await Wizard.start(session(null));
      await w.press([Keys.down, Keys.down, 'https://relay.example/']);
      await w.submitFromTop();
      expect(w.screen, contains('public_url https://relay.example/'));
      await w.press(['n']);
      expect(w.screen, contains('Directory:')); // Cache, the next section
      await w.escape();
      // Reachable without a client token: an error, not a warning, as the
      // relay would refuse to start.
      await w.press(['s']);
      expect(w.screen, contains('Problems'));
      expect(w.screen, contains('makes this relay reachable by others'));
      await w.press([Keys.enter, 'q', 'y']);
      await w.done;
    });

    test('the app: Ctrl-Q, resizing and the end of input', () async {
      final s = session(text)..isNew = false;
      final w = await Wizard.start(s);
      w.term.resize(100, 20);
      await pump();
      expect(w.screen.split('\n'), hasLength(20));
      await w.press([Keys.enter]); // a form is open
      expect(w.view.hasOverlay, isTrue);
      await w.press([Keys.ctrl('q')]); // nothing changed: quits
      await w.done;

      final again = await Wizard.start(session(text)..isNew = false);
      await again.term.closeInput();
      await again.done;
    });
  });

  group('lineDiff', () {
    test('marks changes and folds unchanged runs', () {
      expect(lineDiff('a\n', 'a\n'), ['  (no changes)']);
      expect(lineDiff('', 'x\n'), ['+ x']);
      final diff = lineDiff(
        'a\nb\nc\nd\ne\nf\ng\n',
        'a\nb\nc\nD\ne\nf\ng\n',
        context: 1,
      );
      expect(diff, ['  …', '  c', '- d', '+ D', '  e', '  …']);
    });
  });
}
