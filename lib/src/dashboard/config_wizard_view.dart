/// The configuration wizard: full-screen forms over every configuration key.
///
/// Used on its own by `pub_relay config wizard` ([ConfigWizardApp]) and
/// inside the dashboard's Config tab.
library;

import 'dart:async';

import 'package:omnytui/omnytui.dart';
import 'package:path/path.dart' as p;

import '../config/config_fields.dart';
import '../config/config_files.dart' show generateClientToken;
import '../config/relay_config.dart' show isLoopbackHost;
import '../util/env_file.dart' show envFileName, isValidEnvName;
import 'config_session.dart';
import 'text_diff.dart';

/// The wizard's sections, in menu (and guided) order.
enum WizardSection {
  server('Server'),
  cache('Cache'),
  logging('Logging'),
  clientAuth('Client auth'),
  upstreams('Upstreams'),
  routes('Routes'),
  gitSources('Git sources'),
  security('Security'),
  review('Review & save'),
  quit('Quit');

  final String title;

  const WizardSection(this.title);
}

/// The wizard's screens.
enum _Screen { menu, list, packages }

/// The configuration wizard as a component: it handles keys and renders
/// itself into the area its host gives it, with its own forms and dialogs.
/// [done] turns true when the user saves or quits.
class ConfigWizardView {
  /// The configuration being edited.
  final ConfigSession session;

  /// The colours.
  final TuiTheme theme;

  /// Opens the wizard; for a new file it starts walking the sections at
  /// Server.
  ConfigWizardView(this.session, {this.theme = TuiTheme.monochrome})
    : _guided = session.isNew {
    if (_guided) _openSection(WizardSection.server);
  }

  /// Whether the wizard has finished (saved, or quit).
  bool done = false;

  /// Whether the configuration was saved.
  bool saved = false;

  /// The previous file, kept by the save; `null` when there was none.
  String? backupPath;

  /// Whether forms show the advanced fields too.
  bool _advanced = false;

  /// Whether the wizard walks through the sections in order (a new file):
  /// finishing one section opens the next.
  bool _guided;

  _Screen _screen = _Screen.menu;

  /// The section of the list screen.
  WizardSection _section = WizardSection.server;

  /// The git view (upstreams index) whose packages are listed.
  int _packagesOf = 0;

  final _menu = ListState();
  final _list = ListState();

  Form? _form;
  Confirm? _confirm;
  Pager? _pager;

  /// Runs when [_pager] closes (the save confirmation after the review).
  void Function()? _afterPager;

  String? _message;
  bool _messageIsError = false;

  /// Rows of the list area at the last render, for PgUp/PgDn.
  int _pageSize = 10;

  // ---------------------------------------------------------------- keys

  /// Handles [key].
  Future<void> handleKey(KeyEvent key) async {
    if (_confirm case final confirm?) {
      switch (Confirm.answer(key)) {
        case true:
          _confirm = null;
          await confirm.onYes();
        case false:
          _confirm = null;
          confirm.onNo?.call();
        case null:
          break;
      }
      return;
    }
    if (_pager case final pager?) {
      if (pager.handleKey(key, pageSize: _pageSize)) {
        _pager = null;
        final after = _afterPager;
        _afterPager = null;
        after?.call();
      }
      return;
    }
    if (_form case final form?) {
      if (await form.handleKey(key) && identical(_form, form)) _form = null;
      return;
    }
    _message = null;
    _messageIsError = false;
    switch (_screen) {
      case _Screen.menu:
        await _handleMenuKey(key);
      case _Screen.list:
      case _Screen.packages:
        await _handleListKey(key);
    }
  }

  Future<void> _handleMenuKey(KeyEvent key) async {
    final sections = WizardSection.values;
    if (_menu.handleKey(key, count: sections.length, pageSize: _pageSize)) {
      return;
    }
    if (key.type == KeyType.enter) {
      _openSection(sections[_menu.selected]);
    } else if (key.type == KeyType.escape || _isChar(key, 'q')) {
      _quit();
    } else if (_isChar(key, 'a') || _isChar(key, 'A')) {
      _advanced = !_advanced;
      _setMessage('Advanced fields ${_advanced ? 'shown' : 'hidden'}.');
    } else if (_isChar(key, 's')) {
      _review();
    }
  }

  Future<void> _handleListKey(KeyEvent key) async {
    final items = _items();
    final count = items.length + 1; // + the "Add" row
    if (_list.handleKey(key, count: count, pageSize: _pageSize)) return;
    final onAdd = _list.selected >= items.length;
    if (key.type == KeyType.escape) {
      if (_screen == _Screen.packages) {
        _screen = _Screen.list;
        _section = WizardSection.upstreams;
        _list.selected = _packagesOf;
      } else {
        // Leaving a list for the menu ends the guided walk, as Esc in a
        // section form does.
        _guided = false;
        _screen = _Screen.menu;
      }
    } else if (key.type == KeyType.enter) {
      onAdd ? _add() : _edit(_list.selected);
    } else if (_isChar(key, 'a')) {
      _add();
    } else if (_isChar(key, 'x') && !onAdd) {
      _confirmRemove(_list.selected);
    } else if (_isChar(key, 'p') &&
        _screen == _Screen.list &&
        _section == WizardSection.upstreams &&
        !onAdd &&
        _isGitView(_list.selected)) {
      _packagesOf = _list.selected;
      _screen = _Screen.packages;
      _list
        ..selected = 0
        ..scroll = 0;
    } else if (_isChar(key, 'r') && _section == WizardSection.clientAuth) {
      _openGroupForm(ConfigFields.auth, const ['auth'], 'Client auth');
    } else if (_isChar(key, 'd') && _section == WizardSection.routes) {
      _openGroupForm(ConfigFields.root, const [], 'Default upstream');
    } else if (_isChar(key, 'n') && _screen == _Screen.list) {
      _advanceFrom(_section);
    } else if (_isChar(key, 'A')) {
      _advanced = !_advanced;
      _setMessage('Advanced fields ${_advanced ? 'shown' : 'hidden'}.');
    }
  }

  static bool _isChar(KeyEvent key, String c) =>
      key.type == KeyType.char && key.text == c;

  // ------------------------------------------------------------- sections

  void _openSection(WizardSection section) {
    // A section form opens over the menu, so closing it returns there (in
    // guided mode the previous section may have been a list screen).
    if (section != WizardSection.review && section != WizardSection.quit) {
      _screen = _Screen.menu;
    }
    switch (section) {
      case WizardSection.server:
        _openGroupForm(
          ConfigFields.server,
          const ['server'],
          'Server',
          then: () {
            if (!_offerClientToken()) _advanceFrom(WizardSection.server);
          },
        );
      case WizardSection.cache:
        _openGroupForm(
          ConfigFields.cache,
          const ['cache'],
          'Cache',
          then: () => _advanceFrom(WizardSection.cache),
        );
      case WizardSection.logging:
        _openGroupForm(
          ConfigFields.logging,
          const ['logging'],
          'Logging',
          then: () => _advanceFrom(WizardSection.logging),
        );
      case WizardSection.security:
        _openGroupForm(
          ConfigFields.security,
          const ['security'],
          'Security',
          then: () => _advanceFrom(WizardSection.security),
        );
      case WizardSection.clientAuth:
      case WizardSection.upstreams:
      case WizardSection.routes:
      case WizardSection.gitSources:
        _screen = _Screen.list;
        _section = section;
        _list
          ..selected = 0
          ..scroll = 0;
      case WizardSection.review:
        _review();
      case WizardSection.quit:
        _quit();
    }
  }

  /// In guided mode, opens the section after [section]; otherwise returns
  /// to the menu.
  void _advanceFrom(WizardSection section) {
    final sections = WizardSection.values;
    final next = sections[section.index + 1];
    if (!_guided || next == WizardSection.quit) {
      _screen = _Screen.menu;
      return;
    }
    _menu.selected = next.index;
    if (next == WizardSection.review) {
      _guided = false;
      _screen = _Screen.menu;
    }
    _openSection(next);
  }

  /// Asks to quit from anywhere (Ctrl-Q): closes an open form or dialog,
  /// then quits, asking first when there are unsaved changes.
  void requestQuit() {
    _form = null;
    _pager = null;
    _afterPager = null;
    _confirm = null;
    _quit();
  }

  void _quit() {
    if (!session.hasChanges) {
      done = true;
      return;
    }
    _confirm = Confirm(
      title: 'Quit without saving?',
      hint: 'y = discard the changes · n = keep editing',
      onYes: () async => done = true,
    );
  }

  // ---------------------------------------------------------------- lists

  /// The items of the current list screen.
  List<Object?> _items() => switch (_screen) {
    _Screen.packages => _packageNames(),
    _ => switch (_section) {
      WizardSection.clientAuth => _doc.listAt(const ['auth', 'tokens']),
      WizardSection.upstreams => _doc.listAt(const ['upstreams']),
      WizardSection.routes => _doc.listAt(const ['routes']),
      WizardSection.gitSources => _doc.listAt(const ['git', 'sources']),
      _ => const [],
    },
  };

  /// The YAML path of the current list.
  List<Object> get _listPath => switch (_section) {
    WizardSection.clientAuth => const ['auth', 'tokens'],
    WizardSection.upstreams => const ['upstreams'],
    WizardSection.routes => const ['routes'],
    _ => const ['git', 'sources'],
  };

  List<String> _packageNames() =>
      _doc.mapAt(['upstreams', _packagesOf, 'git', 'packages']).keys.toList();

  bool _isGitView(int index) =>
      _doc.mapAt(['upstreams', index]).containsKey('git');

  /// The text of row [index] of the current list.
  String _rowText(int index) {
    if (_screen == _Screen.packages) {
      final name = _packageNames()[index];
      final spec = _doc.get([
        'upstreams',
        _packagesOf,
        'git',
        'packages',
        name,
      ]);
      final where = spec is Map
          ? '${spec['repository']}${spec['path'] == null ? '' : ' / ${spec['path']}'}'
          : '$spec';
      return '${name.padRight(24)} → $where';
    }
    final item = _items()[index];
    final m = item is Map ? item : const {};
    String secretOf(Object? auth) {
      if (auth is! Map) return '';
      for (final k in const ['token_env', 'token_file', 'token_from']) {
        if (auth[k] != null) return '$k: ${auth[k]}';
      }
      return auth['token'] != null ? 'inline token' : '';
    }

    return switch (_section) {
      WizardSection.clientAuth =>
        '${'${m['name'] ?? '?'}'.padRight(16)} ${secretOf(m)}'
            '${m['admin'] == true ? '  admin' : ''}'
            '${m['upstreams'] is List ? '  only: ${(m['upstreams'] as List).join(', ')}' : ''}',
      WizardSection.upstreams =>
        m['git'] is Map
            ? '${'${m['id'] ?? '?'}'.padRight(16)} git packages from '
                  '"${(m['git'] as Map)['source'] ?? '?'}"  (p: packages)'
            : '${'${m['id'] ?? '?'}'.padRight(16)} ${m['url'] ?? '(onepub login URL)'}'
                  '${_authText(m['auth'], secretOf)}',
      WizardSection.routes =>
        '${'${m['prefix'] ?? '?'}'.padRight(16)} → '
            '${m['upstream'] ?? (m['upstreams'] is List ? (m['upstreams'] as List).join(', ') : '?')}',
      _ =>
        '${'${m['id'] ?? '?'}'.padRight(16)} ${m['url'] ?? '?'}  '
            '${m['repositories'] is List ? (m['repositories'] as List).join(', ') : ''}',
    };
  }

  static String _authText(Object? auth, String Function(Object?) secretOf) {
    if (auth is! Map) return '';
    final mode = auth['mode'] ?? 'token';
    final secret = secretOf(auth);
    return '  ($mode${secret.isEmpty ? '' : ', $secret'})';
  }

  void _add() {
    if (_screen == _Screen.packages) {
      _openPackageForm(null);
      return;
    }
    switch (_section) {
      case WizardSection.clientAuth:
        _openClientTokenForm(null);
      case WizardSection.upstreams:
        _form = Form(
          title: 'Add an upstream',
          hint: 'Space/←→ choose · Enter on Submit',
          fields: [
            FormField.choice('Kind', const [
              'hosted repository',
              'git packages',
            ], key: 'kind'),
          ],
          onSubmit: (fields) async {
            final git = fields.first.value == 'git packages';
            // Opened after this form closes, by the next frame's key loop.
            scheduleMicrotask(
              () => git ? _openGitViewForm(null) : _openUpstreamForm(null),
            );
            return true;
          },
        );
      case WizardSection.routes:
        _openRouteForm(null);
      case WizardSection.gitSources:
        _openItemForm(ConfigFields.gitSource, null, 'Git source');
      default:
        break;
    }
  }

  void _edit(int index) {
    if (_screen == _Screen.packages) {
      _openPackageForm(_packageNames()[index]);
      return;
    }
    switch (_section) {
      case WizardSection.clientAuth:
        _openClientTokenForm(index);
      case WizardSection.upstreams:
        _isGitView(index) ? _openGitViewForm(index) : _openUpstreamForm(index);
      case WizardSection.routes:
        _openRouteForm(index);
      case WizardSection.gitSources:
        _openItemForm(ConfigFields.gitSource, index, 'Git source');
      default:
        break;
    }
  }

  void _confirmRemove(int index) {
    final label = _rowText(index).trim().split(RegExp(r'\s+')).first;
    _confirm = Confirm(
      title: 'Remove $label?',
      hint: 'y = remove · n = keep',
      onYes: () async => _remove(index),
    );
  }

  void _remove(int index) {
    if (_screen == _Screen.packages) {
      final name = _packageNames()[index];
      _doc.remove(['upstreams', _packagesOf, 'git', 'packages', name]);
      _setMessage('Removed package $name.');
      return;
    }
    final item = _doc.mapAt([..._listPath, index]);
    final id = '${item['id'] ?? item['name'] ?? item['prefix']}';
    _doc.remove([..._listPath, index]);
    var note = '';
    if (_section == WizardSection.upstreams) {
      note = _removeUpstreamReferences(id);
    } else if (_section == WizardSection.gitSources) {
      final users = [
        for (final u in _doc.listAt(const ['upstreams']))
          if (u is Map && u['git'] is Map && (u['git'] as Map)['source'] == id)
            '${u['id']}',
      ];
      final scopes = _replaceInTokenScopes(id, null);
      if (scopes.isNotEmpty) {
        note = ' Also removed it from ${scopes.join(', ')}.';
      }
      if (users.isNotEmpty) {
        note += ' Still used by ${users.join(', ')}: change or remove them.';
      }
    }
    _setMessage('Removed $id.$note', isError: note.contains('Still'));
  }

  /// After upstream [id] is removed: drops it from routes (a route left
  /// without upstreams goes), from `default_upstream`, and from client
  /// token scopes. Returns a note for the message.
  String _removeUpstreamReferences(String id) {
    final notes = <String>[];
    final routes = _doc.listAt(const ['routes']);
    for (var i = routes.length - 1; i >= 0; i--) {
      final r = routes[i];
      if (r is! Map) continue;
      if (r['upstream'] == id) {
        _doc.remove(['routes', i]);
        notes.add('route ${r['prefix']}');
      } else if (r['upstreams'] is List &&
          (r['upstreams'] as List).contains(id)) {
        final rest = [...(r['upstreams'] as List)]..remove(id);
        if (rest.isEmpty) {
          _doc.remove(['routes', i]);
          notes.add('route ${r['prefix']}');
        } else {
          _doc.set(['routes', i, 'upstreams'], rest);
        }
      }
    }
    if (_doc.get(const ['default_upstream']) == id) {
      _doc.remove(const ['default_upstream']);
      notes.add('default_upstream');
    }
    notes.addAll(_replaceInTokenScopes(id, null));
    return notes.isEmpty ? '' : ' Also removed it from ${notes.join(', ')}.';
  }

  /// Replaces [from] with [to] (or removes it, with `null`) in every client
  /// token's `upstreams` scope, which names upstreams and git sources.
  /// Returns a note per token changed.
  ///
  /// A scope is kept as a list, even an empty one: dropping the key would
  /// widen the token to every upstream.
  List<String> _replaceInTokenScopes(String from, String? to) {
    final notes = <String>[];
    final tokens = _doc.listAt(const ['auth', 'tokens']);
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i];
      if (t is Map &&
          t['upstreams'] is List &&
          (t['upstreams'] as List).contains(from)) {
        _doc.set(
          ['auth', 'tokens', i, 'upstreams'],
          [
            for (final id in t['upstreams'] as List) id == from ? to : id,
          ].nonNulls.toList(),
        );
        notes.add('the scope of token ${t['name']}');
      }
    }
    return notes;
  }

  /// After an upstream (or, with [gitSource], a git source) is renamed from
  /// [from] to [to]: updates the routes, `default_upstream` and token
  /// scopes (or the git views) that name it.
  void _renameReferences(String from, String to, {bool gitSource = false}) {
    if (from == to) return;
    if (gitSource) {
      final ups = _doc.listAt(const ['upstreams']);
      for (var i = 0; i < ups.length; i++) {
        final u = ups[i];
        if (u is Map &&
            u['git'] is Map &&
            (u['git'] as Map)['source'] == from) {
          _doc.set(['upstreams', i, 'git', 'source'], to);
        }
      }
      _replaceInTokenScopes(from, to);
      return;
    }
    final routes = _doc.listAt(const ['routes']);
    for (var i = 0; i < routes.length; i++) {
      final r = routes[i];
      if (r is! Map) continue;
      if (r['upstream'] == from) _doc.set(['routes', i, 'upstream'], to);
      if (r['upstreams'] is List && (r['upstreams'] as List).contains(from)) {
        _doc.set(
          ['routes', i, 'upstreams'],
          [for (final id in r['upstreams'] as List) id == from ? to : id],
        );
      }
    }
    if (_doc.get(const ['default_upstream']) == from) {
      _doc.set(const ['default_upstream'], to);
    }
    _replaceInTokenScopes(from, to);
  }

  // ----------------------------------------------------------------- forms

  ConfigDocumentView get _doc => ConfigDocumentView(session);

  /// The fields of [group] shown: all with advanced on, else the basic ones
  /// plus any advanced one that is set (a set value is never hidden).
  List<ConfigField> _visible(FieldGroup group, List<Object>? base) => [
    for (final f in group.fields)
      if (!f.advanced ||
          _advanced ||
          (base != null && _doc.get(f.pathUnder(base)) != null))
        f,
  ];

  /// Help for [f]: its help and its default.
  static String _help(ConfigField f) =>
      f.defaultText == null ? f.help : '${f.help} Default: ${f.defaultText}.';

  /// The value choices of a boolean or choice field; the first means
  /// "unset" unless the field is required.
  static List<String> _choicesOf(ConfigField f) {
    final values = f.kind == FieldKind.boolean
        ? const ['true', 'false']
        : f.choices;
    return f.required ? values : ['(default)', ...values];
  }

  /// The key hint of a wizard form with [fields]. It names Space/←→ when a
  /// field is a choice or a toggle: typing does nothing on those, so without
  /// it a choice such as the token source looked impossible to change.
  static String _formHint(List<FormField> fields) => [
    if (fields.any(
      (f) => f.kind == FormFieldKind.choice || f.kind == FormFieldKind.toggle,
    ))
      'Space/←→ choose',
    'Enter on Submit saves',
    'Esc cancels',
  ].join(' · ');

  /// The key of the field naming an item of [group]: a client token's
  /// `name`, else the upstream's or git source's `id`.
  static String _ownerKey(FieldGroup group) =>
      identical(group, ConfigFields.clientToken) ? 'name' : 'id';

  /// The suggested places of the token of [group]'s item named [owner]: an
  /// env var name and a token file in the pub_relay home (else beside the
  /// config file). Offered in the "Var / file" field, and used when a
  /// generated token's field is left blank.
  ///
  /// Client tokens are named after the token's name; upstream and git-source
  /// tokens after their id, with the kind in the file name so a client
  /// token, an upstream and a git source never share a file. The file
  /// is relative to the config's directory when inside it (the loader reads
  /// token files relative to the config), so the config stays portable.
  ({String env, String file}) _secretDefaults(FieldGroup group, String owner) {
    final named = owner.isEmpty ? 'client' : owner;
    final envSlug = named.toUpperCase().replaceAll(RegExp('[^A-Z0-9_]'), '_');
    final fileSlug = named.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
    final configDir = p.dirname(p.absolute(session.path));
    final home = session.home ?? configDir;
    String inHome(String name) {
      final file = p.join(home, 'tokens', name);
      return p.isWithin(configDir, file)
          ? p.relative(file, from: configDir)
          : file;
    }

    if (identical(group, ConfigFields.clientToken)) {
      // `client-`, like `upstream-`/`git-` below: every kind has its own
      // prefix, so a client token named `upstream-x` never shares the file
      // of upstream `x`'s token.
      return (
        env: 'PUB_RELAY_TOKEN_$envSlug',
        file: inHome('client-$fileSlug.token'),
      );
    }
    final kind = identical(group, ConfigFields.gitSource) ? 'git' : 'upstream';
    return (
      env: 'PUB_RELAY_${kind.toUpperCase()}_${envSlug}_TOKEN',
      file: inHome('$kind-$fileSlug.token'),
    );
  }

  /// The value a "Var / file" field of [group] suggests, read live from the
  /// form's [fields] on every render: the env var or the file of
  /// [_secretDefaults] for the source chosen in the field keyed [fromKey]
  /// and the name or id typed so far. None until a name or id is typed, or
  /// for a source that reads no variable or file.
  String? _secretSuggestion(
    FieldGroup group,
    List<FormField> fields,
    String fromKey,
  ) {
    String? valueOf(String key) {
      for (final f in fields) {
        if (f.key == key) return f.value;
      }
      return null;
    }

    final owner = valueOf(_ownerKey(group))?.trim() ?? '';
    if (owner.isEmpty) return null;
    final defaults = _secretDefaults(group, owner);
    return switch (valueOf(fromKey)) {
      'env var' || 'generate → env var' => defaults.env,
      'file' || 'generate → file' => defaults.file,
      _ => null,
    };
  }

  /// The [_secretDefaults] of the item at [target] once [values] (a parsed
  /// form of [group]) are applied: the name or id just entered, else the
  /// stored one.
  ({String env, String file}) _secretDefaultsAt(
    FieldGroup group,
    List<Object> target,
    Map<String, Object?> values,
  ) {
    final ownerKey = _ownerKey(group);
    final owner = values[ownerKey] ?? _doc.get([...target, ownerKey]);
    return _secretDefaults(group, owner?.toString() ?? '');
  }

  /// Secret sources offered for [f]; [generate] adds "generate" (client
  /// tokens), [inline] keeps an existing inline `token:`.
  static List<String> _secretSources(
    ConfigField f, {
    required bool generate,
    required bool inline,
  }) => [
    'none',
    'env var',
    'file',
    if (f.allowStoredToken) ...['onepub login', 'dart pub token'],
    if (generate) ...['generate → env var', 'generate → file'],
    if (inline) 'inline (keep)',
  ];

  /// The form fields for [group] at [base] (`null`: a new item), with
  /// [preset] values (by field key) for a new item.
  List<FormField> _formFields(
    FieldGroup group,
    List<Object>? base, {
    Map<String, String> preset = const {},
    bool generate = false,
  }) {
    final out = <FormField>[];
    for (final f in _visible(group, base)) {
      final current = base == null ? null : _currentValue(group, f, base);
      switch (f.kind) {
        case FieldKind.boolean:
        case FieldKind.choice:
          final value = preset[f.key] ?? (current == null ? null : '$current');
          // A stored value the table does not list (an alias the loader
          // accepts, such as `level: warn`) is offered as is: showing it as
          // "(default)" would silently delete it on submit.
          final choices = [
            ..._choicesOf(f),
            if (value != null && !_choicesOf(f).contains(value)) value,
          ];
          out.add(
            FormField.choice(
              f.label,
              choices,
              value: value ?? choices.first,
              help: _help(f),
              key: f.key,
            ),
          );
        case FieldKind.secret:
          final auth = base == null
              ? const <String, Object?>{}
              : _doc.mapAt(f.pathUnder(base));
          final (source, value) = _secretOf(auth);
          final sources = _secretSources(
            f,
            generate: generate,
            inline: auth['token'] != null,
          );
          out
            ..add(
              FormField.choice(
                f.label,
                sources,
                value: preset['${f.key}#from'] ?? source,
                help: 'Space/←→ picks the source. ${_help(f)}',
                key: '${f.key}#from',
              ),
            )
            ..add(
              FormField.text(
                'Var / file',
                value: preset['${f.key}#value'] ?? value,
                help:
                    'Env var name or token file path. A generated token '
                    'left blank takes the suggestion.',
                key: '${f.key}#value',
                // `out` is the list being built: read live as the user
                // types the name and picks the source.
                suggest: () => _secretSuggestion(group, out, '${f.key}#from'),
              ),
            );
        default:
          out.add(
            FormField.text(
              f.label,
              value: preset[f.key] ?? f.display(current),
              help: _help(f),
              key: f.key,
              // Read live from `out`, so it follows the other fields.
              suggest: () => _suggestionFor(group, f, out),
            ),
          );
      }
    }
    return out;
  }

  // ------------------------------------------------------------ suggestions

  /// The value an empty text field [f] of [group] offers (→ fills it in),
  /// from the form's [fields] as typed so far and the rest of the file; else
  /// the field's built-in default, when that is a plain value. A blank field
  /// still means "unset": a suggestion is only written when accepted.
  String? _suggestionFor(
    FieldGroup group,
    ConfigField f,
    List<FormField> fields,
  ) {
    String valueOf(String key) {
      for (final field in fields) {
        if (field.key == key) return field.value.trim();
      }
      return '';
    }

    final specific = switch ((group.id, f.key)) {
      ('upstream', 'url') => _knownHostedUrl(valueOf('id')),
      ('route', 'prefix') => _suggestRoutePrefix(valueOf('upstream')),
      ('route', 'upstream') => _suggestRouteUpstream(valueOf('prefix')),
      ('root', 'default_upstream') => _suggestDefaultUpstream(),
      ('git-source', 'url') => _knownGitHost(valueOf('id')),
      ('git-source', 'repositories') => switch (_knownGitOwner()) {
        final owner? => '$owner/*',
        null => null,
      },
      // An upstream's cache fields inherit the file's `cache:` policy, not
      // the built-in default: suggest what it would actually get.
      ('upstream', final key) when key.startsWith('cache.') => switch (_doc.get(
        ['cache', key.substring('cache.'.length)],
      )) {
        final Object inherited => '$inherited',
        null => null,
      },
      ('git-source', 'auth.username') => _gitUsernameFor(valueOf('url')),
      ('git-view', 'git.source') => _gitSourceIds().firstOrNull,
      ('git-view', 'git.convention.repository') => switch (_gitOwner(
        valueOf('git.source').isEmpty
            ? _gitSourceIds().firstOrNull
            : valueOf('git.source'),
      )) {
        final owner? => '$owner/{{package}}',
        null => null,
      },
      ('git-package', 'repository') => switch ((
        _gitOwner('${_doc.get(['upstreams', _packagesOf, 'git', 'source'])}'),
        valueOf('name'),
      )) {
        (final owner?, final name) when name.isNotEmpty => '$owner/$name',
        _ => null,
      },
      ('cache', 'directory') => _suggestCacheDirectory(),
      ('security', 'allowed_networks') => [
        '127.0.0.1/32',
        '::1/128',
        ...session.localNetworks,
      ].join(', '),
      _ => null,
    };
    if (specific != null) return specific;
    // A default such as "none (token when a token is set)" describes rather
    // than names a value: only a single word is offered.
    final fallback = f.defaultText;
    return fallback == null || fallback.contains(RegExp(r'\s'))
        ? null
        : fallback;
  }

  /// The URL of a well-known hosted repository named by upstream [id]:
  /// pub.dev for `pub-dev` and its spellings.
  static String? _knownHostedUrl(String id) =>
      const {
        'pub-dev',
        'pubdev',
        'pub_dev',
        'pub.dev',
        'pub',
      }.contains(id.toLowerCase())
      ? 'https://pub.dev'
      : null;

  /// The URL of a well-known git host named in git source [id] (`github`,
  /// `github-acme`, …).
  static String? _knownGitHost(String id) {
    final lower = id.toLowerCase();
    for (final MapEntry(key: name, value: url) in const {
      'github': 'https://github.com',
      'gitlab': 'https://gitlab.com',
      'bitbucket': 'https://bitbucket.org',
      'codeberg': 'https://codeberg.org',
    }.entries) {
      if (lower.contains(name)) return url;
    }
    return null;
  }

  /// The user name a git host expects with a token, where it is not the
  /// `x-access-token` default: GitLab takes `oauth2`, Bitbucket
  /// `x-token-auth`. `null` lets the default be suggested.
  static String? _gitUsernameFor(String url) {
    final lower = url.toLowerCase();
    if (lower.contains('gitlab')) return 'oauth2';
    if (lower.contains('bitbucket')) return 'x-token-auth';
    return null;
  }

  /// The upstream ids of the file; `pub-dev` alone when it lists none (the
  /// built-in upstream).
  List<String> _upstreamIds() {
    if (_doc.get(const ['upstreams']) == null) return const ['pub-dev'];
    return [
      for (final u in _doc.listAt(const ['upstreams']))
        if (u is Map && u['id'] != null) '${u['id']}',
    ];
  }

  /// The git source ids of the file.
  List<String> _gitSourceIds() => [
    for (final s in _doc.listAt(const ['git', 'sources']))
      if (s is Map && s['id'] != null) '${s['id']}',
  ];

  /// The upstream ids the file's routes already serve.
  Set<String> _routedUpstreams() => {
    for (final r in _doc.listAt(const ['routes']))
      if (r is Map)
        for (final key in const ['upstream', 'upstreams'])
          ...switch (r[key]) {
            final List<Object?> ids => ids.map((id) => '$id'),
            final Object id => ['$id'],
            null => const <String>[],
          },
  };

  /// A route prefix: `/<id>/` for the upstream typed in the route form
  /// ([upstream], when it is one id), else for the first upstream no route
  /// serves yet.
  String? _suggestRoutePrefix(String upstream) {
    if (upstream.isNotEmpty && !upstream.contains(',')) return '/$upstream/';
    // The default upstream is already served at `/`.
    final routed = {..._routedUpstreams(), ?_currentDefaultUpstream()};
    final id = _upstreamIds().where((id) => !routed.contains(id)).firstOrNull;
    return id == null ? null : '/$id/';
  }

  /// A route's upstream: the one whose id is the [prefix] (`/onepub/` →
  /// `onepub`).
  String? _suggestRouteUpstream(String prefix) {
    final id = prefix.replaceAll('/', '');
    return id.isNotEmpty && _upstreamIds().contains(id) ? id : null;
  }

  /// The upstream served at `/`: `default_upstream` when set, else the one
  /// the loader picks (pub-dev when listed, else the first).
  String? _currentDefaultUpstream() =>
      _doc.get(const ['default_upstream'])?.toString() ??
      _suggestDefaultUpstream();

  /// The owner of the repositories already in the file: the first of the
  /// git sources' patterns (`acme` for `acme/*`), for a new git source.
  String? _knownGitOwner() {
    for (final id in _gitSourceIds()) {
      if (_gitOwner(id) case final owner?) return owner;
    }
    return null;
  }

  /// The default upstream: `pub-dev` when listed, else the first upstream.
  String? _suggestDefaultUpstream() {
    final ids = _upstreamIds();
    return ids.contains('pub-dev') ? 'pub-dev' : ids.firstOrNull;
  }

  /// The owner in the first repository pattern git source [sourceId]
  /// allows (`acme` for `acme/*`), or `null`.
  String? _gitOwner(String? sourceId) {
    for (final s in _doc.listAt(const ['git', 'sources'])) {
      if (s is! Map || '${s['id']}' != sourceId) continue;
      final repos = s['repositories'];
      final first = switch (repos) {
        final List<Object?> list when list.isNotEmpty => '${list.first}',
        final String one => one,
        _ => null,
      };
      final owner = first?.split('/').first ?? '';
      return owner.isEmpty || owner.contains('*') ? null : owner;
    }
    return null;
  }

  /// The cache directory the relay uses when the file sets none, relative
  /// to the config when inside its directory (as the loader resolves it).
  String _suggestCacheDirectory() {
    final configDir = p.dirname(p.absolute(session.path));
    final dir =
        session.defaultCacheDirectory ?? p.join(configDir, '.pub_relay_cache');
    return p.isWithin(configDir, dir) ? p.relative(dir, from: configDir) : dir;
  }

  /// The current value of [f] at [base]. A route's `upstream` field shows
  /// `upstreams` too; a package given as a bare string is its repository.
  Object? _currentValue(FieldGroup group, ConfigField f, List<Object> base) {
    if (identical(group, ConfigFields.route) && f.key == 'upstream') {
      return _doc.get([...base, 'upstream']) ??
          _doc.get([...base, 'upstreams']);
    }
    if (identical(group, ConfigFields.gitPackage)) {
      final spec = _doc.get(base);
      if (f.key == 'name') return base.last;
      if (spec is String) return f.key == 'repository' ? spec : null;
    }
    return _doc.get(f.pathUnder(base));
  }

  /// The source choice and value text of the secret in [auth].
  static (String, String) _secretOf(Map<String, Object?> auth) {
    if (auth['token_env'] != null) return ('env var', '${auth['token_env']}');
    if (auth['token_file'] != null) return ('file', '${auth['token_file']}');
    if (auth['token_from'] == 'onepub') return ('onepub login', '');
    if (auth['token_from'] == 'dart_pub') return ('dart pub token', '');
    if (auth['token'] != null) return ('inline (keep)', '');
    return ('none', '');
  }

  /// Parses the submitted [fields] of [group]: the values to write by field
  /// key (`null` unsets) and the secret choices (source, text), or the first
  /// error.
  ///
  /// For an existing item ([base]), a field whose text is still what was
  /// shown keeps its stored value as is: `metadata_ttl: 600` stays a number
  /// rather than becoming the string "600".
  ({
    Map<String, Object?> values,
    Map<String, (String, String)> secrets,
    String? error,
  })
  _parseForm(FieldGroup group, List<FormField> fields, {List<Object>? base}) {
    FormField? byKey(String key) {
      for (final f in fields) {
        if (f.key == key) return f;
      }
      return null;
    }

    final values = <String, Object?>{};
    final secrets = <String, (String, String)>{};
    for (final f in group.fields) {
      if (f.kind == FieldKind.secret) {
        final from = byKey('${f.key}#from');
        if (from == null) continue;
        secrets[f.key] = (from.value, byKey('${f.key}#value')!.value.trim());
        continue;
      }
      final field = byKey(f.key);
      if (field == null) continue; // hidden (advanced) and unset
      final text = field.value;
      if (f.kind == FieldKind.boolean || f.kind == FieldKind.choice) {
        // A choice field only offers valid values, plus a stored one the
        // table does not list, which is kept as it is.
        values[f.key] = switch (text) {
          '(default)' => null,
          'true' when f.kind == FieldKind.boolean => true,
          'false' when f.kind == FieldKind.boolean => false,
          _ => text,
        };
        continue;
      }
      if (base != null) {
        final current = _currentValue(group, f, base);
        if (current != null && text == f.display(current)) {
          values[f.key] = current;
          continue;
        }
      }
      final parsed = f.parse(text);
      if (parsed.error != null) {
        return (values: values, secrets: secrets, error: parsed.error);
      }
      values[f.key] = parsed.value;
    }
    return (values: values, secrets: secrets, error: null);
  }

  /// Writes [values] of [group] at [base]: set, or removed when `null`.
  /// A value equal to what is stored is not written, so a submit only
  /// touches the keys that changed (their formatting and quoting stay).
  void _write(
    FieldGroup group,
    List<Object> base,
    Map<String, Object?> values,
  ) {
    for (final MapEntry(:key, :value) in values.entries) {
      final f = group.field(key);
      if (_sameValue(_currentValue(group, f, base), value)) continue;
      if (identical(group, ConfigFields.route) && key == 'upstream') {
        final ids = value as List<Object?>? ?? const [];
        if (ids.length == 1) {
          _doc.set([...base, 'upstream'], ids.single);
          _doc.remove([...base, 'upstreams']);
        } else {
          _doc.set([...base, 'upstreams'], ids);
          _doc.remove([...base, 'upstream']);
        }
        continue;
      }
      final path = f.pathUnder(base);
      value == null ? _doc.remove(path) : _doc.set(path, value);
    }
  }

  /// Whether the stored value [a] and the form's value [b] are the same,
  /// comparing lists by their items. A one-item list equals its single
  /// value, as a route's `upstream` field reads `upstream: x` as `[x]`.
  static bool _sameValue(Object? a, Object? b) {
    List<Object?> listOf(Object? v) => v is List ? v : [v];
    if (a is List || b is List) {
      final x = listOf(a);
      final y = listOf(b);
      if (x.length != y.length) return false;
      for (var i = 0; i < x.length; i++) {
        if (x[i] != y[i]) return false;
      }
      return true;
    }
    return a == b;
  }

  /// Applies the secret choice ([source], [text]) of field [f] at [base].
  /// A blank [text] picks the matching [defaults] entry (see
  /// [_secretDefaults]). Returns an error, or `null`.
  String? _writeSecret(
    ConfigField f,
    List<Object> base,
    String source,
    String text, {
    required ({String env, String file}) defaults,
  }) {
    final at = f.pathUnder(base);
    String? error;
    Object? set;
    String? setKey;
    switch (source) {
      case 'none':
        break;
      case 'inline (keep)':
        return null;
      // An existing variable or file: the user must name it (→ fills in the
      // suggestion). A blank one is refused rather than defaulted, since an
      // invented name would be one nothing sets.
      case 'env var':
        if (text.isEmpty) {
          error = 'enter the variable name (→ fills in the suggestion)';
        } else if (!isValidEnvName(text)) {
          error = '"$text" is not a valid environment variable name';
        }
        (setKey, set) = ('token_env', text);
      case 'file':
        if (text.isEmpty) {
          error = 'enter the token file path (→ fills in the suggestion)';
        }
        (setKey, set) = ('token_file', text);
      case 'onepub login':
        (setKey, set) = ('token_from', 'onepub');
      case 'dart pub token':
        (setKey, set) = ('token_from', 'dart_pub');
      case 'generate → env var':
        final name = text.isEmpty ? defaults.env : text;
        if (!isValidEnvName(name)) {
          error = '"$name" is not a valid environment variable name';
        } else if (session.envFile == null) {
          error = 'no pub_relay home for $envFileName; choose generate → file';
        } else if (session.processEnvironment.containsKey(name)) {
          // A variable of the real environment wins over pub_relay.env, so
          // the generated value would never be used.
          error =
              '\$$name is set in the environment, which wins over '
              '$envFileName; choose another name';
        } else if (session.environment.containsKey(name) &&
            _doc.get([...at, 'token_env']) != name) {
          // Already in pub_relay.env: it may be another token in use. Only
          // the variable this token already reads may be regenerated (a
          // rotation).
          error =
              '\$$name is already set in $envFileName; choose another name '
              '(only this token\'s own variable can be regenerated)';
        } else {
          session.pendingSecrets
            ..removeWhere((s) => s.envVar == name)
            ..add(PendingSecret.env(name, generateClientToken()));
        }
        (setKey, set) = ('token_env', name);
      case 'generate → file':
        final file = text.isEmpty ? defaults.file : text;
        // Written where the loader will read it: relative to the config.
        final resolved = session.resolveTokenFile(file);
        if (session.fileExists(resolved)) {
          error =
              '$resolved already exists (it may hold a token in use); choose '
              'a new file, or delete it first';
        } else {
          session.pendingSecrets
            ..removeWhere((s) => s.file == resolved)
            ..add(PendingSecret.file(resolved, generateClientToken()));
        }
        (setKey, set) = ('token_file', file);
    }
    if (error != null) return error;
    for (final key in const [
      'token',
      'token_env',
      'token_file',
      'token_from',
    ]) {
      if (key != setKey) _doc.remove([...at, key]);
    }
    if (setKey != null) _doc.set([...at, setKey], set);
    return null;
  }

  /// Opens the form of a section ([group] at [base]); [then] runs after it
  /// is submitted.
  void _openGroupForm(
    FieldGroup group,
    List<Object> base,
    String title, {
    void Function()? then,
  }) {
    final fields = _formFields(group, base);
    _form = Form(
      title: '$title${_advanced ? '' : '   (A in the menu: advanced)'}',
      hint: _formHint(fields),
      labelWidth: 17,
      fields: fields,
      onCancel: () {
        if (_guided) _guided = false;
      },
      onSubmit: (fields) async {
        final parsed = _parseForm(group, fields, base: base);
        if (parsed.error != null) {
          _setMessage(parsed.error!, isError: true);
          return false;
        }
        _write(group, base, parsed.values);
        _setMessage('$title updated.');
        if (then != null) scheduleMicrotask(then);
        return true;
      },
    );
  }

  /// Runs [change], which edits the document and may add pending secrets,
  /// as one step: when it returns an error, the document and the pending
  /// secrets are put back as they were, so a submit that fails (and is
  /// retried) leaves nothing behind, such as a half-written new item.
  /// Returns whether it succeeded; the error is shown.
  bool _transaction(String? Function() change) {
    final text = session.document.text;
    final pending = [...session.pendingSecrets];
    final error = change();
    if (error == null) return true;
    session.document.replaceText(text);
    session.pendingSecrets
      ..clear()
      ..addAll(pending);
    _setMessage(error, isError: true);
    return false;
  }

  /// Opens the form of a list item of [group] (`null`: a new one at the
  /// end of the current list).
  ///
  /// With [keepPubDev], adding the first explicit upstream to a file that
  /// lists none also writes the implicit `pub-dev` one, which the new list
  /// would otherwise replace. [after] runs once a submit succeeded.
  void _openItemForm(
    FieldGroup group,
    int? index,
    String title, {
    bool keepPubDev = false,
    void Function(List<FormField> fields)? after,
  }) {
    final base = index == null ? null : [..._listPath, index];
    final oldId = index == null ? null : _doc.get([...base!, 'id']);
    final fields = _formFields(group, base);
    _form = Form(
      title: index == null ? 'New ${title.toLowerCase()}' : title,
      hint: _formHint(fields),
      labelWidth: 17,
      fields: fields,
      onSubmit: (fields) async {
        final parsed = _parseForm(group, fields, base: base);
        if (parsed.error != null) {
          _setMessage(parsed.error!, isError: true);
          return false;
        }
        final ok = _transaction(() {
          // Not when the new upstream is itself pub-dev (a mirror of it).
          if (keepPubDev &&
              base == null &&
              _doc.get(_listPath) is! List &&
              parsed.values['id'] != 'pub-dev') {
            _doc.append(_listPath, {'id': 'pub-dev', 'url': 'https://pub.dev'});
          }
          final target = base ?? [..._listPath, _appendItem(_listPath)];
          _write(group, target, parsed.values);
          for (final MapEntry(key: key, value: (source, text))
              in parsed.secrets.entries) {
            final error = _writeSecret(
              group.field(key),
              target,
              source,
              text,
              defaults: _secretDefaultsAt(group, target, parsed.values),
            );
            if (error != null) return error;
          }
          return null;
        });
        if (!ok) return false;
        final newId = parsed.values['id'];
        if (oldId != null && newId != null && oldId != newId) {
          _renameReferences(
            '$oldId',
            '$newId',
            gitSource: identical(group, ConfigFields.gitSource),
          );
        }
        _setMessage(
          '${index == null ? 'Added' : 'Updated'} ${newId ?? title}.',
        );
        after?.call(fields);
        return true;
      },
    );
  }

  /// Appends an empty map to the list at [path]; returns its index.
  int _appendItem(List<Object> path) {
    final index = _doc.listAt(path).length;
    _doc.append(path, <String, Object?>{});
    return index;
  }

  /// Adding the first explicit upstream (hosted or git) keeps the implicit
  /// pub.dev one, so adding OnePub does not silently drop pub.dev.
  void _openUpstreamForm(int? index) => _openItemForm(
    ConfigFields.upstream,
    index,
    'Hosted upstream',
    keepPubDev: true,
    after: index == null ? _offerRoute : null,
  );

  /// After an upstream is added: offers a `/<id>/` route, when the routes
  /// are listed explicitly (otherwise every upstream gets one implicitly).
  void _offerRoute(List<FormField> fields) {
    final id = fields.firstWhere((f) => f.key == 'id').value.trim();
    if (_doc.get(const ['routes']) is! List || id.isEmpty) return;
    scheduleMicrotask(() {
      _confirm = Confirm(
        title: 'Serve $id at /$id/?',
        hint: 'y = add the route · n = no route',
        onYes: () async {
          _doc.append(const ['routes'], {'prefix': '/$id/', 'upstream': id});
          _setMessage('Added $id and its route /$id/.');
        },
      );
    });
  }

  void _openGitViewForm(int? index) => _openItemForm(
    ConfigFields.gitView,
    index,
    'Git packages upstream',
    keepPubDev: true,
    after: index != null
        ? null
        : (fields) {
            _offerRoute(fields);
            _setMessage(
              'Added. Select it and press p to list its packages, or set a '
              'convention.',
            );
          },
  );

  void _openRouteForm(int? index) =>
      _openItemForm(ConfigFields.route, index, 'Route');

  /// Opens the client token form; [then] runs after a successful submit
  /// (the guided walk continues from there).
  void _openClientTokenForm(
    int? index, {
    bool generate = false,
    void Function()? then,
  }) {
    final group = ConfigFields.clientToken;
    final base = index == null ? null : <Object>['auth', 'tokens', index];
    final fields = _formFields(
      group,
      base,
      generate: true,
      // A new token starts on the usual choice: a generated token kept in
      // pub_relay.env ("none" is never valid for a client token).
      preset: generate || index == null
          ? const {'#from': 'generate → env var'}
          : const {},
    );
    _form = Form(
      title: index == null ? 'New client token' : 'Client token',
      hint: _formHint(fields),
      labelWidth: 17,
      // Esc ends the guided walk, as in every section form.
      onCancel: () => _guided = false,
      fields: fields,
      onSubmit: (fields) async {
        final parsed = _parseForm(group, fields, base: base);
        if (parsed.error != null) {
          _setMessage(parsed.error!, isError: true);
          return false;
        }
        final (source, text) = parsed.secrets['']!;
        if (source == 'none') {
          _setMessage('A client token needs a source.', isError: true);
          return false;
        }
        final name = '${parsed.values['name']}';
        final ok = _transaction(() {
          final target =
              base ??
              <Object>[
                'auth',
                'tokens',
                _appendItem(const ['auth', 'tokens']),
              ];
          _write(group, target, parsed.values);
          return _writeSecret(
            group.field(''),
            target,
            source,
            text,
            defaults: _secretDefaults(group, name),
          );
        });
        if (!ok) return false;
        if (then != null) scheduleMicrotask(then);
        final pending = session.pendingSecrets.lastOrNull;
        _setMessage(
          source.startsWith('generate') && pending != null
              ? 'Token "$name" generated; it is written to ${pending.where} '
                    'when you save. Give it to clients with `pub_relay '
                    'setup-client`.'
              : 'Saved token "$name".',
        );
        return true;
      },
    );
  }

  void _openPackageForm(String? name) {
    final group = ConfigFields.gitPackage;
    final mapPath = <Object>['upstreams', _packagesOf, 'git', 'packages'];
    final base = name == null ? null : [...mapPath, name];
    final fields = _formFields(group, base);
    _form = Form(
      title: name == null ? 'New git package' : 'Git package $name',
      hint: _formHint(fields),
      labelWidth: 17,
      fields: fields,
      onSubmit: (fields) async {
        final parsed = _parseForm(group, fields, base: base);
        if (parsed.error != null) {
          _setMessage(parsed.error!, isError: true);
          return false;
        }
        final values = parsed.values;
        final newName = '${values['name']}';
        // A bare `name: repository` unless anything else is set.
        final extra = {
          for (final MapEntry(:key, :value) in values.entries)
            if (key != 'name' && key != 'repository' && value != null)
              key: value,
        };
        final spec = extra.isEmpty
            ? values['repository']
            : {'repository': values['repository'], ...extra};
        // A new or renamed package must not replace another one.
        if (newName != name && _doc.mapAt(mapPath).containsKey(newName)) {
          _setMessage('Package $newName is already listed.', isError: true);
          return false;
        }
        if (name != null && name != newName) _doc.remove([...mapPath, name]);
        _doc.set([...mapPath, newName], spec);
        _setMessage('${name == null ? 'Added' : 'Updated'} package $newName.');
        return true;
      },
    );
  }

  /// When the relay is reachable by others but has no client token (and is
  /// not deliberately open), asks to add one. Returns whether it asked.
  bool _offerClientToken() {
    final exposure = _exposure();
    if (exposure == null ||
        _doc.listAt(const ['auth', 'tokens']).isNotEmpty ||
        _doc.get(const ['auth', 'required']) == false) {
      return false;
    }
    _confirm = Confirm(
      title: 'Clients will need a token',
      hint:
          '$exposure makes the relay reachable by others. y = generate a '
          'client token · n = later (Client auth)',
      // In guided mode the walk goes on after the token (Cache next).
      onYes: () async => _openClientTokenForm(
        null,
        generate: true,
        then: () => _advanceFrom(WizardSection.server),
      ),
      onNo: () => _advanceFrom(WizardSection.server),
    );
    return true;
  }

  /// What makes the edited relay reachable by others, or `null` when it is
  /// local-only (the loader's rule: a loopback host, no trusted proxy, and
  /// no public URL away from this machine).
  String? _exposure() {
    final host = '${_doc.get(const ['server', 'host']) ?? '127.0.0.1'}';
    if (!isLoopbackHost(host)) return 'host $host';
    if (_doc.get(const ['server', 'trust_proxy_headers']) == true) {
      return 'trust_proxy_headers';
    }
    final url = _doc.get(const ['server', 'public_url']);
    final uri = url == null ? null : Uri.tryParse('$url');
    if (uri != null && uri.host.isNotEmpty && !isLoopbackHost(uri.host)) {
      return 'public_url $url';
    }
    return null;
  }

  // --------------------------------------------------------------- review

  /// Validates, then shows the summary, warnings and changes; saving is
  /// confirmed after.
  void _review() {
    final validation = session.validate();
    if (!validation.isValid) {
      _pager = Pager('Problems: fix them before saving', [
        for (final problem in validation.problems) '  - $problem',
      ]);
      _setMessage(
        '${validation.problems.length} problem(s) to fix.',
        isError: true,
      );
      return;
    }
    final lines = <String>[
      'File: ${session.path}${session.isNew ? ' (new)' : ''}',
      '',
      ...?session.describe?.call(validation.config!),
      if (validation.warnings.isNotEmpty) ...[
        '',
        'Warnings (fix before starting the relay):',
        for (final w in validation.warnings) '  - $w',
      ],
      if (session.pendingInUse.isNotEmpty) ...[
        '',
        'Generated tokens, written on save:',
        for (final s in session.pendingInUse) '  - ${s.where}',
      ],
      '',
      'Changes:',
      ...lineDiff(
        session.isNew ? '' : session.document.originalText,
        session.document.text,
      ),
    ];
    _pager = Pager('Review: Enter to continue to save', lines);
    _afterPager = () {
      _confirm = Confirm(
        title: 'Save ${p.basename(session.path)}?',
        hint:
            'y = save to ${session.path}'
            '${session.isNew ? '' : ' (previous: .bak)'} · n = keep editing',
        onYes: () async {
          try {
            backupPath = await session.save();
            saved = true;
            done = true;
          } on Object catch (e) {
            _setMessage('Save failed: $e', isError: true);
          }
        },
      );
    };
  }

  void _setMessage(String message, {bool isError = false}) {
    _message = message;
    _messageIsError = isError;
  }

  // -------------------------------------------------------------- render

  /// The key hints of the current screen.
  List<(String, String)> get hints => switch (_screen) {
    _Screen.menu => const [
      ('↑↓', 'move'),
      ('Enter', 'open'),
      ('A', 'advanced'),
      ('s', 'review & save'),
      ('q', 'quit'),
    ],
    _ => [
      ('Enter', 'edit'),
      ('a', 'add'),
      ('x', 'remove'),
      if (_screen == _Screen.list && _section == WizardSection.upstreams)
        ('p', 'packages'),
      if (_section == WizardSection.clientAuth) ('r', 'required'),
      if (_section == WizardSection.routes) ('d', 'default'),
      if (_guided && _screen == _Screen.list) ('n', 'next'),
      ('Esc', 'back'),
    ],
  };

  /// The status line: the last message, else where the wizard is.
  ({String text, String? message, bool isError}) get status => (
    text:
        ' ${session.path}${session.isNew
            ? '  (new)'
            : session.hasChanges
            ? '  (modified)'
            : ''}'
        '${_advanced ? '  · advanced' : ''}',
    message: _message,
    isError: _messageIsError,
  );

  /// Renders the wizard's screen into [area]. The host then draws its hint
  /// and status rows, and last [renderOverlays], so dialogs cover them.
  void render(ScreenBuffer buf, Rect area) {
    if (area.isEmpty) return;
    final (header, body) = area.splitTop(1);
    final title = switch (_screen) {
      _Screen.menu => ' Configuration wizard',
      _Screen.list => ' ${_section.title}',
      _Screen.packages =>
        ' Packages of ${_doc.get(['upstreams', _packagesOf, 'id']) ?? '?'}',
    };
    drawBar(buf, header, title, theme.bar.copyWith(bold: true));
    _pageSize = body.height < 1 ? 1 : body.height;
    switch (_screen) {
      case _Screen.menu:
        _renderMenu(buf, body);
      case _Screen.list:
      case _Screen.packages:
        _renderList(buf, body);
    }
  }

  /// Draws the open form, dialog or pager over [full].
  void renderOverlays(ScreenBuffer buf, Rect full) {
    _form?.render(buf, full, theme: theme);
    _confirm?.render(buf, full, theme: theme);
    _pager?.render(buf, full, theme: theme);
  }

  /// Whether a form, dialog or pager is open (it takes every key).
  bool get hasOverlay => _form != null || _confirm != null || _pager != null;

  void _renderMenu(ScreenBuffer buf, Rect body) {
    final sections = WizardSection.values;
    ListView.render(
      buf,
      body,
      _menu,
      count: sections.length,
      paintRow: (i, row, selected) {
        final style = selected ? theme.rowSelected : theme.background;
        drawBar(buf, row, '', style);
        buf.drawText(row.left + 2, row.top, sections[i].title, style);
        buf.drawText(
          row.left + 20,
          row.top,
          _summaryOf(sections[i]),
          style.copyWith(fg: selected ? null : theme.accentDim),
          maxWidth: row.width - 21,
        );
      },
    );
  }

  /// A one-line summary of [section] for the menu.
  String _summaryOf(WizardSection section) {
    String count(List<Object?> list, String what) =>
        '${list.length} $what${list.length == 1 ? '' : 's'}';
    return switch (section) {
      WizardSection.server =>
        '${_doc.get(const ['server', 'host']) ?? '127.0.0.1'}:'
            '${_doc.get(const ['server', 'port']) ?? 8080}'
            '${_exposure() == null ? '  (this machine only)' : '  (reachable by others)'}',
      WizardSection.cache =>
        '${_doc.get(const ['cache', 'directory']) ?? 'default directory'}',
      WizardSection.logging =>
        '${_doc.get(const ['logging', 'level']) ?? 'info'}',
      WizardSection.clientAuth =>
        '${count(_doc.listAt(const ['auth', 'tokens']), 'token')}'
            '${_doc.get(const ['auth', 'required']) == false ? ', not required' : ''}',
      WizardSection.upstreams =>
        _doc.get(const ['upstreams']) == null
            ? 'pub.dev (default)'
            : count(_doc.listAt(const ['upstreams']), 'upstream'),
      WizardSection.routes =>
        _doc.get(const ['routes']) == null
            ? 'automatic (/ and /<id>/)'
            : count(_doc.listAt(const ['routes']), 'route'),
      WizardSection.gitSources => count(
        _doc.listAt(const ['git', 'sources']),
        'git source',
      ),
      WizardSection.security =>
        _doc.listAt(const ['security', 'allowed_networks']).isEmpty
            ? 'any network'
            : 'networks: ${_doc.listAt(const ['security', 'allowed_networks']).join(', ')}',
      WizardSection.review =>
        session.hasChanges ? 'unsaved changes' : 'no changes',
      WizardSection.quit => '',
    };
  }

  void _renderList(ScreenBuffer buf, Rect body) {
    final items = _items();
    String? note;
    if (_screen == _Screen.list) {
      note = switch (_section) {
        WizardSection.upstreams when _doc.get(const ['upstreams']) == null =>
          'No upstreams listed: pub.dev is used. Adding one keeps pub.dev.',
        WizardSection.routes when _doc.get(const ['routes']) == null =>
          'No routes listed: / serves the default upstream, /<id>/ each other.',
        WizardSection.clientAuth =>
          'Required: ${_doc.get(const ['auth', 'required']) ?? 'default (yes when tokens exist or others can reach the relay)'}',
        _ => null,
      };
    }
    var rows = body;
    if (note != null) {
      final (noteRow, rest) = body.splitTop(1);
      buf.drawText(
        noteRow.left + 1,
        noteRow.top,
        note,
        theme.background.copyWith(fg: theme.accentDim),
        maxWidth: noteRow.width - 2,
      );
      rows = rest;
    }
    ListView.render(
      buf,
      rows,
      _list,
      count: items.length + 1,
      paintRow: (i, row, selected) {
        final style = selected ? theme.rowSelected : theme.background;
        final text = i < items.length ? _rowText(i) : '+ Add…';
        drawBar(buf, row, ' $text', style);
      },
    );
  }
}

/// Read and write access to the session's document, by path.
extension type ConfigDocumentView(ConfigSession session) {
  /// See [ConfigDocument.get].
  Object? get(List<Object> path) => session.document.get(path);

  /// See [ConfigDocument.mapAt].
  Map<String, Object?> mapAt(List<Object> path) => session.document.mapAt(path);

  /// See [ConfigDocument.listAt].
  List<Object?> listAt(List<Object> path) => session.document.listAt(path);

  /// See [ConfigDocument.set].
  void set(List<Object> path, Object? value) =>
      session.document.set(path, value);

  /// See [ConfigDocument.remove].
  void remove(List<Object> path) => session.document.remove(path);

  /// See [ConfigDocument.append].
  void append(List<Object> path, Object? value) =>
      session.document.append(path, value);
}

/// `pub_relay config wizard`: the wizard as a full-screen app of its own.
class ConfigWizardApp {
  final TerminalDriver terminal;
  final ConfigWizardView view;

  ConfigWizardApp({
    required this.terminal,
    required ConfigSession session,
    TuiTheme theme = TuiTheme.monochrome,
  }) : view = ConfigWizardView(session, theme: theme);

  /// Whether the configuration was saved.
  bool get saved => view.saved;

  /// The previous file kept by the save, if any.
  String? get backupPath => view.backupPath;

  /// Runs until the wizard is done (saved or quit), then restores the
  /// terminal.
  Future<void> run() async {
    final done = Completer<void>();
    final decoder = KeyDecoder();
    late final StreamSubscription<List<int>> input;
    terminal.enter();
    _render();

    Future<void> dispatch(List<KeyEvent> keys) async {
      input.pause();
      for (final key in keys) {
        try {
          if (key.isCtrl('q')) {
            view.requestQuit();
          } else {
            await view.handleKey(key);
          }
        } on Object catch (e) {
          view._setMessage('Unexpected error: $e', isError: true);
        }
        // Let forms opened by a submit (scheduled as microtasks) appear.
        await Future<void>.delayed(Duration.zero);
        if (view.done) {
          if (!done.isCompleted) done.complete();
          break;
        }
      }
      if (!done.isCompleted) {
        _render();
        input.resume();
      }
    }

    final escape = LoneEscapeTimer(decoder, (keys) {
      if (!done.isCompleted) unawaited(dispatch(keys));
    });
    input = terminal.input.listen(
      (bytes) async {
        escape.cancel();
        await dispatch(decoder.decode(bytes));
        escape.arm();
      },
      onDone: () {
        if (!done.isCompleted) done.complete();
      },
    );
    final resize = terminal.resizeEvents.listen((_) {
      terminal.invalidate();
      if (!done.isCompleted) _render();
    });
    try {
      await done.future;
    } finally {
      escape.cancel();
      await input.cancel();
      await resize.cancel();
      terminal.leave();
    }
  }

  void _render() {
    final size = terminal.size;
    final buf = ScreenBuffer(size.cols, size.rows)
      ..clear(view.theme.background);
    final full = Rect(0, 0, size.cols, size.rows);
    final (above, statusRow) = full.splitBottom(1);
    final (body, hintRow) = above.splitBottom(1);
    view.render(buf, body);
    KeyHints.render(buf, hintRow, view.hints, theme: view.theme);
    final status = view.status;
    StatusLine.render(
      buf,
      statusRow,
      status.text,
      message: status.message,
      isError: status.isError,
      theme: view.theme,
    );
    view.renderOverlays(buf, full);
    terminal.present(buf);
  }
}
