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

  static Future<Wizard> start(ConfigSession session) async {
    final term = FakeTerminal(cols: 120, rows: 36);
    final app = ConfigWizardApp(terminal: term, session: session);
    final done = app.run();
    await pump();
    return Wizard._(term, app, done);
  }

  String get screen => frameText(term.lastFrame);

  /// Sends [keys] (strings are typed, lists are raw sequences) one by one.
  Future<void> press(List<Object> keys) async {
    for (final key in keys) {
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

  ConfigSession session(String? text) => ConfigSession(
    path: configPath,
    document: ConfigDocument(text ?? starterConfig()),
    isNew: text == null,
    environment: const {},
    home: dir.path,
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
    // Back to the menu (the token form ended the guided walk's branch).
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
    // Token from: none → env var → file → generate → env var → generate → file
    await w.press([Keys.right, Keys.right, Keys.right, Keys.right]);
    await w.submitFromTop();
    final file = p.join(dir.path, 'tokens', 'alice.token');
    expect(s.document.get(['auth', 'tokens', 0, 'token_file']), file);
    expect(File(file).existsSync(), isFalse); // written on save
    await w.escape();
    await w.press(['s', Keys.enter, 'y']);
    await w.done;
    expect(File(file).readAsStringSync().trim(), hasLength(64));
    if (!Platform.isWindows) {
      expect(File(file).statSync().modeString(), 'rw-------');
    }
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
