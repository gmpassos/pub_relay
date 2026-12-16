/// `dart pub publish` file selection, applied to the files of a git tree.
///
/// Mirrors pub's rules (dart-lang/pub `Package.listFiles` and `ignore.dart`):
/// - in each directory, `.pubignore` is used if present, otherwise
///   `.gitignore`; ignore files apply from the repository root down to the
///   package and below it;
/// - at the package root, pub's basic rules come first in the same rule set:
///   `.*` (dot-files at any depth), `!.htaccess`, `pubspec.lock`,
///   `!pubspec.lock/` and `/pubspec_overrides.yaml`;
/// - within a rule set the last matching rule wins, deeper rule sets win
///   over shallower ones, and nothing below an ignored directory can be
///   re-included.
///
/// One deliberate difference: matching is always case-sensitive. pub
/// ignores case on macOS and Windows; the relay produces the same archive
/// whatever OS it runs on.
library;

/// pub's built-in rules for the package root.
const List<String> pubBasicIgnoreRules = [
  '.*',
  '!.htaccess',
  'pubspec.lock',
  '!pubspec.lock/',
  '/pubspec_overrides.yaml',
];

/// One compiled ignore pattern.
class IgnoreRule {
  final RegExp regex;
  final bool negative;
  final bool directoryOnly;

  IgnoreRule(this.regex, {required this.negative, required this.directoryOnly});
}

/// Compiles the lines of an ignore file. Invalid patterns are skipped.
List<IgnoreRule> parseIgnoreRules(Iterable<String> lines) {
  final rules = <IgnoreRule>[];
  for (var line in lines) {
    if (line.startsWith('#')) continue;
    line = _trimTrailingSpaces(line);
    if (line.isEmpty) continue;
    var negative = false;
    if (line.startsWith('!')) {
      negative = true;
      line = line.substring(1);
    } else if (line.startsWith(r'\!') || line.startsWith(r'\#')) {
      line = line.substring(1);
    }
    var directoryOnly = false;
    if (line.endsWith('/') && !line.endsWith(r'\/')) {
      directoryOnly = true;
      line = line.substring(0, line.length - 1);
    }
    if (line.isEmpty) continue;
    // A slash at the start or in the middle anchors the pattern to the
    // ignore file's directory; otherwise it matches at any depth.
    final anchored = line.contains('/');
    if (line.startsWith('/')) line = line.substring(1);
    final body = _globToRegex(line);
    if (body == null) continue;
    rules.add(
      IgnoreRule(
        RegExp(anchored ? '^$body\$' : '(?:^|/)$body\$'),
        negative: negative,
        directoryOnly: directoryOnly,
      ),
    );
  }
  return rules;
}

String _trimTrailingSpaces(String line) {
  var end = line.length;
  while (end > 0 && line[end - 1] == ' ') {
    if (end >= 2 && line[end - 2] == r'\') break;
    end--;
  }
  return line.substring(0, end).replaceAll(r'\ ', ' ');
}

/// Converts a gitignore glob to a regular expression body, or `null` when
/// it is invalid (e.g. an unterminated bracket).
String? _globToRegex(String glob) {
  final out = StringBuffer();
  var i = 0;
  while (i < glob.length) {
    final c = glob[i];
    if (glob.startsWith('**', i)) {
      final atStart = i == 0 || glob[i - 1] == '/';
      final atEnd = i + 2 == glob.length;
      if (atStart && i + 2 < glob.length && glob[i + 2] == '/') {
        out.write('(?:.*/)?'); // `**/`: zero or more directories.
        i += 3;
        continue;
      }
      if (atStart && atEnd) {
        out.write('.*'); // Trailing `/**` or a lone `**`: everything.
        i += 2;
        continue;
      }
      out.write('[^/]*'); // `**` inside a segment acts as `*`.
      i += 2;
      continue;
    }
    switch (c) {
      case '*':
        out.write('[^/]*');
      case '?':
        out.write('[^/]');
      case '[':
        // A class needs at least one character before its `]`; a `[` at
        // (or next to) the end is an unterminated class: invalid.
        if (i + 2 >= glob.length) return null;
        final close = glob.indexOf(']', i + 2);
        if (close < 0) return null;
        var content = glob.substring(i + 1, close);
        if (content.startsWith('!')) content = '^${content.substring(1)}';
        out.write('[${content.replaceAll(r'\', r'\\')}]');
        i = close;
      case r'\':
        if (i + 1 < glob.length) {
          i++;
          out.write(RegExp.escape(glob[i]));
        }
      default:
        out.write(RegExp.escape(c));
    }
    i++;
  }
  return out.toString();
}

/// The ignore rules of one directory.
class IgnoreRuleSet {
  /// Directory the rules are relative to (repository-relative, `''` for the
  /// root, no trailing slash).
  final String directory;
  final List<IgnoreRule> rules;

  IgnoreRuleSet(this.directory, this.rules);
}

/// Decides which files of a package are published.
class PubFileSelector {
  /// Rule sets, sorted shallow to deep.
  final List<IgnoreRuleSet> _ruleSets;

  PubFileSelector(Iterable<IgnoreRuleSet> ruleSets)
    : _ruleSets = [...ruleSets]
        ..sort((a, b) => _depth(a.directory).compareTo(_depth(b.directory)));

  static int _depth(String dir) => dir.isEmpty ? 0 : dir.split('/').length;

  /// Whether the file at repository-relative [path] is published: neither
  /// it nor any directory above it is ignored.
  bool includes(String path) {
    final segments = path.split('/');
    for (var i = 1; i < segments.length; i++) {
      if (_ignored(segments.take(i).join('/'), isDirectory: true)) {
        return false;
      }
    }
    return !_ignored(path, isDirectory: false);
  }

  bool _ignored(String path, {required bool isDirectory}) {
    var ignored = false;
    for (final set in _ruleSets) {
      final String relative;
      if (set.directory.isEmpty) {
        relative = path;
      } else if (path.startsWith('${set.directory}/')) {
        relative = path.substring(set.directory.length + 1);
      } else {
        continue;
      }
      for (final rule in set.rules) {
        if (rule.directoryOnly && !isDirectory) continue;
        if (rule.regex.hasMatch(relative)) ignored = !rule.negative;
      }
    }
    return ignored;
  }
}
