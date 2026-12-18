/// One configuration file being edited by the wizard: the document, the
/// secrets generated for it, validation and saving.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../config/config_document.dart';
import '../config/config_files.dart';
import '../config/relay_config.dart';
import '../util/env_file.dart';

/// A token generated in the wizard, written only when the configuration is
/// saved: to the env file as [envVar], or to [file].
class PendingSecret {
  /// The variable in `pub_relay.env`, or `null` for a file.
  final String? envVar;

  /// The token file, or `null` for an env variable.
  final String? file;

  /// The token. Never shown.
  final String value;

  const PendingSecret.env(String name, this.value) : envVar = name, file = null;

  const PendingSecret.file(String path, this.value)
    : file = path,
      envVar = null;

  /// Where it goes, for messages (no value).
  String get where => envVar != null ? '\$$envVar in $envFileName' : file!;
}

/// The configuration being edited.
class ConfigSession {
  /// The file the configuration is saved to.
  final String path;

  /// The configuration text, edited in place (replaced by a clean copy once
  /// saved).
  ConfigDocument document;

  /// Whether [path] did not exist (the document started from the starter)
  /// and has not been saved yet.
  bool isNew;

  /// The environment tokens are checked against: the process environment
  /// over the variables of `pub_relay.env`.
  final Map<String, String> environment;

  /// The process environment alone. A variable set there wins over
  /// `pub_relay.env`, so a token generated into the file under that name
  /// would never be used.
  final Map<String, String> processEnvironment;

  /// The pub_relay home (where `pub_relay.env` lives), or `null`.
  final String? home;

  /// The cache directory used when the configuration sets none.
  final String? defaultCacheDirectory;

  /// Renders a loaded configuration as summary lines (the `config check`
  /// summary), or `null` to show none.
  final List<String> Function(RelayConfig config)? describe;

  /// Tokens generated in this session, written on [save].
  final List<PendingSecret> pendingSecrets = [];

  /// This machine's private networks as CIDRs (see `localNetworkCidrs`),
  /// suggested for `security.allowed_networks`. Filled in the background
  /// once the session opens, so it may be empty at first.
  List<String> localNetworks = const [];

  ConfigSession({
    required this.path,
    required this.document,
    required this.isNew,
    required this.environment,
    this.processEnvironment = const {},
    required this.home,
    this.defaultCacheDirectory,
    this.describe,
  });

  /// The env file of [home], or `null` without a home.
  String? get envFile => home == null ? null : envFilePath(home!);

  /// Whether there is anything to save.
  bool get hasChanges => isNew || document.isDirty || _pendingInUse.isNotEmpty;

  /// [file] (a `token_file` value) as an absolute path: relative paths are
  /// relative to the configuration file, as the loader reads them.
  String resolveTokenFile(String file) =>
      p.normalize(p.isAbsolute(file) ? file : p.join(_baseDirectory, file));

  String get _baseDirectory => p.dirname(p.absolute(path));

  /// Whether [path] exists (a generated token must not replace a file).
  bool fileExists(String path) => File(path).existsSync();

  /// The generated tokens the document still references, which [save]
  /// writes: one whose token was removed, or switched to another source, is
  /// dropped.
  List<PendingSecret> get pendingInUse => _pendingInUse;

  List<PendingSecret> get _pendingInUse {
    final envNames = <String>{};
    final files = <String>{};
    void collect(Object? node) {
      if (node is Map) {
        if (node['token_env'] case final String name) envNames.add(name);
        if (node['token_file'] case final String file) {
          files.add(resolveTokenFile(file));
        }
        node.values.forEach(collect);
      } else if (node is List) {
        node.forEach(collect);
      }
    }

    collect(document.get(const []));
    return [
      for (final s in pendingSecrets)
        if (s.envVar != null
            ? envNames.contains(s.envVar)
            : files.contains(s.file))
          s,
    ];
  }

  /// Validates the document. Tokens generated in this session count as
  /// present: they are written on save.
  ConfigValidation validate() {
    final pending = _pendingInUse;
    final validation = document.validate(
      baseDirectory: _baseDirectory,
      environment: {
        ...environment,
        for (final s in pending)
          if (s.envVar != null) s.envVar!: s.value,
      },
      defaultCacheDirectory: defaultCacheDirectory,
    );
    final pendingFiles = {
      for (final s in pending)
        if (s.file != null) s.file!,
    };
    if (pendingFiles.isEmpty) return validation;
    // A token file generated here does not exist until saved: its "cannot
    // read" warning is not a problem.
    return ConfigValidation(
      problems: validation.problems,
      warnings: [
        for (final w in validation.warnings)
          if (!pendingFiles.any(w.contains)) w,
      ],
      config: validation.config,
    );
  }

  /// Writes the generated tokens the document still uses, then the
  /// configuration (keeping the old file as `<path>.bak`). Returns the
  /// backup's path, or `null` when there was no previous file.
  ///
  /// Everything is checked before anything is written: a token file that
  /// already exists (it may hold a token in use) or a missing home for the
  /// env file stops the save with nothing changed.
  Future<String?> save() async {
    final pending = _pendingInUse;
    final env = {
      for (final s in pending)
        if (s.envVar != null) s.envVar!: s.value,
    };
    final envPath = envFile;
    if (env.isNotEmpty && envPath == null) {
      throw StateError('no pub_relay home for $envFileName');
    }
    for (final s in pending) {
      if (s.file != null && File(s.file!).existsSync()) {
        throw StateError(
          '${s.file} already exists; choose another file for the new token, '
          'or delete it first',
        );
      }
    }
    // Each secret leaves the pending list once it is written: if a later
    // write fails, a retry neither refuses its own new token file nor writes
    // it twice. The list is cleared only once the configuration is saved.
    for (final s in pending) {
      if (s.file == null) continue;
      await writeSecretFile(s.file!, s.value);
      pendingSecrets.remove(s);
    }
    if (env.isNotEmpty) {
      await updateEnvFile(envPath!, env);
      pendingSecrets.removeWhere(
        (s) => s.envVar != null && env[s.envVar] == s.value,
      );
    }
    final backup = saveConfigFile(path, document.text);
    pendingSecrets.clear();
    document = ConfigDocument(document.text);
    isNew = false;
    return backup;
  }
}
