/// Semantic version ordering (semver.org precedence), for sorting the
/// versions of git-backed packages and choosing `latest`. Build metadata
/// does not affect precedence; it only breaks ties so the order is total.
library;

/// Compares two valid semantic versions.
int compareVersions(String a, String b) {
  final (aCore, aPre, aBuild) = _split(a);
  final (bCore, bPre, bBuild) = _split(b);
  for (var i = 0; i < 3; i++) {
    final c = aCore[i].compareTo(bCore[i]);
    if (c != 0) return c;
  }
  final pre = _comparePrerelease(aPre, bPre);
  if (pre != 0) return pre;
  return aBuild.compareTo(bBuild);
}

/// Whether [version] has a prerelease part (`1.0.0-dev.1`).
bool isPrerelease(String version) => _split(version).$2.isNotEmpty;

(List<int>, List<String>, String) _split(String version) {
  final plus = version.indexOf('+');
  final build = plus < 0 ? '' : version.substring(plus + 1);
  final rest = plus < 0 ? version : version.substring(0, plus);
  final dash = rest.indexOf('-');
  final core = (dash < 0 ? rest : rest.substring(0, dash))
      .split('.')
      .map(int.parse)
      .toList();
  final pre = dash < 0 ? <String>[] : rest.substring(dash + 1).split('.');
  return (core, pre, build);
}

int _comparePrerelease(List<String> a, List<String> b) {
  // A version without prerelease ranks above one with it.
  if (a.isEmpty && b.isEmpty) return 0;
  if (a.isEmpty) return 1;
  if (b.isEmpty) return -1;
  for (var i = 0; i < a.length && i < b.length; i++) {
    final ai = int.tryParse(a[i]);
    final bi = int.tryParse(b[i]);
    final int c;
    if (ai != null && bi != null) {
      c = ai.compareTo(bi);
    } else if (ai != null) {
      c = -1; // Numeric identifiers rank below alphanumeric ones.
    } else if (bi != null) {
      c = 1;
    } else {
      c = a[i].compareTo(b[i]);
    }
    if (c != 0) return c;
  }
  return a.length.compareTo(b.length);
}
