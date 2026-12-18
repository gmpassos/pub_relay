/// The keys each map of the YAML configuration accepts.
///
/// One definition shared by the loader (which rejects unknown keys) and the
/// configuration editor's field table (`config_fields.dart`), so a key added
/// to the loader without a field in the editor fails a test.
abstract final class ConfigKeys {
  /// The top level.
  static const root = {
    'server',
    'cache',
    'logging',
    'security',
    'auth',
    'upstreams',
    'default_upstream',
    'routes',
    'git',
  };

  /// `server:`.
  static const server = {
    'host',
    'port',
    'public_url',
    'trust_proxy_headers',
    'max_request_body',
    'max_url_length',
  };

  /// A cache policy: the defaults under `cache:`, and an upstream's `cache:`.
  static const cachePolicy = {
    'metadata_ttl',
    'negative_ttl',
    'stale_if_error',
    'verify_on_read',
    'max_archive_size',
    'max_metadata_size',
  };

  /// `cache:`: the directory and the default cache policy.
  static const cache = {'directory', ...cachePolicy};

  /// `logging:`.
  static const logging = {'level'};

  /// `security:`.
  static const security = {
    'allowed_networks',
    'allow_inline_secrets',
    'stats_require_admin',
  };

  /// `auth:` (client authentication).
  static const auth = {'required', 'tokens'};

  /// The keys that hold a secret: exactly one may be set.
  static const secret = {'token', 'token_env', 'token_file'};

  /// An `auth.tokens` entry.
  static const clientToken = {'name', 'upstreams', 'admin', ...secret};

  /// A hosted `upstreams` entry.
  static const upstream = {
    'id',
    'url',
    'allowed_hosts',
    'allow_http',
    'auth',
    'cache',
    'timeouts',
    'retry',
    'max_connections',
  };

  /// A hosted upstream's `auth:`.
  static const upstreamAuth = {
    'mode',
    ...secret,
    'token_from',
    'auth_cache_ttl',
  };

  /// A hosted upstream's `timeouts:`.
  static const timeouts = {'connect', 'response', 'idle'};

  /// A hosted upstream's `retry:`.
  static const retry = {'max_attempts', 'initial_delay', 'max_delay'};

  /// A git-view `upstreams` entry (one with a `git:` key).
  static const gitView = {'id', 'git'};

  /// A git view's `git:`.
  static const gitViewGit = {
    'source',
    'tag_pattern',
    'packages',
    'convention',
    'snapshot_branches',
    'snapshot_retention',
    'metadata_ttl',
    'max_archive_size',
  };

  /// A `git.packages` entry written as a map.
  static const gitPackage = {
    'repository',
    'path',
    'tag_pattern',
    'snapshot_branches',
  };

  /// A git view's `git.convention:`.
  static const gitConvention = {'repository', 'names'};

  /// A `routes` entry.
  static const route = {'prefix', 'upstream', 'upstreams'};

  /// `git:`.
  static const git = {'sources'};

  /// A `git.sources` entry.
  static const gitSource = {
    'id',
    'url',
    'allow_http',
    'repositories',
    'auth',
    'branch_ttl',
    'tag_ttl',
    'tag_policy',
    'stale_if_error',
    'max_concurrent_fetches',
    'command_timeout',
  };

  /// A git source's `auth:`: an upstream's, with `username` and without
  /// `token_from` (pub's token store holds no git host's tokens).
  static const gitSourceAuth = {
    'mode',
    ...secret,
    'auth_cache_ttl',
    'username',
  };
}
