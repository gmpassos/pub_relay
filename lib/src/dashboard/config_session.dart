/// One configuration file being edited by the wizard: the document, the
/// secrets generated for it, validation and saving.
library;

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

  /// The environment tokens are checked against.
  final Map<String, String> environment;

  /// The pub_relay home (where `pub_relay.env` lives), or `null`.
  final String? home;

  /// The cache directory used when the configuration sets none.
  final String? defaultCacheDirectory;

  /// Renders a loaded configuration as summary lines (the `config check`
  /// summary), or `null` to show none.
  final List<String> Function(RelayConfig config)? describe;

  /// Tokens generated in this session, written on [save].
  final List<PendingSecret> pendingSecrets = [];

  ConfigSession({
    required this.path,
    required this.document,
    required this.isNew,
    required this.environment,
    required this.home,
    this.defaultCacheDirectory,
    this.describe,
  });

  /// The env file of [home], or `null` without a home.
  String? get envFile => home == null ? null : envFilePath(home!);

  /// Whether there is anything to save.
  bool get hasChanges => isNew || document.isDirty || pendingSecrets.isNotEmpty;

  /// Validates the document. Tokens generated in this session count as
  /// present: they are written on save.
  ConfigValidation validate() {
    final validation = document.validate(
      baseDirectory: p.dirname(p.absolute(path)),
      environment: {
        ...environment,
        for (final s in pendingSecrets)
          if (s.envVar != null) s.envVar!: s.value,
      },
      defaultCacheDirectory: defaultCacheDirectory,
    );
    final pendingFiles = {
      for (final s in pendingSecrets)
        if (s.file != null) p.normalize(p.absolute(s.file!)),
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

  /// Writes the generated tokens, then the configuration (keeping the old
  /// file as `<path>.bak`). Returns the backup's path, or `null` when there
  /// was no previous file.
  Future<String?> save() async {
    final env = {
      for (final s in pendingSecrets)
        if (s.envVar != null) s.envVar!: s.value,
    };
    if (env.isNotEmpty) {
      final envPath = envFile;
      if (envPath == null) {
        throw StateError('no pub_relay home for $envFileName');
      }
      await updateEnvFile(envPath, env);
    }
    for (final s in pendingSecrets) {
      if (s.file != null) await writeSecretFile(s.file!, s.value);
    }
    pendingSecrets.clear();
    final backup = saveConfigFile(path, document.text);
    document = ConfigDocument(document.text);
    isNew = false;
    return backup;
  }
}
