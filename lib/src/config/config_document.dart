/// An editable YAML configuration that keeps its comments and layout.
library;

import 'package:meta/meta.dart' show visibleForTesting;
import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import 'config_loader.dart';
import 'relay_config.dart';

/// A pub_relay configuration being edited, as YAML text.
///
/// Reads values by path and writes them with `yaml_edit`, which changes only
/// the nodes touched: comments, key order and formatting elsewhere survive.
/// A path is a list of map keys and list indexes, e.g.
/// `['upstreams', 1, 'auth', 'mode']`.
class ConfigDocument {
  /// The text this document was created from.
  final String originalText;

  /// [originalText] as first given to the editor (see [_editableText]), to
  /// tell whether an edit changed anything.
  final String _baselineText;

  YamlEditor _editor;

  ConfigDocument(String text)
    : originalText = text,
      _baselineText = _editableText(text),
      _editor = YamlEditor(_editableText(text));

  /// The text the editor starts from: [text] itself, checked to be YAML.
  ///
  /// Throws [YamlException] when [text] is not YAML: such a file cannot be
  /// edited by path, only as text.
  static String _editableText(String text) {
    loadYaml(text);
    return text;
  }

  /// The current text.
  String get text => _editor.toString();

  /// Whether the text differs from [originalText].
  bool get isDirty => text != _baselineText;

  /// The plain value at [path] (maps, lists, strings, numbers, booleans), or
  /// `null` when any part of the path is missing.
  Object? get(List<Object> path) {
    Object? node = loadYaml(text);
    for (final segment in path) {
      if (node is Map && segment is String) {
        node = node[segment];
      } else if (node is List && segment is int) {
        if (segment < 0 || segment >= node.length) return null;
        node = node[segment];
      } else {
        return null;
      }
    }
    return _plain(node);
  }

  /// The map at [path], or an empty map when it is missing or not a map.
  Map<String, Object?> mapAt(List<Object> path) {
    final value = get(path);
    return value is Map<String, Object?> ? value : const {};
  }

  /// The list at [path], or an empty list when it is missing or not a list.
  List<Object?> listAt(List<Object> path) {
    final value = get(path);
    return value is List<Object?> ? value : const [];
  }

  /// Sets [path] to [value], creating missing parent maps.
  void set(List<Object> path, Object? value) {
    if (path.isEmpty) {
      _editor.update(const [], value);
      return;
    }
    // Find the deepest existing parent, then write the rest as one nested
    // map, which yaml_edit lays out as block YAML.
    var depth = path.length - 1;
    while (depth > 0 && get(path.sublist(0, depth)) is! Map) {
      depth--;
    }
    Object? nested = value;
    for (var i = path.length - 1; i > depth; i--) {
      nested = {path[i]: nested};
    }
    final parent = path.sublist(0, depth);
    if (parent.isEmpty && get(const []) is! Map) {
      // An empty or comment-only document: write the first map on its own
      // (yaml_edit lays it out as block YAML) and keep the comments above.
      final header = text.trimRight();
      final fresh = YamlEditor('')..update(const [], {path[depth]: nested});
      _editor = YamlEditor(
        header.isEmpty ? fresh.toString() : '$header\n${fresh.toString()}',
      );
      return;
    }
    final target = [...parent, path[depth]];
    final expected = _withChange(const [], target, value: nested);
    // A key written into an empty flow map (`- {}`, as a new list item
    // starts) would stay in flow style (`- {id: x, url: y}`): rewrite that
    // map as a block instead.
    if (parent.isNotEmpty && _isEmptyFlowMap(parent)) {
      if (_rewriteInPlace(
        parent,
        _withChange(parent, target, value: nested),
        expected,
      )) {
        return;
      }
    }
    _edit(
      target,
      (editor) => editor.update(target, nested),
      (ancestor) => _withChange(ancestor, target, value: nested),
      expected,
    );
  }

  /// Removes the key or list item at [path] (nothing when it is missing).
  /// A map left empty by the removal is removed too, so no `cache: {}`
  /// lingers after its last key goes.
  void remove(List<Object> path) {
    if (path.isEmpty) return;
    final parentPath = path.sublist(0, path.length - 1);
    final parent = get(parentPath);
    final last = path.last;
    final present =
        (parent is Map && parent.containsKey(last)) ||
        (parent is List && last is int && last >= 0 && last < parent.length);
    if (!present) return;
    _edit(
      path,
      (editor) => editor.remove(path),
      (ancestor) => _withChange(ancestor, path, remove: true),
      _withChange(const [], path, remove: true),
    );
    if (parentPath.isNotEmpty && parentPath.last is String) {
      final after = get(parentPath);
      if (after is Map && after.isEmpty) remove(parentPath);
    }
  }

  /// Appends [value] to the list at [path], creating the list if missing.
  ///
  /// In a block list the new item is written in block style right after the
  /// last item, so comments that follow the list (about what comes next)
  /// stay where they are; yaml_edit would put it after them.
  void append(List<Object> path, Object? value) {
    final list = get(path);
    if (list is! List) {
      set(path, [value]);
      return;
    }
    final item = [...path, list.length];
    final expected = _withChange(const [], item, value: value, add: true);
    if (_appendBlockItem(path, value, expected)) return;
    _edit(
      path,
      (editor) => editor.appendToList(path, _block(value)),
      (ancestor) => _withChange(ancestor, item, value: value, add: true),
      expected,
    );
  }

  /// Inserts [value] as a block item after the last item of the block list
  /// at [path], when that list has items. Returns whether it did, the result
  /// read back as [expected].
  bool _appendBlockItem(List<Object> path, Object? value, Object? expected) {
    final YamlNode node;
    try {
      node = _editor.parseAt(path);
    } on Object {
      return false;
    }
    if (node is! YamlList ||
        node.style != CollectionStyle.BLOCK ||
        node.nodes.isEmpty) {
      return false;
    }
    final source = text;
    final eol = _lineEnding(source);
    final dash = node.span.start.column;
    final lines = _renderBlock(value).split('\n');
    final itemText = [
      '${' ' * dash}- ${lines.first}',
      for (final line in lines.skip(1)) '${' ' * (dash + 2)}$line',
    ].join(eol);
    // After the last item's own text, and after comment lines indented
    // inside it (they are the item's, e.g. a commented-out `# auth:`);
    // before a blank line or an outdented comment, which belong to what
    // follows. [at] is the end of that text: before its line's terminator.
    var at = _contentEnd(node.nodes.last);
    var lineEnd = source.indexOf('\n', at);
    if (lineEnd >= 0) {
      at = lineEnd;
      final innerComment = RegExp('^ {${dash + 2},}#');
      while (lineEnd + 1 < source.length) {
        final next = source.indexOf('\n', lineEnd + 1);
        final line = source.substring(
          lineEnd + 1,
          next < 0 ? source.length : next,
        );
        if (!innerComment.hasMatch(line)) break;
        at = next < 0 ? source.length : next;
        if (next < 0) break;
        lineEnd = next;
      }
      // Before a `\r\n` as a whole, never between its two characters.
      if (at > 0 && at < source.length && source[at - 1] == '\r') at--;
    }
    return _replaceText(
      '${source.substring(0, at)}$eol$itemText${source.substring(at)}',
      expected,
    );
  }

  /// The line ending of [source]: `\r\n` when it uses them (a file from
  /// Windows), so inserted lines match the rest; else `\n`.
  static String _lineEnding(String source) =>
      source.contains('\r\n') ? '\r\n' : '\n';

  /// Where [node]'s own text ends: the end of its last scalar. A block
  /// collection's span runs on over the blank lines and comments after it,
  /// which belong to what follows and must stay there.
  static int _contentEnd(YamlNode node) {
    if (node is YamlMap && node.style == CollectionStyle.BLOCK) {
      if (node.nodes.isNotEmpty) return _contentEnd(node.nodes.values.last);
    } else if (node is YamlList && node.style == CollectionStyle.BLOCK) {
      if (node.nodes.isNotEmpty) return _contentEnd(node.nodes.last);
    }
    return node.span.end.offset;
  }

  /// [value] as YAML text in block style (no trailing newline), as written
  /// at the top level of a document.
  static String _renderBlock(Object? value) =>
      (YamlEditor('')..update(const [], _block(value))).toString().trimRight();

  /// [value] wrapped so yaml_edit writes its maps and lists in block style.
  static Object? _block(Object? value) => value is Map || value is List
      ? wrapAsYamlNode(value, collectionStyle: CollectionStyle.BLOCK)
      : value;

  /// Whether the node at [path] is an empty flow-style map (`{}`).
  bool _isEmptyFlowMap(List<Object> path) {
    try {
      final node = _editor.parseAt(path);
      return node is YamlMap &&
          node.style == CollectionStyle.FLOW &&
          node.nodes.isEmpty;
    } on Object {
      return false;
    }
  }

  /// Replaces the node at [path] (a list item or a map value) with [value]
  /// written in block style, in place: the text around it is untouched.
  /// Returns whether it did, the result read back as [expected].
  ///
  /// Used where yaml_edit refuses an edit, misplaces it, or would keep a
  /// flow style; comments inside the replaced node are lost.
  bool _rewriteInPlace(List<Object> path, Object? value, Object? expected) {
    if (path.isEmpty) return false;
    final YamlNode node;
    final YamlNode parent;
    try {
      node = _editor.parseAt(path);
      parent = _editor.parseAt(path.sublist(0, path.length - 1));
    } on Object {
      return false;
    }
    final source = text;
    final eol = _lineEnding(source);
    final rendered = _renderBlock(value);
    final lines = rendered.split('\n');
    final multiline = lines.length > 1 || rendered.endsWith(':');
    final String replacement;
    int start = node.span.start.offset;
    // Not over the comments after it, which are not the node's.
    final end = _contentEnd(node);
    if (path.last is int) {
      // A list item: its first line follows the dash, the rest align with
      // it.
      final column = node.span.start.column;
      replacement = [
        lines.first,
        for (final line in lines.skip(1)) '${' ' * column}$line',
      ].join(eol);
    } else {
      if (parent is! YamlMap) return false;
      final key = parent.nodes.keys
          .whereType<YamlNode>()
          .where((k) => k.value == path.last)
          .firstOrNull;
      if (key == null) return false;
      if (multiline || value is Map || value is List) {
        // A block collection starts on the line after its key.
        final indent = key.span.start.column + 2;
        final colon = source.indexOf(':', key.span.end.offset);
        if (colon < 0 || colon >= start) return false;
        start = colon + 1;
        replacement = [
          for (final line in lines) '$eol${' ' * indent}$line',
        ].join();
      } else {
        replacement = rendered;
      }
    }
    return _replaceText(
      source.substring(0, start) + replacement + source.substring(end),
      expected,
    );
  }

  /// Makes [candidate] the text when it parses to [expected]; returns
  /// whether it did.
  bool _replaceText(String candidate, Object? expected) {
    try {
      // Normalised like the parsed side (map keys as strings).
      if (!_sameValue(_plain(loadYaml(candidate)), _plain(expected))) {
        return false;
      }
      _editor = YamlEditor(candidate);
      return true;
    } on Object {
      return false;
    }
  }

  /// Whether the current text reads as [expected].
  bool _reads(Object? expected) {
    try {
      return _sameValue(_plain(loadYaml(text)), _plain(expected));
    } on Object {
      return false;
    }
  }

  /// Deep equality of plain values; map key order does not matter.
  static bool _sameValue(Object? a, Object? b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !_sameValue(a[key], b[key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_sameValue(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// How many of the next direct edits to refuse, as yaml_edit sometimes
  /// does, so tests can reach the rewrite fallback of [_edit].
  @visibleForTesting
  int debugRefusedEdits = 0;

  /// How many of the next fallback rewrites to refuse (see
  /// [debugRefusedEdits]).
  @visibleForTesting
  int debugRefusedRewrites = 0;

  /// How many of the next direct edits to misplace, as yaml_edit can in a
  /// compiled program, where the assert that would catch it is off: the
  /// edit "succeeds" but writes elsewhere. Lets tests check that every
  /// result is read back.
  @visibleForTesting
  int debugMisplacedEdits = 0;

  /// Applies an edit at [path] with [direct], keeping comments, and checks
  /// that the document then reads as [expected] (the whole document's plain
  /// value after the change).
  ///
  /// yaml_edit refuses some edits it cannot lay out (e.g. adding a key to a
  /// list item's map that ends with a comment). Worse, it can misplace an
  /// edit in the last item of a list followed by comments, writing the key
  /// into another item: it only notices in an assert, which compiled
  /// programs skip. So every result is read back, and a refused or wrong
  /// edit is retried by rewriting the nearest enclosing node as a whole,
  /// first [path]'s parent, then each ancestor up to the root:
  /// - in place, in block style (the text around it untouched);
  /// - else with yaml_edit, asked for block style.
  ///
  /// [rebuilt] applies the change to a copy of the plain value at a given
  /// ancestor path. Comments inside the rewritten node are lost; those
  /// elsewhere survive. The editor is rebuilt from the last good text before
  /// each try, as a refused edit may leave it inconsistent.
  void _edit(
    List<Object> path,
    void Function(YamlEditor editor) direct,
    Object? Function(List<Object> ancestor) rebuilt,
    Object? expected,
  ) {
    final before = text;
    try {
      if (debugRefusedEdits > 0) {
        debugRefusedEdits--;
        throw StateError('edit refused (test)');
      }
      direct(_editor);
      if (debugMisplacedEdits > 0) {
        debugMisplacedEdits--;
        // The change lands, plus a stray key elsewhere.
        _editor = YamlEditor('$text\nmisplaced: true\n');
      }
      if (_reads(expected)) return;
    } on Object {
      // Refused: retried below.
    }
    _editor = YamlEditor(before);
    for (var depth = path.length - 1; depth >= 0; depth--) {
      if (debugRefusedRewrites > 0) {
        debugRefusedRewrites--;
        continue;
      }
      final ancestor = path.sublist(0, depth);
      final value = rebuilt(ancestor);
      if (_rewriteInPlace(ancestor, value, expected)) return;
      try {
        _editor.update(ancestor, _block(value));
        if (_reads(expected)) return;
      } on Object {
        // Refused: an outer node next.
      }
      _editor = YamlEditor(before);
    }
    throw StateError('cannot edit the configuration at ${path.join('.')}');
  }

  /// A copy of the plain value at [ancestor] with [path] (which starts with
  /// [ancestor]) set to [value], removed ([remove]) or inserted into a list
  /// ([add]).
  Object? _withChange(
    List<Object> ancestor,
    List<Object> path, {
    Object? value,
    bool remove = false,
    bool add = false,
  }) => _changed(
    get(ancestor),
    path.sublist(ancestor.length),
    value,
    remove,
    add,
  );

  /// [node] with the change at relative path [rest] applied (see
  /// [_withChange]); [node] is a plain value from [get], copied on the way.
  static Object? _changed(
    Object? node,
    List<Object> rest,
    Object? value,
    bool remove,
    bool add,
  ) {
    if (rest.isEmpty) return value;
    final key = rest.first;
    if (node is Map && key is String) {
      final copy = {...node};
      if (rest.length == 1 && remove) {
        copy.remove(key);
      } else {
        copy[key] = _changed(copy[key], rest.sublist(1), value, remove, add);
      }
      return copy;
    }
    if (node is List && key is int) {
      final copy = [...node];
      if (rest.length == 1 && remove) {
        copy.removeAt(key);
      } else if (rest.length == 1 && add) {
        copy.add(value);
      } else {
        copy[key] = _changed(copy[key], rest.sublist(1), value, remove, add);
      }
      return copy;
    }
    // A missing parent: build it.
    return {'$key': _changed(null, rest.sublist(1), value, remove, add)};
  }

  /// Validates the document with the real loader.
  ///
  /// [ConfigValidation.problems] are errors in the configuration itself
  /// (checked without reading any token). [ConfigValidation.warnings] are
  /// what fails only once tokens are read: a missing token variable or file
  /// may be set up later, so it does not block saving.
  ConfigValidation validate({
    String? baseDirectory,
    Map<String, String>? environment,
    String? defaultCacheDirectory,
  }) {
    final current = text;
    RelayConfig? config;
    try {
      config = parseRelayConfig(
        current,
        baseDirectory: baseDirectory,
        environment: environment,
        defaultCacheDirectory: defaultCacheDirectory,
        resolveSecrets: false,
      );
    } on ConfigException catch (e) {
      return ConfigValidation(problems: e.problems, warnings: const []);
    }
    try {
      config = parseRelayConfig(
        current,
        baseDirectory: baseDirectory,
        environment: environment,
        defaultCacheDirectory: defaultCacheDirectory,
      );
    } on ConfigException catch (e) {
      // Only a token that could not be read is a warning (it may be set up
      // on the machine later). Anything else found only on this pass is an
      // error in the file: e.g. a reachable relay without client tokens,
      // which is checked only when tokens are read.
      final warnings = e.problems.where(_isTokenReadProblem).toList();
      final problems = [
        for (final p in e.problems)
          if (!_isTokenReadProblem(p)) p,
      ];
      return ConfigValidation(
        problems: problems,
        warnings: warnings,
        config: problems.isEmpty ? config : null,
      );
    }
    return ConfigValidation(
      problems: const [],
      warnings: const [],
      config: config,
    );
  }

  /// Whether loader [problem] says a token could not be read on this
  /// machine (a variable not set, a file missing or empty, no stored login)
  /// rather than that the file is wrong. Those are the only problems the
  /// second, token-reading pass of [validate] adds about tokens.
  static bool _isTokenReadProblem(String problem) =>
      problem.contains('.token_env: environment variable') ||
      problem.contains('.token_file: ') ||
      problem.contains('.token_from: ');

  /// [node] as plain Dart values, with string map keys.
  static Object? _plain(Object? node) {
    if (node is YamlMap || node is Map) {
      return <String, Object?>{
        for (final e in (node as Map).entries) '${e.key}': _plain(e.value),
      };
    }
    if (node is YamlList || node is List) {
      return [for (final v in node as List) _plain(v)];
    }
    if (node is YamlScalar) return node.value;
    return node;
  }

  /// Replaces the whole text (e.g. after it was edited by hand).
  void replaceText(String text) => _editor = YamlEditor(_editableText(text));
}

/// The result of [ConfigDocument.validate].
class ConfigValidation {
  /// Errors that make the configuration invalid; saving should be refused.
  final List<String> problems;

  /// Problems that appear only when tokens are read (missing variables or
  /// files); the configuration can be saved and fixed outside it.
  final List<String> warnings;

  /// The configuration as loaded (secrets not read), when [problems] is
  /// empty.
  final RelayConfig? config;

  const ConfigValidation({
    required this.problems,
    required this.warnings,
    this.config,
  });

  /// Whether there are no [problems].
  bool get isValid => problems.isEmpty;
}
