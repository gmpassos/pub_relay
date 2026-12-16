import 'dart:io';

import 'package:pub_relay/src/cli/cli.dart';

Future<void> main(List<String> args) async {
  final code = await runCli(args);
  await Future.wait([stdout.flush(), stderr.flush()]);
  exit(code);
}
