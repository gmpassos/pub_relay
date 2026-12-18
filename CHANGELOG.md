## 3.0.2

### Fixed

- **`config wizard`: new list items are written as block YAML.** Each new
  upstream, route, git source or client token used to come out on one flow
  line (`- {auth: {mode: token, …}, id: onepub, url: …}`). It is now
  written as you would write it, one key per line. Its values were already
  right, so a file with such a line still works. To lay one out as a block,
  edit it by hand or remove the item and add it again.
- **`config wizard`: a new item goes where you would put it.** It goes right
  after the last item and that item's own comments. Before, it went after
  the comments that follow the list, so a comment about the next section,
  such as `# Routes …`, ended up above the new item.
- **`config wizard`: every edit is read back before it is kept.** The YAML
  library can place an edit in the wrong list item (the last one, followed
  by comments). It checks for this only in development builds, so an
  installed `pub_relay` could have written a key, such as an upstream's
  `auth`, into another upstream. Each edit is now checked against the
  intended document. A wrong one is undone and redone by rewriting the
  item. Lines the wizard adds to a file with Windows line endings (`\r\n`)
  use them too.

## 3.0.1

### Changed

- **`config wizard`: choices say how to change them.** Every form with a
  choice says `Space/←→ choose` in its key hint, and a token's source field
  says so in its help line. Before, nothing showed that the arrows pick the
  token source.
- **`config wizard`: token variables and files get suggested names.** Once
  the token has a name (or the upstream an id), the empty "Var / file"
  field shows a suggestion that follows the source you pick: press → to
  fill it in. A generated token left blank takes it; an existing variable
  or file must still be named. The suggestions are `PUB_RELAY_TOKEN_<NAME>`
  or `tokens/client-<name>.token` for a client token,
  `PUB_RELAY_UPSTREAM_<ID>_TOKEN` or `tokens/upstream-<id>.token` for an
  upstream, and `PUB_RELAY_GIT_<ID>_TOKEN` or `tokens/git-<id>.token` for a
  git source. Token files go in the pub_relay home. They are written
  relative to the config when it sits there (as the loader reads them), so
  a generated client token file is now stored as
  `tokens/client-<name>.token` rather than `<home>/tokens/<name>.token`.
  Characters other than letters, digits, `.`, `_` and `-` become `_` in the
  names.
- **`config wizard`: other empty fields suggest a value too**, shown dimmed;
  → fills it in, and the help line says so. A blank field still means the
  built-in default, so a suggestion is written only when you accept it.
  - A hosted upstream named `pub-dev` (or `pubdev`, `pub`): `https://pub.dev`.
  - A new route: `/<id>/` for the first upstream no route serves yet (the
    default upstream is already served at `/`); its upstream follows the
    prefix (`/onepub/` → `onepub`).
  - The default upstream: `pub-dev` when listed, else the first upstream.
  - A git source named after a known host (`github`, `gitlab`, `bitbucket`,
    `codeberg`): its URL. Its username follows the host (`oauth2` for
    GitLab, `x-token-auth` for Bitbucket), and its repositories `<owner>/*`
    from an owner the file already uses.
  - A git packages upstream: the first git source, and
    `<owner>/{{package}}` from the owner that source allows (`acme/*`). A
    package's repository: `<owner>/<package>`.
  - The cache directory: the one the relay uses by default.
  - Allowed networks: `127.0.0.1/32`, `::1/128` and this machine's private
    networks (as `/24`).
  - An upstream's cache fields: the value it inherits from the file's
    `cache:` section, else the built-in default.
  - Every other field with a built-in default (timeouts, TTLs, sizes, port,
    tag pattern…) offers that default.
- The `server.max_request_body` default is documented as `64KiB` (65536
  bytes, as the relay applies it); `64KB` read as 64000.
- **`config wizard`: a new client token starts on `generate → env var`**
  instead of `none`, which a client token cannot use.
- Requires omnytui 1.1.0, for suggestions in text fields.

## 3.0.0

### Breaking

- **`pub_relay check-config` is now `pub_relay config check`.** It works
  exactly as before, with the same options and exit codes. Update scripts
  and CI steps that call `check-config`.
- **The `cache` commands now check how tokens are configured.** They still
  read no token, so a token missing on this machine stops nothing. But a
  token configured wrongly in the file is now reported, where before it
  was only caught when the relay started: two of `token`/`token_env`/
  `token_file`, an unknown `token_from`, an inline `token:` without
  `security.allow_inline_secrets`, or an inline client token under 16
  characters.

### Added

- **`pub_relay config`** manages the configuration file. Each subcommand
  takes `-c <path>` and defaults to the file the relay would use.
  - `config path` shows the lookup order, the file chosen and why, and the
    cache and env file that go with it.
  - `config init` writes a commented starter (`--upstream id=url`,
    `--host`, `--port`, `--cache-dir`, `--public-url`). It replaces an
    existing file only with `--force`, keeping a `.bak`.
  - `config edit` opens the file in `$VISUAL`/`$EDITOR` and checks it when
    the editor exits.
  - `config show` prints the summary without reading tokens; `--raw`
    prints the file.
  - `config check` is the old `check-config`.
- **`pub_relay config wizard`** creates or edits the configuration in
  full-screen forms covering every key: the server, cache, logging, client
  tokens, hosted and git-packages upstreams (with their packages), routes,
  git sources and security.
  - Comments and layout of the file are kept (it edits with `yaml_edit`).
  - Tokens are never written into the file. Client tokens can be generated
    into `pub_relay.env` or a private token file.
  - Making the relay reachable by others offers a client token at once.
  - Renaming or removing an upstream updates the routes,
    `default_upstream` and token scopes that name it.
  - Saving validates the file first, shows a summary and a diff, and keeps
    the old file as `.bak`.
- **`pub_relay dashboard`**: a full-screen view with four tabs.
  - **Relay:** live health and statistics, per upstream and git source.
  - **Cache:** upstreams and archives, with verify, remove, prune and clean.
  - **Service:** status and info, with start, stop, restart, log and
    install.
  - **Config:** path and check results, plus the wizard and your editor.
- The terminal UI comes from the new [omnytui](https://pub.dev/packages/omnytui)
  package.

## 2.0.0

### Breaking

- **Secure by default.** A relay is open to anyone only when it is
  local-only. That means `server.host` is a loopback address,
  `trust_proxy_headers` is off, and any `public_url` is loopback. A relay
  others can reach needs `auth.tokens`. Without them, `serve`,
  `check-config` and `service install` refuse the configuration and name
  what made the relay reachable.
- **The default `server.host` is now `127.0.0.1`** (it was `0.0.0.0`). A
  relay started with no configuration serves this machine only.

**Migrating:**
- To serve other machines, set `server.host` (or `--host 0.0.0.0`) and add
  `auth.tokens`, giving clients the token with `dart pub token add`.
- To keep a deliberately open relay, set `auth.required: false`. The relay
  then warns at startup that anyone who can reach it can use it.
- An installed service that relied on the old default now listens on
  loopback only. Run `pub_relay service reconfigure --host 0.0.0.0` after
  configuring a token.
- `pub_relay update` and `service reinstall` check the service's recorded
  configuration with the new version first. One it would refuse (a
  reachable relay without tokens) is not restarted into a crash loop: they
  say what to fix instead.

### Changed

- The startup output and `check-config` say `Client auth: none (local
  only)` for an open local relay, and `NONE: anyone who can reach … can use
  it` for an opted-out one.
- A relay whose every upstream and git source uses passthrough needs no
  relay token, since each client's upstream credential is checked.
- `PubRelayServer.start` logs a warning when a relay others can reach has
  client auth off, also for a configuration built in code.

## 1.3.0

### Added

- **`pub_relay cache`** manages the cache directory:
  - `info` and `list` show what is cached, with sizes and last-served times.
  - `verify [--fix]` re-hashes every archive against its record.
  - `remove <upstream> <package>[@<version>]` and `clear (<upstream>... |
    --all)` delete entries.
  - `prune` evicts by `--older-than`, `--keep-versions` or `--max-size`
    (least recently served first), with `--dry-run`.
  - `clean` removes leftovers (interrupted writes, unpaired records or
    archives, unused listings), never a valid archive.
  - `warm <pubspec.lock>` asks a running relay for every hosted package of
    a lockfile.
  - `import-pub-cache <upstream>` fills the cache from packages unpacked in
    `~/.pub-cache`, rebuilding their archives.
  - `export` and `import` move the cache as one file, and every archive is
    verified when it is imported.
  - The commands read the configuration without its tokens.
- **Cache lock.** A running relay holds `<cache>/.pub_relay.lock`. The cache
  commands that change the cache refuse to run under it (`--force` overrides
  this), and a second relay on the same cache refuses to start.
- **Last-served time.** A cache hit renews the archive record's
  modification time, at most hourly, and `prune` uses it. Records now also
  name their package and version.
- **Rebuilt archives.** For a version whose archive was rebuilt by
  `import-pub-cache`, the relay serves the rebuilt archive's hash in its
  listings, so `dart pub get` accepts it.

### Documentation

- The README describes how the cache is stored: the directory layout, and
  archives kept compressed exactly as published. That is about 5.6 times less
  disk and about 75 times fewer files than the same versions unpacked in
  `~/.pub-cache`. It also keeps archives verifiable against `pubspec.lock`.
- It explains why clearing the relay's cache doesn't make `dart pub get`
  download again: pub's own cache answers first.

## 1.2.1

### Changed

- `serve` prints its configuration before it opens the port. A relay that
  cannot start (a port in use, a cache that belongs to another URL) now shows
  the configuration with the error.
- A port in use is explained: another pub_relay or the pub_relay service may
  hold it, and `--port` or `server.port` picks another.
- `server.host` / `--host` must be an IP address or a host name. A value like
  `127.0.0.1:9000` (a port typed into the host) is now a configuration error,
  instead of failing only when the server binds.

## 1.2.0

### Added

- **`auth.token_from: onepub`:** an upstream can use the machine's `onepub
  login` instead of a token of its own.
  - The token is read from pub's token store (`pub-tokens.json` in Dart's
    configuration directory), where `onepub login` puts it.
  - `url` may be left out: it is then the logged-in organisation's hosted URL,
    from `~/.onepub/onepub.yaml` (`$ONEPUB_PATH`).
  - The token is read at startup and never copied.
- **`auth.token_from: dart_pub`:** the token `dart pub token add <url>` stored
  for the upstream's url, including tokens stored as an environment variable
  name.
- A user service gets the installing user's `HOME`, `XDG_CONFIG_HOME`,
  `APPDATA` and `ONEPUB_PATH`, so `token_from` finds the same login. These
  are locations, not secrets. A service installed by 1.1.0 gets them at its
  next `service reinstall` or `pub_relay update`.

### Fixed

- An empty `token_env:`, `token_file:` or `token:` is now a configuration
  error. Before, the relay started with an empty upstream token.

## 1.1.0

### Added

- **Run as a service:** `pub_relay service install` installs the relay as an
  OS service: systemd on Linux, launchd on macOS, Task Scheduler on Windows.
  It starts at boot or login and restarts on failure.
  - It takes the same options as `serve`. The configuration file and paths
    are recorded as absolute paths.
  - The configuration is checked against what the service will see before
    anything is installed.
  - After starting, it waits for the relay to report healthy.
  - `--system` installs machine-wide, with its home in `/var/lib/pub_relay`.
  - `--dry-run` prints the service definition without installing.
  - Lifecycle commands: `reinstall`, `reconfigure`, `uninstall`, `start`,
    `stop`, `restart`, `status` and `info`.
  - `reconfigure` and `reinstall` change only the options given. They keep
    the recorded ones and the service's scope and home.
- **Env file:** variables in `pub_relay.env`, in the pub_relay home
  directory, are loaded at startup. A real environment variable wins over
  the file.
  - This is how a service gets the secrets named by `token_env:`.
  - `service install --env NAME` copies a variable's current value into the
    file, which only its owner can read: mode 600 on POSIX, and on Windows
    no inherited access. Secrets never go into the service definition.
  - Only variable names are ever printed.
- **`pub_relay update`:** updates pub_relay the way it was installed
  (`dart pub global activate` or `dart install`, from the same source), then
  refreshes the installed service.
  - A system service is refreshed with `sudo` or the Windows UAC prompt.
  - `--check` only reports what is available.
- **`serve --log-file`:** appends the startup banner and the logs to a file.
  The file is rotated at startup once it is over 10 MiB. `service install`
  sets it on macOS, where launchd discards a service's output.

## 1.0.1

### Fixed

- **Git-backed packages:** a `.pubignore` / `.gitignore` line ending with an
  unterminated `[` no longer breaks the archive build. Such a pattern is
  skipped, as pub skips invalid patterns.
- **Windows:** an empty `USERPROFILE` no longer hides the pub_relay home.
  The relay falls back to `HOME`.

### Tests

- Line coverage is now about 94%, up from 88%. New tests cover:
  - unusual upstream answers: archive status codes, empty and chunked
    archives, stalled downloads, broken redirects, `Last-Modified`
    revalidation, invalid documents and size limits
  - git protocol v0 clients
  - tags deleted upstream, under both policies
  - invalid request bodies
  - CLI error paths and logging
  - every configuration validation message

## 1.0.0

Initial release.

- **Caching proxy for Hosted Pub repositories.** Implements the Hosted Pub
  Repository Specification v2:
  - package listings, version metadata and advisories
  - package archives, at both `packages/<p>/versions/<v>.tar.gz` and
    `api/archives/<p>-<v>.tar.gz`

  Clients only set `PUB_HOSTED_URL`.
- **Multiple upstreams.** pub.dev, OnePub and private repositories run side by
  side. Each is served under its own path prefix and cached in its own
  namespace. The relay refuses to start if an upstream id is reused for a
  different URL.
- **Metadata cache.**
  - TTL, with conditional (`ETag`/`Last-Modified`) revalidation.
  - Negative caching of missing packages.
  - Immediate revalidation when a requested version is missing.
  - Optional `stale_if_error`.
- **Archive cache.**
  - Archives are downloaded once and kept permanently.
  - Each download is verified (size and SHA-256 against `archive_sha256`)
    before an atomic commit.
  - Cached files are re-verified on read; corruption is repaired
    automatically.
  - Interrupted writes are cleaned up at startup.
- **CI concurrency.**
  - Concurrent misses for the same resource share one upstream request.
  - Per-upstream connection limits.
  - Archives are streamed from disk.
- **Reliability.**
  - Retries with exponential backoff and jitter, honouring `Retry-After`.
  - Connect, response and idle timeouts.
  - Invalid upstream responses are rejected and never cached.
  - A storage failure answers `503`.
- **Security.**
  - Relay bearer tokens with per-upstream scopes and admin tokens.
  - Upstream auth modes `none`, `token` and `passthrough`, with
    per-credential authorization of cached content.
  - Allowlisted hosts and guarded redirects (no SSRF, no https→http
    downgrade).
  - Credentials are sent only to the upstream's own origin.
  - Client network restrictions and request size limits.
  - Secrets are read from environment variables or files, and redacted from
    logs.
- **Observability.** `/-/health`, `/-/stats` (JSON) and `/-/metrics`
  (Prometheus) report, per upstream:
  - hits and misses, and the hit ratio
  - bytes served from cache and bandwidth saved
  - bytes downloaded
  - upstream requests, errors and latency
  - failures
  - cache size
- **CLI.** `pub_relay serve` (the default), `check-config`, `stats` and
  `health`. Configuration comes from a YAML file with command-line
  overrides, and validation errors name the exact setting.
- **Default configuration location.**
  - The pub_relay home directory is `~/.pub_relay/` on macOS and Linux and
    `%USERPROFILE%\pub_relay\` on Windows. `PUB_RELAY_HOME` overrides it.
    When `HOME` is unset, as for a systemd system unit, the user's home
    comes from the password database.
  - Configuration lookup order: `--config`, `$PUB_RELAY_CONFIG`,
    `./pub_relay.yaml`, then `<home>/pub_relay.yaml`, else built-in defaults
    (pub.dev only).
  - With the home configuration, or no configuration at all, the cache
    defaults to `<home>/cache`.
  - The startup banner and `check-config` print which configuration file
    was used.
- **Git repositories (`git.sources`).**
  - GitHub, GitLab and other git hosts are mirrored and served read-only
    over git smart-HTTP at `/git/<host>/<repository>`. Clients redirect
    `git:` dependencies with `git config url.<relay>.insteadOf`, so pubspecs
    and lockfiles are unchanged.
  - Repositories are allowlisted by organization or by repository.
  - Branches are revalidated with `git ls-remote` after `branch_ttl`, and
    `git fetch` runs only on change.
  - Tags are compared on every revalidation, under `tag_policy: follow` or
    `pin`.
  - Every served commit is pinned by a keep-ref, so a force-push upstream
    never breaks a lockfile.
  - Upstream auth modes are `none`, `token` (Basic with a configurable
    username) and `passthrough`.
  - Credentials reach git through the environment, never through argv. git
    runs isolated: no user config, no prompts, https only, no redirects.
  - The relay needs git 2.31 or newer.
- **Git repositories as hosted packages (git views).**
  - An `upstreams:` entry with `git:` serves repositories as a Hosted Pub
    repository.
  - Tags matching `tag_pattern` become versions after their pubspec is
    validated.
  - Branches in `snapshot_branches` become prerelease snapshots
    (`1.5.0-dev.main.<commit time>.g<sha>`).
  - Versions are frozen at their first commit. Moved or deleted tags and
    superseded snapshots are marked `retracted`.
  - Explicit package lists support monorepos (`path`, a per-package
    `tag_pattern`), and a naming convention can cover many repositories.
  - Archives are built deterministically with `dart pub publish`'s file
    selection and cached permanently.
- **Merged routes.** `routes[].upstreams: [view, …, upstream]`: a git view
  serves only the names it owns, which are never looked up on pub.dev; all
  other names go to the next upstream.
- **One client authentication.** The relay accepts its token as Bearer, or
  as the password of Basic credentials (git credential helpers). Git
  requests get a Basic challenge.
- **`pub_relay setup-client`.** Configures a CI runner from the relay's new
  `/-/client-config` endpoint: `dart pub token add`, git `insteadOf`
  rewrites, and a credential helper that reads the token from the
  environment, so the token is never written to disk.
- `/-/stats` reports git sources and git views, and `/-/health` the git
  version.
