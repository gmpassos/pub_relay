/// Writing configuration files and the secrets they reference, for
/// `pub_relay config init`, `edit` and `wizard`.
library;

import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../util/env_file.dart';

/// Writes [text] to [path]: the current file (if any) is first copied to
/// `<path>.bak`, then the new text is written to a temporary file next to it
/// and renamed over [path], so a reader never sees a partial file.
///
/// Returns the backup's path, or `null` when there was no file to back up.
String? saveConfigFile(String path, String text) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  String? backup;
  if (file.existsSync()) {
    backup = '$path.bak';
    file.copySync(backup);
  }
  final temp = File(
    p.join(
      file.parent.path,
      '.${p.basename(path)}.partial-${DateTime.now().microsecondsSinceEpoch}',
    ),
  );
  try {
    temp.writeAsStringSync(text, flush: true);
    temp.renameSync(path);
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
