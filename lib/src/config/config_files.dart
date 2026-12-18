/// Writing configuration files and the secrets they reference, for
/// `pub_relay config init`, `edit` and `wizard`.
library;

import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../util/env_file.dart';

/// Writes [text] to [path]: the current file (if any) is first copied to
/// `<path>.bak`, then the new text is written to a temporary file next to it
/// and renamed over the file, so a reader never sees a partial file.
///
/// A symlink at [path] is followed: its target is updated and the link
/// stays (a config kept in a dotfiles repository). The new file gets the old
/// one's permissions, so a private file (it may hold inline tokens) stays
/// private.
///
/// Returns the backup's path, or `null` when there was no file to back up.
String? saveConfigFile(String path, String text) {
  final link = File(path);
  final target = link.existsSync()
      ? File(link.resolveSymbolicLinksSync())
      : link;
  target.parent.createSync(recursive: true);
  String? backup;
  int? mode;
  if (target.existsSync()) {
    backup = '$path.bak';
    target.copySync(backup);
    mode = target.statSync().mode & 0x1ff; // rwxrwxrwx
  }
  final temp = File(
    p.join(
      target.parent.path,
      '.${p.basename(target.path)}.partial-'
      '${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  try {
    temp.writeAsStringSync('');
    if (mode != null && !Platform.isWindows) {
      // Restricted before the text is written, as the old file was.
      Process.runSync('chmod', [mode.toRadixString(8), temp.path]);
    }
    temp.writeAsStringSync(text, flush: true);
    temp.renameSync(target.path);
  } finally {
    if (temp.existsSync()) temp.deleteSync();
  }
  return backup;
}

/// A new random client token: 32 bytes from a secure source, as 64
/// lowercase hex digits (comfortably above the 16-character minimum).
String generateClientToken() {
  final random = Random.secure();
  return [
    for (var i = 0; i < 32; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

/// This machine's private IPv4 networks (10/8, 172.16/12, 192.168/16) as
/// `/24` CIDRs, one per address, for the wizard to suggest as
/// `security.allowed_networks`. Dart exposes no netmask, and /24 is the
/// common office and home subnet; the user can widen it. Empty when the
/// interfaces cannot be listed.
Future<List<String>> localNetworkCidrs() async {
  try {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return {
      for (final interface in interfaces)
        for (final address in interface.addresses)
          if (_isPrivateIPv4(address.rawAddress))
            '${address.rawAddress.take(3).join('.')}.0/24',
    }.toList();
  } on Object {
    return const [];
  }
}

/// Whether [raw] (4 bytes) is in a private IPv4 range (RFC 1918).
bool _isPrivateIPv4(List<int> raw) =>
    raw.length == 4 &&
    (raw[0] == 10 ||
        (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) ||
        (raw[0] == 192 && raw[1] == 168));

/// Writes [secret] to [path] readable by its owner only: the file is created
/// empty, restricted ([restrictToOwner]), and only then written, so the
/// secret is never readable by others, even briefly. Refuses to overwrite an
/// existing file, which may hold a token in use.
Future<void> writeSecretFile(String path, String secret) async {
  final file = File(path);
  if (file.existsSync()) {
    throw FileSystemException('already exists; not overwritten', path);
  }
  await file.parent.create(recursive: true);
  await file.writeAsString('');
  await restrictToOwner(path);
  await file.writeAsString('$secret\n', flush: true);
}
