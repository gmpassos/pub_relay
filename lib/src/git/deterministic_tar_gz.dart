/// A byte-for-byte reproducible `.tar.gz` writer for package archives.
///
/// The same files always produce the same bytes: entries are sorted by
/// path, every header field that could vary is fixed (owner 0, no user or
/// group names, mtime 0, like pub's own archives), and the gzip header's
/// mtime and OS fields are normalized (zlib writes a platform-specific OS
/// byte). Only file entries are written; pub creates directories when it
/// extracts.
library;

import 'dart:io';
import 'dart:typed_data';

import '../util/tar.dart';

/// One archive member.
class TarFile {
  /// Path inside the archive (`/`-separated, relative).
  final String path;
  final List<int> content;
  final bool executable;

  TarFile(this.path, this.content, {this.executable = false});
}

/// The tar.gz of [files].
Uint8List buildDeterministicTarGz(Iterable<TarFile> files) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  final tar = BytesBuilder(copy: false);
  for (final file in sorted) {
    tar
      ..add(
        tarFileHeader(
          file.path,
          file.content.length,
          executable: file.executable,
        ),
      )
      ..add(file.content)
      ..add(Uint8List(tarPadding(file.content.length)));
  }
  tar.add(tarEnd());
  final gz = Uint8List.fromList(GZipCodec(level: 6).encode(tar.takeBytes()));
  // Header bytes 4-7: mtime; byte 9: OS. Not covered by the CRC.
  gz.setRange(4, 8, const [0, 0, 0, 0]);
  gz[9] = 255; // "unknown"
  return gz;
}
