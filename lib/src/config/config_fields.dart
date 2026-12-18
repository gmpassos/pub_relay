/// A declarative table of every configuration key, for the configuration
/// editor (`pub_relay config wizard` and the dashboard's Config tab).
///
/// Each [FieldGroup] is one YAML map (a section, or one item of a list); its
/// [ConfigField]s say how to show, check and write each key. A test checks
/// that the table covers exactly the keys the loader accepts
/// ([ConfigKeys]).
library;

import 'units.dart';

/// How a field is edited and written.
enum FieldKind {
  /// A string.
  text,

  /// A whole number.
  integer,

  /// `true` / `false`.
  boolean,

  /// A duration (`10m`, `30s`, `1d`).
  duration,

  /// A byte size (`64KB`, `512MiB`).
  size,

  /// One of [ConfigField.choices].
  choice,

  /// A list of strings, entered comma-separated.
  list,

  /// Where a token comes from: one of the keys `token_env`, `token_file`,
  /// `token_from` (hosted upstreams) or `token`, under the field's key.
  secret,
}

/// One configuration key.
class ConfigField {
  /// The key, dotted from the group's map (`port`, `auth.mode`).
  final String key;

  /// The label in forms.
  final String label;

  /// How it is edited and written.
  final FieldKind kind;

  /// One line of help, shown while the field has focus.
  final String help;

  /// The value used when the key is not set, as shown to the user (`null`
  /// when there is none, e.g. a required key).
  final String? defaultText;

  /// Whether the field is shown only with "advanced" on.
  final bool advanced;

  /// Whether a value is required.
  final bool required;

  /// The values of a [FieldKind.choice] field.
  final List<String> choices;

  /// For a [FieldKind.secret] field: whether `token_from` (pub's token
  /// store) is offered. Only hosted upstreams can use it.
  final bool allowStoredToken;

  /// Other keys of the group this field writes (e.g. a route's `upstream`
  /// field also writes `upstreams`), for the coverage test.
  final List<String> aliases;

  const ConfigField(
    this.key,
    this.label,
    this.kind, {
    required this.help,
    this.defaultText,
    this.advanced = false,
    this.required = false,
    this.choices = const [],
    this.allowStoredToken = false,
    this.aliases = const [],
  });

  /// The path of this field under [base] (the group's map). A secret field
  /// with an empty [key] lives in the group's map itself.
  List<Object> pathUnder(List<Object> base) =>
      key.isEmpty ? base : [...base, ...key.split('.')];

  /// The dotted keys this field writes, relative to the group's map.
  Set<String> get covers {
    final prefix = key.isEmpty ? '' : '$key.';
    return {
      if (kind == FieldKind.secret) ...[
        '${prefix}token',
        '${prefix}token_env',
        '${prefix}token_file',
        if (allowStoredToken) '${prefix}token_from',
      ] else
        key,
      ...aliases,
    };
  }

  /// [value] (a plain YAML value, or `null` when unset) as form text.
  String display(Object? value) => switch (value) {
    null => '',
    final List<Object?> list => list.join(', '),
    _ => '$value',
  };

  /// Parses form [text] into the value to write: `null` means "unset" (the
  /// key is removed, so the default applies). Returns an error message
  /// instead when [text] is not valid for this field.
  ({Object? value, String? error}) parse(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      return (value: null, error: required ? '$label is required' : null);
    }
    switch (kind) {
      case FieldKind.integer:
        final n = int.tryParse(trimmed);
        return n == null
            ? (value: null, error: '$label: "$trimmed" is not a whole number')
            : (value: n, error: null);
      case FieldKind.boolean:
        return switch (trimmed.toLowerCase()) {
          'true' || 'yes' || 'on' => (value: true, error: null),
          'false' || 'no' || 'off' => (value: false, error: null),
          _ => (value: null, error: '$label: use true or false'),
        };
      case FieldKind.duration:
        return parseDuration(trimmed) == null
            ? (
                value: null,
                error:
                    '$label: "$trimmed" is not a duration (e.g. 30s, 10m, 1d)',
              )
            : (value: trimmed, error: null);
      case FieldKind.size:
        return parseByteSize(trimmed) == null
            ? (
                value: null,
                error: '$label: "$trimmed" is not a size (e.g. 64KB, 512MiB)',
              )
            : (value: trimmed, error: null);
      case FieldKind.choice:
        return choices.contains(trimmed)
            ? (value: trimmed, error: null)
            : (value: null, error: '$label: use one of ${choices.join(', ')}');
      case FieldKind.list:
        final items = [
          for (final part in trimmed.split(','))
            if (part.trim().isNotEmpty) part.trim(),
        ];
        return (value: items.isEmpty ? null : items, error: null);
      case FieldKind.text:
      case FieldKind.secret:
        return (value: trimmed, error: null);
    }
  }
}

/// A YAML map edited as one form: a section, or one item of a list.
class FieldGroup {
  /// A short identifier.
  final String id;

  /// The form title.
  final String title;

  /// The fields, in form order.
  final List<ConfigField> fields;

  const FieldGroup(this.id, this.title, this.fields);

  /// The field with [key].
  ConfigField field(String key) => fields.firstWhere((f) => f.key == key);
}

/// The cache-policy fields, under [prefix] (`''` for `cache:`, `cache.` for
/// an upstream's own policy). Advanced unless [basic].
List<ConfigField> _cachePolicyFields(String prefix, {bool basic = false}) => [
  ConfigField(
    '${prefix}metadata_ttl',
    'Listing TTL',
    FieldKind.duration,
    help: 'How long a package listing is served from cache before refresh.',
    defaultText: '10m',
    advanced: !basic,
  ),
  ConfigField(
    '${prefix}negative_ttl',
    'Not-found TTL',
    FieldKind.duration,
    help: 'How long a "package not found" answer is cached.',
    defaultText: '1m',
    advanced: true,
  ),
  ConfigField(
    '${prefix}stale_if_error',
    'Stale if error',
    FieldKind.duration,
    help: 'Serve an expired listing this long while the upstream fails.',
    defaultText: '0s',
    advanced: true,
  ),
  ConfigField(
    '${prefix}verify_on_read',
    'Verify on read',
    FieldKind.boolean,
    help: 'Check each cached archive\'s SHA-256 before serving it.',
    defaultText: 'true',
    advanced: true,
  ),
  ConfigField(
    '${prefix}max_archive_size',
    'Max archive size',
    FieldKind.size,
    help: 'Largest package archive accepted from the upstream.',
    defaultText: '512MiB',
    advanced: true,
  ),
  ConfigField(
    '${prefix}max_metadata_size',
    'Max listing size',
    FieldKind.size,
    help: 'Largest package listing accepted from the upstream.',
    defaultText: '64MiB',
    advanced: true,
  ),
];

/// The tables of the configuration editor.
abstract final class ConfigFields {
  /// `server:`.
  static const server = FieldGroup('server', 'Server', [
    ConfigField(
      'host',
      'Host',
      FieldKind.text,
      help:
          '127.0.0.1 = this machine only. 0.0.0.0 = every address (then '
          'clients need a token).',
      defaultText: '127.0.0.1',
    ),
    ConfigField(
      'port',
      'Port',
      FieldKind.integer,
      help: 'TCP port to listen on.',
      defaultText: '8080',
    ),
    ConfigField(
      'public_url',
      'Public URL',
      FieldKind.text,
      help:
          'The URL clients use (e.g. behind a reverse proxy). Default: each '
          'request\'s Host header.',
    ),
    ConfigField(
      'trust_proxy_headers',
      'Trust proxy',
      FieldKind.boolean,
      help: 'Trust X-Forwarded-* headers from a reverse proxy in front.',
      defaultText: 'false',
    ),
    ConfigField(
      'max_request_body',
      'Max request',
      FieldKind.size,
      help: 'Largest request body accepted.',
      defaultText: '64KiB',
      advanced: true,
    ),
    ConfigField(
      'max_url_length',
      'Max URL length',
      FieldKind.integer,
      help: 'Longest request URL accepted (at least 256).',
      defaultText: '4096',
      advanced: true,
    ),
  ]);

  /// `cache:`.
  static final cache = FieldGroup('cache', 'Cache', [
    const ConfigField(
      'directory',
      'Directory',
      FieldKind.text,
      help:
          'Where archives and listings are stored. Default: <home>/cache for '
          'the default config, else .pub_relay_cache next to the file.',
    ),
    ..._cachePolicyFields('', basic: true),
  ]);

  /// `logging:`.
  static const logging = FieldGroup('logging', 'Logging', [
    ConfigField(
      'level',
      'Level',
      FieldKind.choice,
      help: 'How much the relay logs.',
      defaultText: 'info',
      choices: ['all', 'debug', 'info', 'warning', 'error', 'off'],
    ),
  ]);

  /// `security:`.
  static const security = FieldGroup('security', 'Security', [
    ConfigField(
      'allowed_networks',
      'Networks',
      FieldKind.list,
      help: 'Only clients from these CIDRs (e.g. 10.0.0.0/8, ::1/128).',
    ),
    ConfigField(
      'stats_require_admin',
      'Stats: admin',
      FieldKind.boolean,
      help: '/-/stats and /-/metrics need a token with admin: true.',
      defaultText: 'false',
    ),
    ConfigField(
      'allow_inline_secrets',
      'Inline secrets',
      FieldKind.boolean,
      help: 'Allow token: values written in this file (not recommended).',
      defaultText: 'false',
      advanced: true,
    ),
  ]);

  /// `auth:` itself (its tokens are [clientToken] items).
  static const auth = FieldGroup('auth', 'Client auth', [
    ConfigField(
      'required',
      'Required',
      FieldKind.boolean,
      help:
          'Whether clients need a token. Default: yes when tokens are listed '
          'or the relay is reachable by others.',
    ),
  ]);

  /// An `auth.tokens` entry.
  static const clientToken = FieldGroup('client-token', 'Client token', [
    ConfigField(
      'name',
      'Name',
      FieldKind.text,
      help: 'A name for logs and stats (e.g. ci, alice).',
      required: true,
    ),
    ConfigField(
      '',
      'Token',
      FieldKind.secret,
      help: 'Where the token is read from. The token itself is never shown.',
    ),
    ConfigField(
      'upstreams',
      'Upstreams',
      FieldKind.list,
      help: 'Only these upstream / git source ids (default: all).',
    ),
    ConfigField(
      'admin',
      'Admin',
      FieldKind.boolean,
      help: 'May read /-/stats when security.stats_require_admin is on.',
      defaultText: 'false',
    ),
  ]);

  /// A hosted `upstreams` entry.
  static final upstream = FieldGroup('upstream', 'Hosted upstream', [
    const ConfigField(
      'id',
      'Id',
      FieldKind.text,
      help: 'Lowercase letters, digits, - or _ (names its cache directory).',
      required: true,
    ),
    const ConfigField(
      'url',
      'URL',
      FieldKind.text,
      help:
          'The hosted repository URL (e.g. https://pub.dev). May be left out '
          'with the onepub token.',
    ),
    const ConfigField(
      'auth.mode',
      'Auth mode',
      FieldKind.choice,
      help:
          'none = anonymous; token = the relay\'s token; passthrough = each '
          'client\'s own token.',
      defaultText: 'none (token when a token is set)',
      choices: ['none', 'token', 'passthrough'],
    ),
    const ConfigField(
      'auth',
      'Token',
      FieldKind.secret,
      help: 'Where the relay\'s token is read from (auth mode token).',
      allowStoredToken: true,
    ),
    const ConfigField(
      'auth.auth_cache_ttl',
      'Auth cache TTL',
      FieldKind.duration,
      help: 'Passthrough: how long a client\'s accepted token is remembered.',
      defaultText: '60s',
      advanced: true,
    ),
    const ConfigField(
      'allow_http',
      'Allow http',
      FieldKind.boolean,
      help: 'Accept a plain http:// URL (unencrypted).',
      defaultText: 'false',
      advanced: true,
    ),
    const ConfigField(
      'allowed_hosts',
      'Allowed hosts',
      FieldKind.list,
      help: 'Other hosts archives may be downloaded from (e.g. a CDN).',
      advanced: true,
    ),
    const ConfigField(
      'max_connections',
      'Max connections',
      FieldKind.integer,
      help: 'Concurrent connections to this upstream (1-1024).',
      defaultText: '16',
      advanced: true,
    ),
    ..._cachePolicyFields('cache.'),
    const ConfigField(
      'timeouts.connect',
      'Connect timeout',
      FieldKind.duration,
      help: 'Time to connect to the upstream.',
      defaultText: '10s',
      advanced: true,
    ),
    const ConfigField(
      'timeouts.response',
      'Response timeout',
      FieldKind.duration,
      help: 'Time for the upstream to start answering.',
      defaultText: '30s',
      advanced: true,
    ),
    const ConfigField(
      'timeouts.idle',
      'Idle timeout',
      FieldKind.duration,
      help: 'Longest pause while a response is being received.',
      defaultText: '30s',
      advanced: true,
    ),
    const ConfigField(
      'retry.max_attempts',
      'Retry attempts',
      FieldKind.integer,
      help: 'Attempts per upstream request (1-20).',
      defaultText: '3',
      advanced: true,
    ),
    const ConfigField(
      'retry.initial_delay',
      'Retry delay',
      FieldKind.duration,
      help: 'Delay before the first retry (doubles each time).',
      defaultText: '200ms',
      advanced: true,
    ),
    const ConfigField(
      'retry.max_delay',
      'Retry max delay',
      FieldKind.duration,
      help: 'Longest delay between retries.',
      defaultText: '5s',
      advanced: true,
    ),
  ]);

  /// A git-view `upstreams` entry: git repositories served as hosted
  /// packages. Its `git.packages` are [gitPackage] items.
  static const gitView = FieldGroup('git-view', 'Git packages upstream', [
    ConfigField(
      'id',
      'Id',
      FieldKind.text,
      help: 'Lowercase letters, digits, - or _.',
      required: true,
    ),
    ConfigField(
      'git.source',
      'Git source',
      FieldKind.text,
      help: 'The id of a git source (Git sources section).',
      required: true,
    ),
    ConfigField(
      'git.convention.repository',
      'Convention repo',
      FieldKind.text,
      help: 'Repository for a package name, e.g. acme/{{package}}.',
    ),
    ConfigField(
      'git.convention.names',
      'Convention names',
      FieldKind.list,
      help: 'Package name patterns the convention owns, e.g. acme_*.',
    ),
    ConfigField(
      'git.tag_pattern',
      'Tag pattern',
      FieldKind.text,
      help: 'How version tags are named; must contain {{version}}.',
      defaultText: 'v{{version}}',
    ),
    ConfigField(
      'git.snapshot_branches',
      'Snapshot branches',
      FieldKind.list,
      help: 'Branches also served as snapshot versions (e.g. main).',
      advanced: true,
    ),
    ConfigField(
      'git.snapshot_retention',
      'Snapshot retention',
      FieldKind.duration,
      help: 'How long old snapshot versions stay listed.',
      defaultText: '30d',
      advanced: true,
    ),
    ConfigField(
      'git.metadata_ttl',
      'Listing TTL',
      FieldKind.duration,
      help: 'How long a built listing is reused.',
      defaultText: '1m',
      advanced: true,
    ),
    ConfigField(
      'git.max_archive_size',
      'Max archive size',
      FieldKind.size,
      help: 'Largest archive built from a repository.',
      defaultText: 'the cache default',
      advanced: true,
    ),
  ]);

  /// A `git.packages` entry of a git view: one package name and where it
  /// lives. Written as `name: repository` when only the repository is set.
  static const gitPackage = FieldGroup('git-package', 'Git package', [
    ConfigField(
      'name',
      'Package',
      FieldKind.text,
      help: 'The package name (the map key).',
      required: true,
    ),
    ConfigField(
      'repository',
      'Repository',
      FieldKind.text,
      help: 'owner/repo on the git source.',
      required: true,
    ),
    ConfigField(
      'path',
      'Path',
      FieldKind.text,
      help: 'Directory of the package inside the repository (monorepos).',
    ),
    ConfigField(
      'tag_pattern',
      'Tag pattern',
      FieldKind.text,
      help: 'Overrides the view\'s tag pattern; must contain {{version}}.',
      advanced: true,
    ),
    ConfigField(
      'snapshot_branches',
      'Snapshot branches',
      FieldKind.list,
      help: 'Overrides the view\'s snapshot branches.',
      advanced: true,
    ),
  ]);

  /// A `routes` entry.
  static const route = FieldGroup('route', 'Route', [
    ConfigField(
      'prefix',
      'Prefix',
      FieldKind.text,
      help: 'URL path clients use, e.g. /onepub/ (/ is the default route).',
      required: true,
    ),
    ConfigField(
      'upstream',
      'Upstream(s)',
      FieldKind.list,
      help:
          'Upstream id, or several: git views first, then one hosted '
          'upstream.',
      required: true,
      aliases: ['upstreams'],
    ),
  ]);

  /// The top-level keys edited on the Routes screen.
  static const root = FieldGroup('root', 'Default route', [
    ConfigField(
      'default_upstream',
      'Default upstream',
      FieldKind.text,
      help:
          'Upstream served at / when no route says otherwise (default: '
          'pub-dev, else the first).',
    ),
  ]);

  /// A `git.sources` entry.
  static const gitSource = FieldGroup('git-source', 'Git source', [
    ConfigField(
      'id',
      'Id',
      FieldKind.text,
      help: 'Lowercase letters, digits, - or _.',
      required: true,
    ),
    ConfigField(
      'url',
      'URL',
      FieldKind.text,
      help: 'The git host, e.g. https://github.com.',
      required: true,
    ),
    ConfigField(
      'repositories',
      'Repositories',
      FieldKind.list,
      help: 'Allowed repositories: owner/repo, owner/*, owner/**.',
      required: true,
    ),
    ConfigField(
      'auth.mode',
      'Auth mode',
      FieldKind.choice,
      help: 'none, token (the relay\'s), or passthrough (each client\'s).',
      defaultText: 'none (token when a token is set)',
      choices: ['none', 'token', 'passthrough'],
    ),
    ConfigField(
      'auth',
      'Token',
      FieldKind.secret,
      help: 'Where the relay\'s token for the git host is read from.',
    ),
    ConfigField(
      'auth.username',
      'Username',
      FieldKind.text,
      help: 'User name sent with the token.',
      defaultText: 'x-access-token',
      advanced: true,
    ),
    ConfigField(
      'auth.auth_cache_ttl',
      'Auth cache TTL',
      FieldKind.duration,
      help: 'Passthrough: how long a client\'s accepted token is remembered.',
      defaultText: '60s',
      advanced: true,
    ),
    ConfigField(
      'branch_ttl',
      'Branch TTL',
      FieldKind.duration,
      help: 'How long a branch head is trusted before re-fetching.',
      defaultText: '1m',
    ),
    ConfigField(
      'tag_ttl',
      'Tag TTL',
      FieldKind.duration,
      help: 'How long the tag list is trusted before re-fetching.',
      defaultText: '1d',
    ),
    ConfigField(
      'tag_policy',
      'Tag policy',
      FieldKind.choice,
      help: 'follow = a moved tag is followed; pin = the first commit stays.',
      defaultText: 'follow',
      choices: ['follow', 'pin'],
    ),
    ConfigField(
      'allow_http',
      'Allow http',
      FieldKind.boolean,
      help: 'Accept a plain http:// URL (unencrypted).',
      defaultText: 'false',
      advanced: true,
    ),
    ConfigField(
      'stale_if_error',
      'Stale if error',
      FieldKind.duration,
      help: 'Serve the last fetch this long while the git host fails.',
      defaultText: '0s',
      advanced: true,
    ),
    ConfigField(
      'max_concurrent_fetches',
      'Max fetches',
      FieldKind.integer,
      help: 'Concurrent git fetches (1-64).',
      defaultText: '4',
      advanced: true,
    ),
    ConfigField(
      'command_timeout',
      'Git timeout',
      FieldKind.duration,
      help: 'Longest a git command may run.',
      defaultText: '10m',
      advanced: true,
    ),
  ]);
}
