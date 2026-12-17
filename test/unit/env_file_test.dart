import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/src/util/env_file.dart';
import 'package:test/test.dart';

void main() {
  group('parseEnvFile', () {
    test('reads assignments, skipping blanks and comments', () {
      final malformed = <int>[];
      final values = parseEnvFile(
        [
          '# a comment',
          '',
          'PLAIN=value',
          'export EXPORTED=yes',
          '  SPACED  =  padded value  ',
          'DOUBLE="  kept spaces  "',
          "SINGLE='single'",
          'WITH_EQUALS=a=b=c',
          r'LITERAL=$HOME#not-a-comment\n',
          'EMPTY=',
          'MISMATCHED="half',
          'no equals sign',
          '1BAD=name',
          '=nothing',
          'PLAIN=later wins',
        ].join('\r\n'),
        onMalformed: malformed.add,
      );
      expect(values, {
        'PLAIN': 'later wins',
        'EXPORTED': 'yes',
        'SPACED': 'padded value',
        'DOUBLE': '  kept spaces  ',
        'SINGLE': 'single',
        'WITH_EQUALS': 'a=b=c',
        'LITERAL': r'$HOME#not-a-comment\n',
        'EMPTY': '',
        'MISMATCHED': '"half',
      });
      expect(malformed, [12, 13, 14]);
    });
  });

  test('isValidEnvName', () {
    expect(isValidEnvName('ONEPUB_TOKEN'), isTrue);
    expect(isValidEnvName('_x1'), isTrue);
    expect(isValidEnvName('1X'), isFalse);
    expect(isValidEnvName('A-B'), isFalse);
    expect(isValidEnvName('A=B'), isFalse);
    expect(isValidEnvName(''), isFalse);
  });

  group('readEnvFile and updateEnvFile', () {
    late Directory dir;
    late String path;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('pub_relay_env_');
      path = p.join(dir.path, 'nested', envFileName);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('a missing file reads as null', () {
      expect(readEnvFile(path), isNull);
    });

    test('creates the file, private to its owner', () async {
      await updateEnvFile(path, {'TOKEN': 'abc'});
      final read = readEnvFile(path)!;
      expect(read.values, {'TOKEN': 'abc'});
      expect(read.names, ['TOKEN']);
      expect(read.path, path);
      if (!Platform.isWindows) {
        expect(File(path).statSync().mode & 0x1ff, 0x180);
      }
      // No temporary file is left behind.
      expect(
        Directory(p.dirname(path)).listSync().map((e) => p.basename(e.path)),
        [envFileName],
      );
    });

    test('replaces in place and keeps every other line', () async {
      File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '# header\nA=1\nexport B=2\n\n# keep me\nbad line\nC=3\n',
        );
      await updateEnvFile(path, {'B': 'two', 'D': '4'});
      expect(
        File(path).readAsStringSync(),
        '# header\nA=1\nB=two\n\n# keep me\nbad line\nC=3\nD=4\n',
      );
      expect(readEnvFile(path)!.malformedLines, [6]);
    });

    test('restrictToOwner reports a file it cannot restrict', () async {
      await expectLater(
        restrictToOwner(p.join(dir.path, 'missing')),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('replaces every assignment of a name, not only the first', () async {
      File(path)
        ..createSync(recursive: true)
        ..writeAsStringSync('TOKEN=old1\nOTHER=x\nexport TOKEN=old2\n');
      await updateEnvFile(path, {'TOKEN': 'new'});
      expect(File(path).readAsStringSync(), 'TOKEN=new\nOTHER=x\n');
      expect(readEnvFile(path)!.values['TOKEN'], 'new');
    });

    test('Windows: no access is inherited from the directory', () async {
      await updateEnvFile(path, {'TOKEN': 'abc'});
      final acl = '${(await Process.run('icacls', [path])).stdout}';
      // Under %ProgramData% every local user would inherit read access.
      expect(acl, isNot(contains(r'BUILTIN\Users')));
      expect(acl, isNot(contains('(I)')), reason: 'inherited entries');
      expect(acl, contains('NT AUTHORITY\\SYSTEM'));
    }, testOn: 'windows');

    test('quotes values that would not read back unchanged', () async {
      const tricky = {
        'EMPTY': '',
        'PADDED': ' padded ',
        'QUOTED': '"already quoted"',
        'SINGLE': "'single'",
        'HASH': 'a#b',
      };
      await updateEnvFile(path, tricky);
      expect(readEnvFile(path)!.values, tricky);
    });

    test('rejects invalid names and line breaks', () async {
      await expectLater(
        updateEnvFile(path, {'BAD-NAME': 'x'}),
        throwsArgumentError,
      );
      await expectLater(
        updateEnvFile(path, {'A': 'x\ny'}),
        throwsArgumentError,
      );
      expect(File(path).existsSync(), isFalse);
    });
  });
}
