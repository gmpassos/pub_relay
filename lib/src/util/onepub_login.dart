/// Reading the login `onepub login` leaves on this machine.
///
/// `onepub login` writes two things:
///
/// - `~/.onepub/onepub.yaml` (`$ONEPUB_PATH/onepub.yaml` when set): the
///   OnePub server (`onepubUrl`, default `https://onepub.dev`), the
///   organisation (`organisationId`, `organisationName`) and the operator's
///   email. No token.
/// - the token, in pub's token store (`pub-tokens.json`, see
///   `pub_tokens.dart`), for the organisation's hosted URL
///   `<onepubUrl>/api/<organisationId>/`, exactly as `dart pub token add`
///   would.
///
/// So the organisation's hosted URL comes from the first file and its token
/// from the second.
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

/// Environment variable that moves onepub's settings directory.
const String onepubPathEnvVar = 'ONEPUB_PATH';

/// The OnePub server when `onepub.yaml` names none.
const String defaultOnePubUrl = 'https://onepub.dev';

/// The `onepub login` of this machine's user.
class OnePubLogin {
  /// The OnePub server, e.g. `https://onepub.dev`.
  final Uri serverUrl;

  /// The organisation id (part of the hosted URL).
  final String organisationId;

  /// The organisation's name, when recorded.
  final String? organisationName;

  /// The settings file it was read from.
  final String file;

  const OnePubLogin({
    required this.serverUrl,
    required this.organisationId,
    required this.file,
    this.organisationName,
  });

  /// The organisation's hosted repository URL:
  /// `<server>/api/<organisationId>/`.
  Uri get hostedUrl {
    final base = serverUrl.path.endsWith('/')
        ? serverUrl.path
        : '${serverUrl.path}/';
    return serverUrl.replace(path: '${base}api/$organisationId/');
  }
}

/// Why the `onepub login` could not be read; [message] has no secret.
class OnePubLoginException implements Exception {
  final String message;

  const OnePubLoginException(this.message);

  @override
  String toString() => message;
}

/// The path of `onepub.yaml` for [environment]'s user, or `null` without a
/// home directory: `$ONEPUB_PATH/onepub.yaml`, else
/// `$HOME/.onepub/onepub.yaml` (`%USERPROFILE%` when Windows has no `HOME`).
String? onepubSettingsFile({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  String? nonEmpty(String? value) =>
      value == null || value.isEmpty ? null : value;
  final dir =
      nonEmpty(env[onepubPathEnvVar]) ??
      switch (nonEmpty(env['HOME']) ?? nonEmpty(env['USERPROFILE'])) {
        final String home => p.join(home, '.onepub'),
        null => null,
      };
  return dir == null ? null : p.join(dir, 'onepub.yaml');
}

/// Reads the `onepub login` of [environment]'s user.
///
/// Throws [OnePubLoginException] when there is no login (no settings file,
/// or one without an organisation) or the file cannot be read.
OnePubLogin readOnePubLogin({Map<String, String>? environment}) {
  final file = onepubSettingsFile(environment: environment);
  if (file == null) {
    throw const OnePubLoginException(
      'cannot locate the onepub settings (HOME is not set)',
    );
  }
  final Object? yaml;
  try {
    yaml = loadYaml(File(file).readAsStringSync());
  } on PathNotFoundException {
    throw OnePubLoginException('no OnePub login ($file); run `onepub login`');
  } on FileSystemException catch (e) {
    throw OnePubLoginException(
      'cannot read $file (${e.osError?.message ?? e.message})',
    );
  } on YamlException {
    throw OnePubLoginException('$file is not valid YAML');
  }
  final settings = yaml is Map ? yaml : const {};
  // YAML reads an unquoted id of digits (or shaped like a number) as a
  // number, so any scalar is taken as its text.
  final organisationId = switch (settings['organisationId']) {
    final String s => s,
    final num n => '$n',
    _ => '',
  };
  if (organisationId.isEmpty ||
      organisationId == 'OrganisationId_not_set' ||
      !RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(organisationId)) {
    throw OnePubLoginException(
      'no OnePub organisation in $file; run `onepub login`',
    );
  }
  final serverText = settings['onepubUrl'];
  final server = Uri.tryParse(
    serverText is String && serverText.isNotEmpty
        ? serverText
        : defaultOnePubUrl,
  );
  if (server == null ||
      !(server.isScheme('https') || server.isScheme('http')) ||
      server.host.isEmpty) {
    throw OnePubLoginException('$file: invalid onepubUrl "$serverText"');
  }
  final name = settings['organisationName'];
  return OnePubLogin(
    serverUrl: server,
    organisationId: organisationId,
    organisationName: name is String && name.isNotEmpty ? name : null,
    file: file,
  );
}
