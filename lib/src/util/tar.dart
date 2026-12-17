/// Minimal POSIX tar (ustar, with PAX `path` records for long names): the
/// headers shared by the deterministic package archives (`git/`) and the
/// cache bundles of `pub_relay cache export`/`import`, plus a streaming
/// writer and reader for files on disk.
///
/// Only regular files are written; directories are implied by paths. Every
/// field that could vary is fixed (owner 0, mtime 0), so the same files give
/// the same bytes.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The tar block size.
const int tarBlock = 512;

/// Bytes of padding after [size] bytes of content, to the next block.
int tarPadding(int size) => (tarBlock - size % tarBlock) % tarBlock;

/// The two zero blocks that end an archive.
Uint8List tarEnd() => Uint8List(tarBlock * 2);

/// The header block(s) of a regular file at [path] with [size] bytes: a PAX
/// header first when the path does not fit ustar's name/prefix fields.
Uint8List tarFileHeader(String path, int size, {bool executable = false}) {
  final out = BytesBuilder(copy: false);
  final name = utf8.encode(path);
  String? ustarPrefix;
  var ustarName = path;
  if (name.length > 100) {
    // ustar splits long paths at a "/" into prefix (≤155) and name (≤100);
    // when no split fits, a PAX extended header carries the path.
    final split = _ustarSplit(path);
    if (split != null) {
      (ustarPrefix, ustarName) = split;
    } else {
      final record = _paxRecord('path', path);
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
        ..add(Uint8List(tarPadding(record.length)));
      ustarName = 'PaxHeader-path'; // Overridden by the PAX record.
    }
  }
  out.add(
    _header(
      name: ustarName,
      prefix: ustarPrefix,
      size: size,
      mode: executable ? 493 : 420, // 0755 / 0644
      typeFlag: '0',
    ),
  );
  return out.takeBytes();
}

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
  final h = Uint8List(tarBlock);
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

/// Writes a tar archive to a file, one entry at a time, so large entries
/// (cached package archives) are streamed rather than held in memory.
class TarFileWriter {
  final RandomAccessFile _out;

  TarFileWriter._(this._out);

  /// Creates (truncating) the archive at [path].
  static TarFileWriter create(String path) =>
      TarFileWriter._(File(path).openSync(mode: FileMode.write));

  /// Adds [bytes] as the file at [path].
  void addBytes(String path, List<int> bytes) {
    _out
      ..writeFromSync(tarFileHeader(path, bytes.length))
      ..writeFromSync(bytes)
      ..writeFromSync(Uint8List(tarPadding(bytes.length)));
  }

  /// Adds the file [source] as [path], copied in chunks.
  ///
  /// The size is taken from the opened file, not from the path: a relay
  /// that replaces the file meanwhile (by rename, as it writes) leaves this
  /// handle on the old, complete file, so the entry is never cut short.
  /// Throws [PathNotFoundException] when [source] is gone, before writing
  /// anything.
  void addFile(String path, File source) {
    final input = source.openSync();
    final size = input.lengthSync();
    _out.writeFromSync(tarFileHeader(path, size));
    try {
      final buffer = Uint8List(64 * 1024);
      var left = size;
      while (left > 0) {
        final read = input.readIntoSync(
          buffer,
          0,
          left < buffer.length ? left : buffer.length,
        );
        if (read == 0) {
          throw FileSystemException('file shrank while archiving', source.path);
        }
        _out.writeFromSync(buffer, 0, read);
        left -= read;
      }
    } finally {
      input.closeSync();
    }
    _out.writeFromSync(Uint8List(tarPadding(size)));
  }

  /// Ends the archive and closes the file.
  void close() {
    _out
      ..writeFromSync(tarEnd())
      ..closeSync();
  }
}

/// A tar archive that is not one this reader understands.
class TarFormatException implements Exception {
  final String message;

  const TarFormatException(this.message);

  @override
  String toString() => message;
}

/// One regular file of a tar archive read by [readTarFile].
class TarEntry {
  /// Path inside the archive.
  final String path;

  /// Content size in bytes.
  final int size;

  final RandomAccessFile _input;
  final int _offset;

  TarEntry._(this.path, this.size, this._input, this._offset);

  /// The whole content (for small entries).
  Uint8List readAll() {
    _input.setPositionSync(_offset);
    final bytes = _input.readSync(size);
    if (bytes.length != size) {
      throw const TarFormatException('the archive ends inside an entry');
    }
    return bytes;
  }

  /// The content in chunks (for large entries).
  Iterable<Uint8List> chunks({int chunkSize = 64 * 1024}) sync* {
    var position = _offset;
    var left = size;
    while (left > 0) {
      _input.setPositionSync(position);
      final chunk = _input.readSync(left < chunkSize ? left : chunkSize);
      if (chunk.isEmpty) {
        throw const TarFormatException('the archive ends inside an entry');
      }
      yield chunk;
      position += chunk.length;
      left -= chunk.length;
    }
  }
}

/// The regular files of the tar archive at [path], in order. Directory,
/// link and other entries are skipped; PAX `path` records and ustar
/// prefixes are applied. [onEntry] is called for each file; the entry's
/// content can be read only during that call.
void readTarFile(String path, void Function(TarEntry entry) onEntry) {
  final input = File(path).openSync();
  try {
    var position = 0;
    String? paxPath;
    while (true) {
      input.setPositionSync(position);
      final header = input.readSync(tarBlock);
      if (header.length < tarBlock) {
        throw const TarFormatException('the archive is truncated');
      }
      if (header.every((b) => b == 0)) return; // End of archive.
      if (!_checksumOk(header)) {
        throw TarFormatException('bad header checksum at byte $position');
      }
      final size = _octal(header, 124, 12);
      final type = header[156] == 0 ? '0' : String.fromCharCode(header[156]);
      final dataStart = position + tarBlock;
      position = dataStart + size + tarPadding(size);
      switch (type) {
        case 'x':
          input.setPositionSync(dataStart);
          paxPath = _paxPath(input.readSync(size)) ?? paxPath;
        case '0' || '7':
          final name = _string(header, 0, 100);
          final prefix = _string(header, 345, 155);
          final entryPath =
              paxPath ?? (prefix.isEmpty ? name : '$prefix/$name');
          paxPath = null;
          onEntry(TarEntry._(entryPath, size, input, dataStart));
        default:
          paxPath = null; // Not a regular file: skipped.
      }
    }
  } finally {
    input.closeSync();
  }
}

bool _checksumOk(Uint8List header) {
  final stored = _octal(header, 148, 8);
  var sum = 0;
  for (var i = 0; i < tarBlock; i++) {
    sum += (i >= 148 && i < 156) ? 0x20 : header[i];
  }
  return stored == sum;
}

int _octal(Uint8List header, int offset, int length) {
  final text = _string(header, offset, length).trim();
  if (text.isEmpty) return 0;
  final value = int.tryParse(text, radix: 8);
  if (value == null) throw const TarFormatException('bad number in header');
  return value;
}

String _string(Uint8List header, int offset, int length) {
  var end = offset;
  while (end < offset + length && header[end] != 0) {
    end++;
  }
  return utf8.decode(header.sublist(offset, end), allowMalformed: true);
}

/// The `path` value of PAX extended header [data], if any.
String? _paxPath(Uint8List data) {
  var offset = 0;
  while (offset < data.length) {
    final space = data.indexOf(0x20, offset);
    if (space < 0) return null;
    final length = int.tryParse(ascii.decode(data.sublist(offset, space)));
    if (length == null || length <= 0 || offset + length > data.length) {
      return null;
    }
    final record = utf8.decode(
      data.sublist(space + 1, offset + length - 1),
      allowMalformed: true,
    );
    final equals = record.indexOf('=');
    if (equals > 0 && record.substring(0, equals) == 'path') {
      return record.substring(equals + 1);
    }
    offset += length;
  }
  return null;
}
