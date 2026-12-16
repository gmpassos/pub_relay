/// A byte-for-byte reproducible `.tar.gz` writer for package archives.
///
/// The same files always produce the same bytes: entries are sorted by
/// path, every header field that could vary is fixed (owner 0, no user or
/// group names, mtime 0, like pub's own archives), and the gzip header's
/// mtime and OS fields are normalized (zlib writes a platform-specific OS
/// byte). Only file entries are written; pub creates directories when it
/// extracts.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One archive member.
class TarFile {
  /// Path inside the archive (`/`-separated, relative).
  final String path;
  final List<int> content;
  final bool executable;

  TarFile(this.path, this.content, {this.executable = false});
}

const int _block = 512;

/// The tar.gz of [files].
Uint8List buildDeterministicTarGz(Iterable<TarFile> files) {
  final sorted = [...files]..sort((a, b) => a.path.compareTo(b.path));
  final tar = BytesBuilder(copy: false);
  for (final file in sorted) {
    _writeEntry(tar, file);
  }
  tar.add(Uint8List(_block * 2)); // End-of-archive marker.
  final gz = Uint8List.fromList(GZipCodec(level: 6).encode(tar.takeBytes()));
  // Header bytes 4-7: mtime; byte 9: OS. Not covered by the CRC.
  gz.setRange(4, 8, const [0, 0, 0, 0]);
  gz[9] = 255; // "unknown"
  return gz;
}

void _writeEntry(BytesBuilder out, TarFile file) {
  final name = utf8.encode(file.path);
  String? ustarPrefix;
  String ustarName = file.path;
  if (name.length > 100) {
    // ustar splits long paths at a "/" into prefix (≤155) and name (≤100);
    // when no split fits, a PAX extended header carries the path.
    final split = _ustarSplit(file.path);
    if (split != null) {
      (ustarPrefix, ustarName) = split;
    } else {
      final record = _paxRecord('path', file.path);
      out
        ..add(
          _header(
            name: 'PaxHeader',
            size: record.length,
            mode: 420,
            typeFlag: 'x',
          ),
        )
        ..add(record)
        ..add(Uint8List(_padding(record.length)));
      ustarName = 'PaxHeader-path'; // Overridden by the PAX record.
    }
  }
  out
    ..add(
      _header(
        name: ustarName,
        prefix: ustarPrefix,
        size: file.content.length,
        mode: file.executable ? 493 : 420, // 0755 / 0644
        typeFlag: '0',
      ),
    )
    ..add(file.content)
    ..add(Uint8List(_padding(file.content.length)));
}

int _padding(int size) => (_block - size % _block) % _block;

(String, String)? _ustarSplit(String path) {
  for (var i = path.length - 1; i > 0; i--) {
    if (path[i] != '/') continue;
    final prefix = path.substring(0, i);
    final name = path.substring(i + 1);
    if (utf8.encode(prefix).length <= 155 &&
        utf8.encode(name).length <= 100 &&
        name.isNotEmpty) {
      return (prefix, name);
    }
  }
  return null;
}

/// A PAX record `"<len> <key>=<value>\n"`, where `<len>` counts itself.
Uint8List _paxRecord(String key, String value) {
  final body = utf8.encode(' $key=$value\n');
  var length = body.length + 1;
  while ('$length'.length + body.length != length) {
    length = '$length'.length + body.length;
  }
  return Uint8List.fromList([...ascii.encode('$length'), ...body]);
}

Uint8List _header({
  required String name,
  String? prefix,
  required int size,
  required int mode,
  required String typeFlag,
}) {
  final h = Uint8List(_block);
  void put(int offset, int length, List<int> bytes) {
    h.setRange(offset, offset + bytes.length.clamp(0, length), bytes);
  }

  String octal(int value, int width) =>
      value.toRadixString(8).padLeft(width - 1, '0');

  put(0, 100, utf8.encode(name));
  put(100, 8, ascii.encode('${octal(mode, 8)}\x00'));
  put(108, 8, ascii.encode('${octal(0, 8)}\x00')); // uid
  put(116, 8, ascii.encode('${octal(0, 8)}\x00')); // gid
  put(124, 12, ascii.encode('${octal(size, 12)}\x00'));
  put(136, 12, ascii.encode('${octal(0, 12)}\x00')); // mtime
  put(148, 8, ascii.encode('        ')); // checksum placeholder
  put(156, 1, ascii.encode(typeFlag));
  put(257, 6, ascii.encode('ustar\x00'));
  put(263, 2, ascii.encode('00'));
  if (prefix != null) put(345, 155, utf8.encode(prefix));
  final checksum = h.fold<int>(0, (sum, b) => sum + b);
  put(148, 8, ascii.encode('${octal(checksum, 7)}\x00 '));
  return h;
}
