/// A small line diff, for the wizard's review of what will be saved.
library;

/// The lines of [before] and [after] as a diff: unchanged lines prefixed
/// with two spaces, removed ones with `- `, added ones with `+ `. Runs of
/// more than [context] unchanged lines between changes are folded to `  …`.
///
/// A longest-common-subsequence diff: quadratic, which is fine for a
/// configuration file (hundreds of lines). With no change, a single line
/// says so.
List<String> lineDiff(String before, String after, {int context = 2}) {
  final a = _lines(before);
  final b = _lines(after);
  // lengths[i][j]: the LCS length of a[i..] and b[j..].
  final lengths = List.generate(
    a.length + 1,
    (_) => List<int>.filled(b.length + 1, 0),
  );
  for (var i = a.length - 1; i >= 0; i--) {
    for (var j = b.length - 1; j >= 0; j--) {
      lengths[i][j] = a[i] == b[j]
          ? lengths[i + 1][j + 1] + 1
          : (lengths[i + 1][j] >= lengths[i][j + 1]
                ? lengths[i + 1][j]
                : lengths[i][j + 1]);
    }
  }
  final all = <(String, String)>[]; // (marker, line)
  var i = 0;
  var j = 0;
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && a[i] == b[j]) {
      all.add((' ', a[i]));
      i++;
      j++;
    } else if (j < b.length &&
        // On a tie the removal comes first, as diffs are read.
        (i == a.length || lengths[i][j + 1] > lengths[i + 1][j])) {
      all.add(('+', b[j]));
      j++;
    } else {
      all.add(('-', a[i]));
      i++;
    }
  }
  if (all.every((l) => l.$1 == ' ')) return const ['  (no changes)'];

  // Keep [context] unchanged lines around each change; fold the rest.
  final keep = List<bool>.filled(all.length, false);
  for (var k = 0; k < all.length; k++) {
    if (all[k].$1 == ' ') continue;
    for (var d = -context; d <= context; d++) {
      if (k + d >= 0 && k + d < all.length) keep[k + d] = true;
    }
  }
  final out = <String>[];
  var folded = false;
  for (var k = 0; k < all.length; k++) {
    if (keep[k]) {
      out.add('${all[k].$1} ${all[k].$2}');
      folded = false;
    } else if (!folded) {
      out.add('  …');
      folded = true;
    }
  }
  return out;
}

List<String> _lines(String text) {
  if (text.isEmpty) return const [];
  final lines = text.split(RegExp(r'\r?\n'));
  if (lines.last.isEmpty) lines.removeLast();
  return lines;
}
