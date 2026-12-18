import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pub_relay/src/config/config_files.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('pub_relay_files_');
    addTearDown(() => dir.delete(recursive: true));
  });

  test('a new file has no backup', () {
    final path = p.join(dir.path, 'sub', 'pub_relay.yaml');
    expect(saveConfigFile(path, 'a: 1\n'), isNull);
    expect(File(path).readAsStringSync(), 'a: 1\n');
  });

  test('keeps the old file as .bak, and its permissions', () async {
    final path = p.join(dir.path, 'pub_relay.yaml');
    File(path).writeAsStringSync('old\n');
    await Process.run('chmod', ['600', path]);
    expect(saveConfigFile(path, 'new\n'), '$path.bak');
    expect(File('$path.bak').readAsStringSync(), 'old\n');
    expect(File(path).readAsStringSync(), 'new\n');
    expect(File(path).statSync().modeString(), 'rw-------');
  }, testOn: '!windows');

  test('writes through a symlink and keeps the link', () {
    final real = File(p.join(dir.path, 'dotfiles', 'pub_relay.yaml'))
      ..createSync(recursive: true)
      ..writeAsStringSync('old\n');
    final link = Link(p.join(dir.path, 'pub_relay.yaml'))
      ..createSync(real.path);
    saveConfigFile(link.path, 'new\n');
    expect(FileSystemEntity.isLinkSync(link.path), isTrue);
    expect(real.readAsStringSync(), 'new\n');
    expect(File('${link.path}.bak').readAsStringSync(), 'old\n');
  }, testOn: '!windows');

  test('a token file is private, and never replaces one', () async {
    final path = p.join(dir.path, 'tokens', 'ci.token');
    await writeSecretFile(path, 'secret');
    expect(File(path).readAsStringSync(), 'secret\n');
    if (!Platform.isWindows) {
      expect(File(path).statSync().modeString(), 'rw-------');
    }
    expect(
      () => writeSecretFile(path, 'other'),
      throwsA(isA<FileSystemException>()),
    );
    expect(generateClientToken(), matches(RegExp(r'^[0-9a-f]{64}$')));
  });

  test("this machine's private networks are /24 CIDRs", () async {
    // What the machine has is unknown; each entry must be a private /24.
    final private = RegExp(
      r'^(10\.\d+|172\.(1[6-9]|2\d|3[01])|192\.168)\.\d+\.0/24$',
    );
    final nets = await localNetworkCidrs();
    expect(nets, everyElement(matches(private)));
    expect(nets.toSet(), hasLength(nets.length)); // no duplicates
  });
}
