# pub_relay

[![pub package](https://img.shields.io/pub/v/pub_relay.svg?logo=dart&logoColor=00b9fc)](https://pub.dev/packages/pub_relay)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)
[![Dart CI](https://github.com/gmpassos/pub_relay/actions/workflows/dart.yml/badge.svg?branch=main)](https://github.com/gmpassos/pub_relay/actions/workflows/dart.yml)
[![codecov](https://codecov.io/gh/gmpassos/pub_relay/branch/main/graph/badge.svg)](https://codecov.io/gh/gmpassos/pub_relay)
[![GitHub Tag](https://img.shields.io/github/v/tag/gmpassos/pub_relay?logo=git&logoColor=white)](https://github.com/gmpassos/pub_relay/releases)
[![New Commits](https://img.shields.io/github/commits-since/gmpassos/pub_relay/latest?logo=git&logoColor=white)](https://github.com/gmpassos/pub_relay/network)
[![Last Commits](https://img.shields.io/github/last-commit/gmpassos/pub_relay?logo=git&logoColor=white)](https://github.com/gmpassos/pub_relay/commits/main)
[![Pull Requests](https://img.shields.io/github/issues-pr/gmpassos/pub_relay?logo=github&logoColor=white)](https://github.com/gmpassos/pub_relay/pulls)
[![Code size](https://img.shields.io/github/languages/code-size/gmpassos/pub_relay?logo=github&logoColor=white)](https://github.com/gmpassos/pub_relay)
[![License](https://img.shields.io/github/license/gmpassos/pub_relay?logo=open-source-initiative&logoColor=green)](https://github.com/gmpassos/pub_relay/blob/main/LICENSE)

A **caching proxy for Dart and Flutter package repositories**, written in
**pure Dart**. pub_relay sits between `dart pub` / `flutter pub` and your
package sources:
- pub.dev
- OnePub
- any repository that implements the [Hosted Pub Repository Specification v2][spec]
- **GitHub, GitLab and other git hosts**

It caches what CI runners download, so each package version and each git
commit crosses the network **once**, not on every build.

```text
                         ┌──► pub.dev
dart pub / flutter pub ──► pub_relay ──┼──► OnePub, private hosted repositories
        (CI runners)      (one cache)  └──► GitHub / GitLab (git deps + git-backed packages)
```

```sh
pub_relay serve --port 8080                                        # on a server
export PUB_HOSTED_URL=https://pub-relay.example.com                # on every runner
pub_relay setup-client --url https://pub-relay.example.com         # git deps + tokens, one step
dart pub get
```

It is **transparent**:
- Clients set `PUB_HOSTED_URL`, and git's `insteadOf` redirects `git:`
  dependencies.
- pubspecs don't change, and archives and `sha256` hashes are passed through
  untouched.
- **One relay token** covers hosted packages and private git repositories
  alike.

It can also serve git repositories as a **hosted repository**, like OnePub
but backed by GitHub. Tags become versions, so private packages use plain
`^1.4.0` constraints.

[spec]: https://github.com/dart-lang/pub/blob/master/doc/repository-spec-v2.md

## API Documentation

See the [API Documentation][api_doc] for embedding the relay
(`PubRelayServer`, `RelayConfig`, `BlobStore`, …).

[api_doc]: https://pub.dev/documentation/pub_relay/latest/

## Features

- **Transparent relay.** Clients only set `PUB_HOSTED_URL`. Package contents,
  pubspecs and `archive_sha256` hashes pass through unchanged; only archive
  URLs are rewritten to point back at the relay, so lockfile hashes still
  verify.
- **Many repositories at once.** pub.dev, OnePub and private hosted
  repositories are served side by side under path prefixes. Each has its own
  cache namespace, so `foo 1.0.0` from pub.dev is never confused with
  `foo 1.0.0` from a private repository.
- **Git repositories.**
  - GitHub, GitLab, Gitea and other hosts are mirrored and served read-only
    over git smart-HTTP.
  - `git:` dependencies go through the relay with a git `insteadOf` rule.
  - Repositories are allowlisted by organization or by repository.
  - Branches are revalidated cheaply (`ls-remote`, then a fetch only on
    change), and tags under a `follow` or `pin` policy.
  - Every commit a client received stays available, even after a force-push
    upstream.
- **Git repositories as hosted packages.**
  - A *git view* turns tags into versions and branch heads into prerelease
    snapshots.
  - Versions are frozen at their first commit. A moved tag gets `retracted`
    instead of silently changing.
  - Archives are built deterministically with `dart pub publish`'s file
    selection, so the same commit always gives the same bytes and `sha256`.
  - Merged routes serve your packages and pub.dev from one URL, without
    dependency confusion.
- **Built for CI concurrency.** Simultaneous misses for the same archive,
  listing or repository share one upstream request. Twenty runners cost one
  download. Archives are streamed from disk.
- **Integrity first.** Archives are SHA-256-verified before they are
  cached and re-checked before they are served. Writes are atomic, so a
  partial download is never visible. Corrupted cache entries are detected
  and repaired.
- **Reliable.**
  - Retries use exponential backoff with jitter and honour `Retry-After`.
  - Connect, response and idle timeouts apply.
  - Invalid upstream responses are never cached.
  - Cached content keeps being served while an upstream is down, and an
    opt-in `stale_if_error` extends this to expired listings.
- **Secure.**
  - **Relay tokens** have per-upstream scopes, and admin tokens guard
    stats.
  - **Upstream credentials** are held by the relay, or forwarded per client
    with per-credential authorization (passthrough).
  - **Allowlisted hosts and guarded redirects** prevent the relay from being
    used as an open proxy (SSRF).
  - **Credentials are scoped** to the upstream's origin, and secrets are read
    from env vars or files and redacted from logs.
- **One-step CI setup.** `pub_relay setup-client` configures pub tokens, git
  `insteadOf` rules and a credential helper that reads the token from the
  environment. The token is never written to disk.
- **Runs as a service.** `pub_relay service install` installs the relay as a
  systemd, launchd or Windows Task Scheduler service that starts at boot or
  login and restarts on failure. Its secrets go to a private
  `pub_relay.env`, never into the service definition. `pub_relay update`
  upgrades the relay and refreshes the service in one step.
- **A manageable cache.** `pub_relay cache` shows, verifies, removes,
  prunes (by age, versions kept or size), pre-warms from a `pubspec.lock`,
  fills from the local pub cache, and exports or imports the cache as one
  file. Archives are stored compressed exactly as published: several times
  smaller than unpacked, and verifiable.
- **Observable.**
  - `/-/health`, `/-/stats` (JSON) and `/-/metrics` (Prometheus).
  - Hit ratio, bandwidth saved, upstream latency, failures and cache size,
    per upstream and per git source.
- **Pure Dart.** A single executable, with no proxy, database or runtime to
  install. Git sources additionally use the `git` CLI (2.31 or newer).
- **Tested.** Unit and integration tests run against mock repositories that
  inject failures, plus a real `dart pub get` through the relay, real
  `git clone`s, and a live pub.dev smoke test.

## Architecture

```text
                 HTTP (Pub API v2 + git smart-HTTP)
                                │
                          PubRelayServer
            routing · client auth · access control · limits
                                │
        ┌───────────────────────┼───────────────────────┐
        │                       │                       │
 Hosted upstreams          Git views               Git sources
 (pub.dev, OnePub)    (tags → versions)        (mirrors, /git/…)
        │                       │                       │
 metadata + archive     registry + archive       MirrorManager
 caches (BlobStore)     builder (BlobStore)     (git CLI, bare repos)
        │                       └───────────┬───────────┘
  UpstreamClient                       GitRunner
 (retries, limits,                (sanitized git process)
  guarded redirects)
```

```text
lib/
├── pub_relay.dart          # public API: PubRelayServer, RelayConfig, BlobStore, stats
└── src/
    ├── config/             # YAML model, loader with path-precise validation, units
    ├── server/             # HTTP dispatch, routing, client auth, public URL, responses
    ├── pub/                # Pub API paths, listings and URL rewriting, semver
    ├── upstream/           # hosted upstream client: retries, timeouts, redirects
    ├── cache/              # BlobStore (filesystem), metadata and archive caches, cache admin and lock
    ├── git/                # git runner, mirrors, smart-HTTP, git views, archive builder
    ├── stats/              # counters, latency histograms, Prometheus format
    ├── cli/                # serve, config, dashboard, stats, health, setup-client, cache, service, update
    ├── dashboard/          # the dashboard and the configuration wizard (on omnytui)
    ├── update/             # installation detection, latest version, service targets
    └── util/               # in-flight dedup, semaphore, redactor, IP networks, home dir, env file
```

## Contents

- [Quick start](#quick-start)
- [Configuration examples](#configuration-examples)
- [Installation](#installation)
- [Running the server](#running-the-server)
- [Creating and editing the configuration](#creating-and-editing-the-configuration)
  ([the wizard](#the-wizard))
- [Dashboard](#dashboard)
- [Run as a service](#run-as-a-service)
- [Update](#update)
- [Configuring Dart and Flutter clients](#configuring-dart-and-flutter-clients)
- [`PUB_HOSTED_URL` vs explicit `hosted:` dependencies](#pub_hosted_url-vs-explicit-hosted-dependencies)
- [Multiple repositories and OnePub](#multiple-repositories-and-onepub)
- [Git repositories (GitHub, GitLab, …)](#git-repositories-github-gitlab-)
- [Git repositories as hosted packages](#git-repositories-as-hosted-packages)
- [Configuration reference](#configuration-reference)
- [Caching behaviour](#caching-behaviour)
  ([how it is stored](#how-the-cache-is-stored),
  [managing it](#managing-the-cache))
- [Authentication and security](#authentication-and-security)
  ([secure by default](#secure-by-default))
- [GitHub Actions and other CI](#github-actions-and-other-ci)
- [Monitoring](#monitoring)
- [Troubleshooting](#troubleshooting)
- [Embedding](#embedding)
- [How it works](#how-it-works)
- [Roadmap](#roadmap)
- [Running the example and tests](#running-the-example-and-tests)

## Quick start

```bash
dart pub global activate pub_relay
pub_relay serve --port 8080
```

Then, in another shell:

```bash
export PUB_HOSTED_URL=http://localhost:8080
dart pub get          # or: flutter pub get
pub_relay stats       # hits, misses, bandwidth saved
```

Without a configuration file the relay serves pub.dev only, with sensible
defaults, and caches in `~/.pub_relay/cache`. To configure it, put a
`pub_relay.yaml` in `~/.pub_relay/` (`%USERPROFILE%\pub_relay\` on Windows).
See [Where the configuration and cache live](#where-the-configuration-and-cache-live).

## Configuration examples

Each case shows the relay's `pub_relay.yaml`, a project's `pubspec.yaml`,
and the client side. Secrets always come from environment variables (or
files), never from the YAML itself.

Examples that leave out `server:` listen on `127.0.0.1`, this machine only.
To serve other machines, add a `server.host` (and usually a `public_url`)
plus `auth.tokens`, as in examples 1 and 7: a relay others can reach
refuses to start without a token (see [Secure by default](#secure-by-default)).

### 1. Cache pub.dev for CI

On one machine, this needs no file at all: `pub_relay` serves pub.dev on
`127.0.0.1:8080`. Shared with CI runners, the relay listens on the network,
and a relay others can reach needs a token (see
[Secure by default](#secure-by-default)):

```yaml
# ~/.pub_relay/pub_relay.yaml
server:
  host: 0.0.0.0
  port: 8080
  public_url: https://pub-relay.example.com
cache:
  directory: /var/cache/pub_relay
auth:
  tokens:
    - name: ci
      token_env: PUB_RELAY_CI_TOKEN
```

```yaml
# pubspec.yaml: unchanged
dependencies:
  http: ^1.2.0
```

```sh
export PUB_HOSTED_URL=https://pub-relay.example.com
dart pub token add https://pub-relay.example.com --env-var PUB_RELAY_CI_TOKEN
dart pub get
```

### 2. pub.dev plus OnePub

pub.dev stays on `/`, and OnePub gets its own prefix. The relay holds a
OnePub CI token, so clients never see it. On a machine with an `onepub
login`, replace `url` and `token_env` with `token_from: onepub` (see
[below](#use-the-onepub-login-of-the-machine)).

```yaml
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: onepub
    url: https://onepub.dev/api/your-org-id/
    auth:
      token_env: ONEPUB_TOKEN
    cache:
      metadata_ttl: 2m
routes:
  - prefix: /onepub/
    upstream: onepub
```

```yaml
dependencies:
  http: ^1.2.0                     # pub.dev, via PUB_HOSTED_URL
  message_hub:
    hosted: https://pub-relay.example.com/onepub/
    version: ^2.0.1
```

```sh
export PUB_HOSTED_URL=https://pub-relay.example.com
dart pub get
```

### 3. A private hosted repository, per-user access (passthrough)

Each developer or CI job uses their own token for the private repository.
The relay forwards it, checks access upstream for each credential, and still
shares the cache.

```yaml
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: internal
    url: https://pub.internal.example.com/
    allowed_hosts: [artifacts.internal.example.com]   # where its archives live
    auth:
      mode: passthrough
      auth_cache_ttl: 60s
routes:
  - prefix: /internal/
    upstream: internal
```

```yaml
dependencies:
  billing_client:
    hosted: https://pub-relay.example.com/internal/
    version: ^3.0.0
```

```sh
# The token for the private repository, stored for the relay prefix:
dart pub token add https://pub-relay.example.com/internal/ --env-var INTERNAL_PUB_TOKEN
```

### 4. `git:` dependencies from GitHub (private repositories)

The pubspecs and lockfiles keep the original GitHub URLs. git redirects them
to the relay, which mirrors the allowlisted repositories with its own GitHub
token.

```yaml
git:
  sources:
    - id: github
      url: https://github.com/
      repositories: [acme/*, acme-labs/build_tools]
      auth:
        token_env: GITHUB_TOKEN        # fine-grained PAT, read-only contents
      branch_ttl: 1m
      tag_policy: follow
auth:
  tokens:
    - name: ci
      token_env: PUB_RELAY_CI_TOKEN
```

```yaml
dependencies:
  acme_utils:
    git:
      url: https://github.com/acme/acme_utils.git
      ref: v1.4.0
  build_tools:
    git:
      url: git@github.com:acme-labs/build_tools.git   # ssh URLs work too
      ref: main
```

```sh
export PUB_RELAY_TOKEN=...            # the relay's "ci" token
pub_relay setup-client --url https://pub-relay.example.com
dart pub get
```

### 5. GitHub repositories as hosted packages, on the default route

This is the OnePub experience backed by GitHub: tags become versions, and
`main` becomes prerelease snapshots. Your package names (`acme_*`) come from
GitHub and are never looked up on pub.dev; everything else comes from
pub.dev, all through one URL.

```yaml
git:
  sources:
    - id: github
      url: https://github.com/
      repositories: [acme/*]
      auth:
        token_env: GITHUB_TOKEN
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: acme-packages
    git:
      source: github
      convention:                       # acme_foo lives in github.com/acme/acme_foo
        repository: "acme/{{package}}"
        names: ["acme_*"]
      tag_pattern: "v{{version}}"
      snapshot_branches: [main]
routes:
  - prefix: /
    upstreams: [acme-packages, pub-dev]
auth:
  tokens:
    - name: ci
      token_env: PUB_RELAY_CI_TOKEN
```

```yaml
dependencies:
  acme_core: ^1.4.0          # tag v1.4.x of github.com/acme/acme_core
  acme_ui: ^2.1.0-dev        # also accepts snapshots of main
  http: ^1.2.0               # pub.dev
```

```sh
export PUB_HOSTED_URL=https://pub-relay.example.com
dart pub token add https://pub-relay.example.com --env-var PUB_RELAY_TOKEN
dart pub get
```

Releasing is just `git tag v1.5.0 && git push --tags`. The version appears
within `metadata_ttl`.

### 6. A monorepo, OnePub-style prefix

Several packages live in one repository, each with its own tag pattern,
served on a separate prefix.

```yaml
git:
  sources:
    - id: github
      url: https://github.com/
      repositories: [acme/flutter-monorepo]
      auth:
        token_env: GITHUB_TOKEN
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: acme
    git:
      source: github
      packages:
        acme_ui:
          repository: acme/flutter-monorepo
          path: packages/acme_ui
          tag_pattern: "acme_ui-v{{version}}"
        acme_theme:
          repository: acme/flutter-monorepo
          path: packages/acme_theme
          tag_pattern: "acme_theme-v{{version}}"
routes:
  - prefix: /acme/
    upstream: acme
```

```yaml
dependencies:
  acme_ui:
    hosted: https://pub-relay.example.com/acme/
    version: ^2.0.0
```

```sh
git tag acme_ui-v2.0.0 && git push --tags      # publishes acme_ui 2.0.0
```

### 7. A locked-down shared relay behind a reverse proxy

TLS terminates at the proxy. Tokens are scoped, stats need an admin token,
and only internal networks may connect.

```yaml
server:
  host: 127.0.0.1
  port: 8080
  public_url: https://pub-relay.example.com
  trust_proxy_headers: true      # the proxy sets X-Forwarded-*
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: onepub
    url: https://onepub.dev/api/your-org-id/
    auth:
      token_env: ONEPUB_TOKEN
auth:
  required: true
  tokens:
    - name: ci
      token_env: PUB_RELAY_CI_TOKEN
    - name: contractors
      token_file: /run/secrets/contractor_token
      upstreams: [pub-dev]         # no access to the OnePub route
    - name: ops
      token_env: PUB_RELAY_ADMIN_TOKEN
      admin: true
security:
  allowed_networks: [10.0.0.0/8, 192.168.0.0/16]
  stats_require_admin: true
```

```sh
dart pub token add https://pub-relay.example.com --env-var PUB_RELAY_TOKEN
pub_relay stats --url https://pub-relay.example.com --token "$PUB_RELAY_ADMIN_TOKEN"
```

### 8. A throwaway relay inside one CI job

No server to run: start the relay in the job and persist its cache with the
CI cache. See [Relay inside the job](#relay-inside-the-job).

```sh
pub_relay serve --host 127.0.0.1 --port 8080 --cache-dir ~/.pub_relay_cache &
export PUB_HOSTED_URL=http://127.0.0.1:8080
dart pub get
```

## Installation

You can install `pub_relay` in any of these ways:

- **As a global tool:**

  ```bash
  dart pub global activate pub_relay
  pub_relay --version
  ```

- **From a checkout:**

  ```bash
  dart pub get
  dart run pub_relay --help
  ```

- **As a native executable.** This is recommended for servers, because it
  starts fast and needs no Dart SDK at runtime:

  ```bash
  dart compile exe bin/pub_relay.dart -o pub_relay
  ./pub_relay serve -c pub_relay.yaml
  ```

- **In a container:**

  ```dockerfile
  FROM dart:stable AS build
  WORKDIR /src
  COPY . .
  RUN dart pub get && dart compile exe bin/pub_relay.dart -o /pub_relay

  FROM scratch
  COPY --from=build /runtime/ /
  COPY --from=build /pub_relay /pub_relay
  EXPOSE 8080
  VOLUME /cache
  # 0.0.0.0: inside a container, 127.0.0.1 can't be reached from outside.
  ENTRYPOINT ["/pub_relay", "serve", "--host", "0.0.0.0", "--cache-dir", "/cache"]
  ```

  Listening on `0.0.0.0` makes the relay reachable by others, so the
  configuration needs `auth.tokens` (see
  [Secure by default](#secure-by-default)). Then run it:

  ```bash
  docker run -d -p 8080:8080 -v pub-relay-cache:/cache \
    -v $PWD/pub_relay.yaml:/pub_relay.yaml \
    -e ONEPUB_TOKEN -e PUB_RELAY_CI_TOKEN pub-relay -c /pub_relay.yaml
  ```

## Running the server

```text
pub_relay serve [options]          (also the default: `pub_relay [options]`)

-c, --config=<path>       YAML configuration file (see "Where the configuration
                          and cache live" below).
    --host=<address>      Address to listen on (overrides server.host).
-p, --port=<port>         Port to listen on (overrides server.port).
    --cache-dir=<path>    Cache directory (overrides cache.directory).
    --public-url=<url>    URL clients use to reach the relay (overrides server.public_url).
    --log-level=<level>   all, debug, info, warning, error, off.
    --log-file=<path>     Append the banner and logs to this file instead of
                          stdout/stderr (rotated to <path>.1 past 10 MiB).
```

### Where the configuration and cache live

The relay has a home directory:

| Platform | pub_relay home |
|---|---|
| macOS, Linux | `~/.pub_relay/` |
| Windows | `%USERPROFILE%\pub_relay\` |

Set `PUB_RELAY_HOME` to use another directory. This is handy for a service
account, for example `PUB_RELAY_HOME=/var/lib/pub_relay`.

- On Windows the home is always under `USERPROFILE`, even when `HOME` is set
  (as it is in Git Bash or MSYS).
- When `HOME` is not set, as for a systemd system unit, the home directory
  comes from the password database. It is used only if it exists and is not
  a placeholder such as `/nonexistent`. Otherwise there is no pub_relay home,
  and the cache defaults to `./.pub_relay_cache`.

The relay uses the first configuration file it finds, in this order:

1. `--config <path>`
2. `$PUB_RELAY_CONFIG`
3. `./pub_relay.yaml` in the current directory
4. `<pub_relay home>/pub_relay.yaml`. This is the **default location**.
5. None: built-in defaults that relay pub.dev only.

The cache directory is chosen like this:

- `--cache-dir` always wins, then `cache.directory` from the file. Relative
  paths resolve against the file's directory.
- If neither is set, the cache is **`<pub_relay home>/cache`** when the
  configuration comes from the home directory, or when there is none at all.
  A relay started from any working directory, for example by a service
  manager, therefore always uses the same cache.
- A configuration file found elsewhere (cases 1–3) that sets no
  `cache.directory` keeps its cache in `.pub_relay_cache` next to the file.

A typical server setup:

```text
~/.pub_relay/
├── pub_relay.yaml      # configuration
├── pub_relay.env       # secrets for token_env (chmod 600), optional
├── secrets/            # token_file targets (chmod 700)
└── cache/              # created automatically
```

The startup banner and `config check` both print which configuration was
used (`Config: ~/.pub_relay/pub_relay.yaml (default location)`), and
`pub_relay config path` shows the whole lookup order.

### Secrets in `pub_relay.env`

At startup every command reads `<pub_relay home>/pub_relay.env`, when it
exists, and adds its variables to the environment. This is how a relay that
inherits no shell environment, such as an OS service, gets the secrets that
`token_env:` names.

```sh
# ~/.pub_relay/pub_relay.env (chmod 600)
ONEPUB_TOKEN=…
export GITHUB_TOKEN="…"
```

- The format is one `NAME=value` per line. An `export ` prefix and one pair
  of surrounding quotes are allowed.
- Lines starting with `#` are comments. Nothing else is interpreted: no
  `$VAR` expansion and no inline comments, so a token may contain any
  character.
- A variable set in the real environment wins over the file.
- Only variable names are ever printed (by the banner, `config check` and
  `service info`). A malformed line is reported by its line number only.
- `pub_relay service install --env NAME` writes the file for you (see
  [Run as a service](#run-as-a-service)).

Other commands:

| Command | Purpose |
|---|---|
| `pub_relay config check -c pub_relay.yaml` | Validate a configuration, including that token environment variables and files exist, and print a summary. Exit code 78 on errors. The other `config` subcommands are in [Creating and editing the configuration](#creating-and-editing-the-configuration). |
| `pub_relay dashboard` | A full-screen view of the running relay, its cache, its service and its configuration. See [Dashboard](#dashboard). |
| `pub_relay stats [--url URL] [--token T] [--json]` | Print statistics of a running relay. `--url` defaults to `$PUB_RELAY_URL` or `http://127.0.0.1:8080/`, `--token` to `$PUB_RELAY_TOKEN`. |
| `pub_relay health [--url URL]` | Exit 0 if a running relay is healthy, non-zero otherwise. Use it as a container or CI health check. |

At startup the relay prints its routes and the `PUB_HOSTED_URL` to use:

```text
pub_relay 3.0.1
  Config:      /home/relay/.pub_relay/pub_relay.yaml (default location)
  Listening:   http://0.0.0.0:8080/
  Public URL:  https://pub-relay.example.com/
  Cache:       /var/cache/pub_relay
  Client auth: required, 3 token(s)
  Routes:
    /           → pub-dev  https://pub.dev/  (anonymous, metadata TTL 10m)
    /onepub/    → onepub  https://onepub.dev/api/your-org-id/  (token from env:ONEPUB_TOKEN, metadata TTL 2m)
  Cached:      1834 file(s), 412 MiB

Point clients at it with:
  export PUB_HOSTED_URL=https://pub-relay.example.com
```

It stops gracefully on Ctrl+C or `SIGTERM`: requests already in progress
finish first.

## Creating and editing the configuration

`pub_relay config` finds, creates, checks and edits the configuration file.
Every subcommand works on the file the relay would use (see
[Where the configuration and cache live](#where-the-configuration-and-cache-live)),
or on another one given with `-c <path>`.

| Command | What it does |
|---|---|
| `pub_relay config path` | Shows the lookup order, which file is used and why, and the cache and env file that go with it. |
| `pub_relay config init` | Writes a commented starter file: pub.dev, plus each `--upstream id=url` served at `/<id>/`. Also takes `--host`, `--port`, `--cache-dir` and `--public-url`. An existing file is only replaced with `--force`, and is kept as `<file>.bak`. |
| `pub_relay config wizard` | Creates or edits the file in full-screen forms. See [The wizard](#the-wizard). |
| `pub_relay config edit` | Opens the file in `$VISUAL` or `$EDITOR` (notepad on Windows, vi elsewhere), creating it from the starter if missing. It is checked when the editor exits, and you are offered another round if it is invalid. |
| `pub_relay config show` | Prints the summary the banner shows, without reading any token, so it works before the tokens are set up. `--raw` prints the file itself. |
| `pub_relay config check` | Validates the file, including that every token variable and file exists, and prints the summary. Exit code 78 on errors. Use it in CI and before restarting a service. |

```sh
pub_relay config init --port 8888 \
  --upstream onepub=https://onepub.dev/api/your-org-id/
pub_relay config wizard        # fill in the rest
pub_relay config check
```

### The wizard

`pub_relay config wizard` edits every part of the configuration in forms:
the server, the cache, logging, client tokens, upstreams (hosted, or git
packages with their package list), routes, git sources and security.

- **New file.** The wizard walks through the sections in order, starting
  from the starter configuration.
- **Existing file.** A menu lists each section with a one-line summary.
  Changes are written with [`yaml_edit`](https://pub.dev/packages/yaml_edit),
  so your comments and the layout of everything you did not touch are kept.
- **Advanced settings.** Common settings are shown by default. Press `A` in
  the menu for the rest: timeouts, retries, per-upstream cache policies,
  size limits and so on. A setting that is already in the file is always
  shown.
- **Defaults.** A blank field, or `(default)`, removes the key, so the
  built-in default applies. Each field's help line names that default.
- **Suggestions.** An empty field shows a suggested value, dimmed: the
  built-in default, or one worked out from the rest of the file (pub.dev's
  URL for a `pub-dev` upstream, `/<id>/` for a new route, a git host's URL
  and username, `<owner>/<package>` for a git package, this machine's
  networks…). Press `→` to fill it in; a field left blank stays unset.
- **Tokens are never written into the file.** An upstream's or git source's
  token comes from an environment variable, a file, or (hosted upstreams)
  `onepub login` / `dart pub token add`. Pick the source with `Space` or
  `←→`.
- **Suggested names.** The empty "Var / file" field shows a suggestion that
  follows the name (or id) and the source you pick. Press `→` to fill it in
  (a generated token left blank takes it too): `PUB_RELAY_TOKEN_<NAME>` or
  `tokens/client-<name>.token` for a client token,
  `PUB_RELAY_UPSTREAM_<ID>_TOKEN`
  or `tokens/upstream-<id>.token` for an upstream, and
  `PUB_RELAY_GIT_<ID>_TOKEN` or `tokens/git-<id>.token` for a git source.
  Token files go in the pub_relay home, or beside the config when there is
  none.
- **Client tokens can be generated.** A new client token starts on
  `generate → env var`. 64 random hex digits go either into `pub_relay.env`
  or into a private token file. The token is never shown, and it is written
  only when you save.
- **Secure by default.** When you make the relay reachable by others (any
  host other than loopback, a trusted proxy, or a public URL), the wizard
  offers to generate a client token at once.
- **Consistency.** Adding an upstream offers it a `/<id>/` route. Renaming
  one updates the routes, `default_upstream` and token scopes that name it.
  Removing one removes them too.
- **Review and save** (`s`). The file is validated first; problems keep it
  from being saved. Then you see the summary, any warnings (such as a token
  variable that is not set yet), the generated tokens, and a diff of the
  file. After you confirm, the old file is kept as `<file>.bak`.

Keys: `↑↓` move, `Enter` opens or edits, `a` adds, `x` removes, `p` lists a
git view's packages, `Esc` goes back, `q` quits. In a form, `Tab`/`↑↓` move
between fields, `Space` or `←→` change a choice, `→` in an empty field fills
in its suggestion, `End` jumps to Submit and `Esc` cancels.

## Dashboard

`pub_relay dashboard` is a full-screen view of the relay and the machine it
runs on, with four tabs (`1`-`4` or `Tab` to switch, `q` to quit):

| Tab | Shows | Keys |
|---|---|---|
| **Relay** | Health, version and uptime, routes, and live statistics: requests, cache hit rate, bytes served and downloaded, errors, per upstream and per git source. Refreshes every 2 seconds (`--interval`). An unreachable relay is shown as such, and the tab keeps retrying. | `↑↓` scroll, `r` refresh |
| **Cache** | The cache on disk, per upstream: packages, archives and size. `Enter` lists an upstream's archives, with their last-served time. | `v` verify, `x` remove an archive, `p` prune (a form, dry run by default), `c` clean (lists what it would delete first) |
| **Service** | `service status` and `service info`. | `s` start, `S` stop, `R` restart, `l` log, `i` install |
| **Config** | `config path` and `config check`. | `w` the [wizard](#the-wizard), `e` your editor, `c` check again |

```sh
pub_relay dashboard                       # the relay of the default config
pub_relay dashboard -c relay.yaml         # another configuration
pub_relay dashboard --url https://pub-relay.example.com/ --token "$ADMIN_TOKEN"
```

The relay watched is the one the configuration describes: its `public_url`,
else its listen address. `--url` (or `$PUB_RELAY_URL`) overrides that.
Statistics that need an admin token
(`security.stats_require_admin`) take `--token` or `$PUB_RELAY_TOKEN`.

Cache and service actions run the same commands as `pub_relay cache …` and
`pub_relay service …`, with the same locking and messages. The dashboard
is built on [omnytui](https://pub.dev/packages/omnytui).

## Run as a service

Install the relay as a native OS service so that it starts at boot or login
and is restarted on failure. That is systemd on Linux, launchd on macOS, and
Task Scheduler on Windows. This wraps
[`dart_service_manager`](https://pub.dev/packages/dart_service_manager).
`service install` takes the same options as `serve`, and records them in the
service.

```sh
# Install and start it, for the current user (no elevated privileges),
# serving this machine:
pub_relay service install --port 8080

# Serving the network: 0.0.0.0 needs a client token (auth.tokens with
# token_env: PUB_RELAY_CI_TOKEN in the config); --env stores its value.
pub_relay service install --host 0.0.0.0 --env PUB_RELAY_CI_TOKEN

# With secrets: copy $ONEPUB_TOKEN into the service's pub_relay.env.
pub_relay service install -c ~/relay/pub_relay.yaml --env ONEPUB_TOKEN

# Machine-wide, starting at boot (home /var/lib/pub_relay). sudo clears the
# environment, so keep the variables --env reads:
sudo --preserve-env=ONEPUB_TOKEN pub_relay service install --system \
  -c /etc/pub_relay.yaml --env ONEPUB_TOKEN

# See what would be installed, without touching the system:
pub_relay service install --port 8080 --dry-run

# Lifecycle:
pub_relay service status
pub_relay service info          # options, command, env file names, definition
pub_relay service stop
pub_relay service start
pub_relay service restart
pub_relay service reinstall     # onto this pub_relay, e.g. after an upgrade
pub_relay service reconfigure --port 9090   # other options are kept
pub_relay service uninstall
```

- **Checked before installing.** The configuration is resolved and validated
  against what the service will see:
  - its home directory
  - the variables in its `pub_relay.env`
  - the `--env` captures

  Your shell's other variables are not visible to a service. A `token_env`
  that only your shell sets therefore fails at install time, with a hint to
  add `--env NAME`.
- **Paths are recorded as absolute paths.** The configuration file that was
  found (`--config`, `$PUB_RELAY_CONFIG`, `./pub_relay.yaml` or the home
  one) is written into the service command as an absolute `--config`, and so
  is `--cache-dir`. A service runs from a working directory of the service
  manager's choosing.
- **Secrets stay out of the definition.**
  - The service definition (the plist, unit or task) carries only
    `PUB_RELAY_HOME`.
  - `--env NAME` copies the variable's current value into
    `<home>/pub_relay.env`, which only its owner can read. On POSIX that is
    mode 600. On Windows the inherited access rules are removed, leaving the
    owner, SYSTEM and Administrators. The value is never passed on the
    command line.
  - `uninstall` keeps that file and tells you where it is.
- **Scope.**
  - By default it is installed for the current user, with your pub_relay
    home.
  - `--system` installs it machine-wide, which needs `sudo` or
    Administrator. Its home is then `/var/lib/pub_relay`
    (`%ProgramData%\pub_relay` on Windows).
  - `--data-dir` picks another home in either scope.
- **Health.** After starting, `install` waits up to 15 seconds (`--wait`)
  for `/-/health` to report `ok`. A slow start is a warning, not an error.
- **Changing options.**
  - `service reconfigure [options]` changes only the options you give and
    keeps the recorded ones, along with the service's scope and home. A
    running service is restarted with them; a stopped one stays stopped.
  - `service reinstall [options]` does the same and also re-points the
    service at the running `pub_relay` executable. With `--env NAME` it
    stores the secret and keeps everything else.
  - `service install --force [options]` removes the installed service and
    installs a new one from the options given. This is also how a service
    moves between user and system scope; `reconfigure` and `reinstall`
    refuse to change the scope.
- **A system service is managed with sudo.** It is recorded in root's
  service registry, so run the `service` commands with `sudo` for it.
  Without sudo they say so, rather than reporting it as not installed.
- **Logs.**
  - On Linux they go to the journal (`journalctl --user -u
    dart_pub_relay_relay`, or without `--user` for a system service).
  - On macOS launchd keeps no output, so the service writes
    `<home>/logs/pub_relay.log` (`serve --log-file`). That includes a
    configuration that keeps it from starting.
  - On Windows the Task Scheduler backend writes its own log.
  - `service info` shows where the logs are.
- **Windows runs a private copy.** Windows locks the program a task runs,
  and with `dart pub global activate` that is a pub cache snapshot.
  `service install` therefore copies the runtime under the service
  manager's directory, so `dart pub global activate` can still upgrade
  pub_relay. `service reinstall` (or `pub_relay update`) then moves the
  service to the new version.

## Update

```sh
pub_relay update            # the latest version, and the service
pub_relay update --check    # only report what is installed and what is new
pub_relay update --to 1.1.0
pub_relay update --dry-run  # print what would run
```

`update` works out how pub_relay was installed, then updates it the same
way:
- the tool: `dart pub global activate` or `dart install`
- the source: pub.dev, another hosted repository, git or a local path

It then refreshes the installed service, so the service runs the new
version. A service that was running is restarted; a stopped one stays
stopped.

- **A system service needs administrator rights.** Unless `update` already
  runs as root or Administrator, it asks for them: `sudo` on Linux and
  macOS, the UAC prompt on Windows.
  - With `--no-elevate`, or where it cannot ask (no terminal), it prints the
    command to run as administrator instead.
  - Do not run `sudo pub_relay update` yourself: that would update your
    installation as root.
- **`--no-service`** updates only the CLI. It prints how to refresh the
  service later (`pub_relay service reinstall`).
- **Not every copy can update itself.** A pub_relay run from a source
  checkout (`dart run`) or compiled by hand is not an installation `update`
  can change. It says so and changes nothing.

## Configuring Dart and Flutter clients

Set `PUB_HOSTED_URL` to the relay's URL, without a trailing slash:

```bash
export PUB_HOSTED_URL=https://pub-relay.example.com
dart pub get
flutter pub get
```

Projects that use the default repository (plain `foo: ^1.0.0` dependencies)
need no change to their `pubspec.yaml`. pub sends every metadata request to
the relay, and the relay rewrites archive URLs so that downloads go through
it as well.

If the relay requires a token (see [Authentication](#authentication-and-security)):

```bash
dart pub token add https://pub-relay.example.com
# or, non-interactively (CI):
dart pub token add https://pub-relay.example.com --env-var PUB_RELAY_TOKEN
```

> Dart refuses to send tokens over plain `http` to hosts other than
> `localhost`, so serve an authenticated relay over `https`. Put it behind a
> TLS-terminating reverse proxy and set `server.public_url` or
> `trust_proxy_headers`.

## `PUB_HOSTED_URL` vs explicit `hosted:` dependencies

These behave differently, and this is the most common source of confusion:

| Dependency form | Where pub sends requests | Effect of `PUB_HOSTED_URL` |
|---|---|---|
| `foo: ^1.0.0` (default repository) | `$PUB_HOSTED_URL`, or pub.dev | **Redirected to the relay.** |
| `foo: {hosted: https://onepub.dev/api/xyz/, version: ^1.0.0}` | Exactly the URL written in `hosted:` | **None.** pub never rewrites an explicit hosted URL. |

So an explicit hosted dependency only goes through the relay if its `hosted:`
URL points at the relay. Each non-default upstream has a path prefix on the
relay (`/<id>/` by default, or the one you set under `routes:`). Use the relay
URL plus that prefix:

```yaml
dependencies:
  # Before: straight to OnePub
  # message_hub:
  #   hosted: https://onepub.dev/api/your-org-id/
  #   version: ^2.0.1

  # After: through the relay's /onepub/ route
  message_hub:
    hosted: https://pub-relay.example.com/onepub/
    version: ^2.0.1
```

Things to keep in mind:

- The relay's `/onepub/` route forwards to the OnePub URL in its
  configuration, and the cache key includes the upstream id, so the switch is
  safe.
- A `hosted:` URL is part of the package's identity for pub. Changing it
  changes `pubspec.lock`, and pub treats `message_hub` from the relay and from
  OnePub as different sources. Switch all of a project's references at once.
- A developer machine without access to the relay can still reach OnePub
  directly if you keep two variants of the pubspec. A more common setup is to
  make the relay reachable from developer machines too.

## Multiple repositories and OnePub

Each upstream has:

- a unique `id`, used for the cache namespace and in statistics
- a base `url`
- optional authentication
- its own cache policy, timeouts, retry policy and connection limit

Routes map path prefixes to upstreams; the longest matching prefix wins. The
`/` route belongs to the default upstream (pub.dev unless you choose
otherwise).

```yaml
default_upstream: pub-dev

upstreams:
  - id: pub-dev
    url: https://pub.dev

  - id: onepub
    url: https://onepub.dev/api/your-org-id/   # your org's hosted URL
    auth:
      mode: token
      token_env: ONEPUB_TOKEN                 # a OnePub CI/service token
    cache:
      metadata_ttl: 2m

routes:            # optional; without it, non-default upstreams get /<id>/
  - prefix: /onepub/
    upstream: onepub
```

**OnePub specifics:**

1. Find your organization's hosted URL, for example with `onepub export` or
   in the OnePub web UI. It looks like `https://onepub.dev/api/<org-id>/`.
2. Create a CI token, and give it to the relay through an environment variable
   or a file (`token_env` / `token_file`). In `token` mode every client allowed
   on the `/onepub/` route shares the relay's access, so protect the route with
   [relay tokens](#authentication-and-security) and token scopes. If each
   developer should keep their own OnePub permissions, use
   `mode: passthrough`.
3. Change the `hosted:` URLs of OnePub dependencies to
   `https://<relay>/onepub/` (see above).

### Use the `onepub login` of the machine

On a machine where someone ran `onepub login`, the relay can use that login
instead of a token of its own:

```yaml
upstreams:
  - id: onepub
    auth:
      token_from: onepub     # url and token from `onepub login`
```

- **What `onepub login` leaves:**
  - `~/.onepub/onepub.yaml` (`$ONEPUB_PATH` when set) records the OnePub
    server and the organisation, but no token.
  - The token goes into pub's token store, exactly as `dart pub token add`
    would. That store is `pub-tokens.json` in Dart's configuration
    directory: `~/Library/Application Support/dart` on macOS,
    `~/.config/dart` (or `$XDG_CONFIG_HOME/dart`) on Linux, and
    `%APPDATA%\dart` on Windows.
- **What the relay reads.**
  - With `token_from: onepub` it reads both files.
  - When `url` is left out, the url is the logged-in organisation's
    `https://onepub.dev/api/<org-id>/`, so the organisation id never appears
    in the configuration.
  - With a `url`, the token stored for that url is used.
- **`token_from: dart_pub`** reads the token `dart pub token add <url>`
  stored for the upstream's `url`, for any hosted repository. A credential
  stored as an environment variable (`dart pub token add --env-var`) is read
  from that variable.
- **When it is read.** The token is read when the relay starts, never
  copied, and redacted from logs like every other secret. After a new
  `onepub login`, restart the relay (`pub_relay service restart`).
- **Another organisation.** With the url left out, logging into another
  organisation changes the upstream's url. The relay then refuses to start
  rather than mix the two organisations' cached packages. Give the upstream a
  new `id` (one cache per organisation), or delete its directory in the
  cache.
- **As a service.** A user service (`pub_relay service install`) is given
  the installing user's `HOME`, `XDG_CONFIG_HOME`, `APPDATA` and
  `ONEPUB_PATH`, so it finds the same login. A service installed by 1.1.0
  gets them at its next `pub_relay service reinstall` or `pub_relay update`.
  A `--system` service runs as root, which has no `onepub login`; use
  `token_env` or `token_file` there.

A complete example with pub.dev, OnePub and a private repository using
passthrough is in [`example/pub_relay.yaml`](example/pub_relay.yaml).

## Git repositories (GitHub, GitLab, …)

`dart pub` fetches `git:` dependencies with the `git` command: it runs
`git clone --mirror` and `git fetch`. pub_relay mirrors allowlisted
repositories and serves them over git's smart-HTTP protocol, read-only,
under `/git/<host>/<owner>/<repo>`.

Clients redirect repositories with git's `insteadOf`, the git equivalent of
`PUB_HOSTED_URL`. **pubspecs and `pubspec.lock` don't change**: the lockfile
keeps the original URL, and git rewrites it below pub.

```yaml
git:
  sources:
    - id: github-acme
      url: https://github.com/
      repositories:            # allowlist: org/*, org/repo, group/** (nested)
        - acme/*
        - acme-labs/build_tools
      auth:
        mode: token            # none | token | passthrough
        token_env: GITHUB_TOKEN
        username: x-access-token   # GitHub; GitLab uses oauth2
      branch_ttl: 1m
      tag_ttl: 1d
      tag_policy: follow       # follow | pin
      stale_if_error: 0s
```

On the client (a CI runner):

```bash
git config --global url."https://relay.example.com/git/github.com/acme/".insteadOf "https://github.com/acme/"
git config --global url."https://relay.example.com/git/github.com/acme/".insteadOf "git@github.com:acme/"
```

Or let the relay configure it: `pub_relay setup-client` (see
[GitHub Actions](#github-actions-and-other-ci)).

**How the cache treats git content:**

| Content | Mutability | Relay behaviour |
|---|---|---|
| Commits | immutable | Kept forever. Every commit a client received is pinned (`refs/pub-relay/keep/<sha>`), so a force-push or deleted tag upstream never breaks a lockfile. |
| Branches | change at any time | Served from the mirror for `branch_ttl` (default `1m`). Then one cheap `git ls-remote` compares refs, and `git fetch` runs only if something changed. Only new objects are transferred. |
| Tags | normally fixed, but can be moved or deleted | Compared on every revalidation. With `tag_policy: follow` (the default) a moved or deleted tag is mirrored, logged, and counted in `tag_changes`. `pin` keeps serving the first-seen commit. |

Other behaviour:

- Concurrent requests for one repository share one `ls-remote` or `fetch`.
- If the host is down, the mirror is served only within `stale_if_error`.
  Otherwise the client gets a `502`.
- Repositories outside the allowlist get `404`, and pushes get `403`.

**Requirements and security:**

- The relay host needs `git` 2.31 or newer. The relay refuses to start when
  git sources are configured but git is missing.
- git runs with an isolated environment: no user or system git config, no
  prompts, https only, and no redirects to other hosts.
- Upstream credentials reach git through environment-based configuration,
  never on the command line, where `ps` would show them.
- Mirrors live in `<cache>/.git-mirrors/`.

**Client authentication:** the relay accepts its token as
`Authorization: Bearer <token>` (set with `http.extraHeader`), or as the
password of Basic credentials. git credential helpers send Basic. Without
credentials, the relay answers `401` with a Basic challenge, so git asks its
credential helper.

**Passthrough:** with `mode: passthrough`, each client's own credential is
forwarded and checked upstream (cached for `auth_cache_ttl`). Access fails
closed when the host is unreachable.

## Git repositories as hosted packages

A **git view** serves git repositories as a Hosted Pub repository, like
OnePub but backed by GitHub or another git host. Tags become package versions,
so pubspecs use plain version constraints instead of `git:` dependencies, and
`dart pub token add` with the relay token is the only setup.

```yaml
upstreams:
  - id: pub-dev
    url: https://pub.dev
  - id: acme-packages
    git:
      source: github-acme            # a git.sources id: credentials + mirrors
      tag_pattern: "v{{version}}"    # default tag → version rule
      packages:                      # explicit list
        acme_core: acme/acme_core
        acme_ui:                     # a package inside a monorepo
          repository: acme/flutter-monorepo
          path: packages/acme_ui
          tag_pattern: "acme_ui-v{{version}}"
          snapshot_branches: [main]
      convention:                    # optional: one package per repository
        repository: "acme/{{package}}"
        names: ["acme_*"]
      snapshot_branches: []          # default for packages (e.g. [main])
      snapshot_retention: 30d
      metadata_ttl: 1m

routes:
  - prefix: /                        # merged: owned names from git, the rest from pub.dev
    upstreams: [acme-packages, pub-dev]
  - prefix: /acme/                   # or a separate, OnePub-style prefix
    upstream: acme-packages
```

**pubspecs:**

```yaml
# Merged default route: only PUB_HOSTED_URL is needed, also for dependencies
# between your own packages.
dependencies:
  acme_core: ^1.4.0          # tag v1.4.x of github.com/acme/acme_core
  acme_ui: ^2.0.0-dev        # also matches main snapshots (prereleases)
  http: ^1.2.0               # pub.dev

# Separate prefix (OnePub-style).
dependencies:
  acme_core:
    hosted: https://relay.example.com/acme/
    version: ^1.4.0
```

**Rules:**

- **Owned names.** On a merged route, a view *owns* the names it lists and
  the names matching `convention.names`. Owned names are served only from
  git; if the repository is missing, the answer is `404`. They are never
  looked up on pub.dev, which prevents dependency confusion. All other names
  go to the next upstream. Only git views may come before another upstream
  in `upstreams:`.
- **Tags.** A tag matching the pattern becomes a version if that commit's
  `pubspec.yaml` (at `path`) has the same `name` and `version`, and the
  package has no `path:` dependencies. Mismatches are skipped, logged, and
  counted in `skipped_versions`.
- **Frozen versions.** A listed version always serves the commit it was
  first listed with, so archives and the `sha256` in lockfiles never change.
  If its tag is moved or deleted upstream, the version is still served from
  the original commit and marked **`retracted`**: new resolutions avoid it,
  and locked builds keep working.
- **Branch snapshots.** The head of each branch in `snapshot_branches`
  becomes a prerelease such as `1.5.0-dev.main.20261216221030.ga1b2c3d`. The
  base is the pubspec version, followed by the branch name, the commit time
  in UTC and the short sha, so the same commit always gives the same version.
  - When the branch moves on, the previous snapshot is **retracted**, so
    `^1.5.0-dev` picks the newest one.
  - A retracted snapshot that nobody downloaded is dropped after
    `snapshot_retention`. Downloaded ones stay, because a lockfile may
    point at them.
- **Archives.** The relay builds each archive from the commit with
  `dart pub publish`'s file selection: `.pubignore` / `.gitignore`, no
  dot-files, no `pubspec.lock`. Matching is always case-sensitive, unlike
  pub on macOS and Windows.
  - Builds are **deterministic**: the same commit gives byte-identical
    archives. Each archive is built on first download and cached
    permanently, and the listing then publishes its `archive_sha256`.
  - Back up the cache directory. It holds the registry of frozen versions
    (`<cache>/<view id>/registry/`) and the archives.
- **Freshness.** New tags and snapshots appear within `metadata_ttl`, plus
  the source's `branch_ttl`.

## Configuration reference

Durations are written like `500ms`, `30s`, `10m`, `2h` or `1d`. Sizes are
written like `4096`, `64KB`, `256MB` or `1GiB`. Relative paths resolve against
the configuration file's directory. Unknown keys are reported as errors, so a
typo is caught rather than silently ignored.

| Key | Default | Meaning |
|---|---|---|
| `server.host` | `127.0.0.1` | Address to listen on. The default serves this machine only; `0.0.0.0` (or `::`) serves the network, and then needs `auth.tokens` (see [Secure by default](#secure-by-default)). |
| `server.port` | `8080` | Port to listen on. |
| `server.public_url` | from `Host` | External base URL, used to build rewritten archive URLs. Set it behind a proxy or when the relay is under a sub-path. |
| `server.trust_proxy_headers` | `false` | Honour `X-Forwarded-Proto/-Host/-Prefix/-For`. Enable only behind a proxy that sets them. |
| `server.max_request_body` | `64KiB` | Largest request body accepted. The relay is read-only. |
| `server.max_url_length` | `4096` | Longest request URI accepted. |
| `cache.directory` | `<pub_relay home>/cache` for the home configuration or no configuration; otherwise `.pub_relay_cache` next to the file | Persistent cache root. See [Where the configuration and cache live](#where-the-configuration-and-cache-live). |
| `cache.metadata_ttl` | `10m` | How long a listing is reused before revalidating. |
| `cache.negative_ttl` | `1m` | How long a "package not found" answer is remembered. |
| `cache.stale_if_error` | `0s` | How long past its TTL a listing may be served while the upstream fails. `0` means never. |
| `cache.verify_on_read` | `true` | Re-hash cached archives (once per file change) before serving them. |
| `cache.max_archive_size` | `512MB` | Largest archive downloaded. |
| `cache.max_metadata_size` | `64MB` | Largest metadata document downloaded. |
| `logging.level` | `info` | `all`, `debug`, `info`, `warning`, `error` or `off`. |
| `default_upstream` | `pub-dev`, else the first | Upstream served on `/`. |
| `upstreams[].id` | required | Lowercase identifier and cache namespace. |
| `upstreams[].url` | required | Hosted URL. Must be `https` unless `allow_http: true`, and may not embed credentials. |
| `upstreams[].allowed_hosts` | URL host (+ pub.dev hosts) | Extra hosts that archives or redirects may use. `*.example.com` covers subdomains. |
| `upstreams[].auth.mode` | `none` | `none`, `token` or `passthrough`. |
| `upstreams[].auth.token_env` / `token_file` | none | The relay's token for `token` mode. |
| `upstreams[].auth.token_from` | none | `onepub`: the token of this machine's `onepub login` (`url` may then be left out). `dart_pub`: the token `dart pub token add <url>` stored. See [Use the `onepub login` of the machine](#use-the-onepub-login-of-the-machine). |
| `upstreams[].auth.auth_cache_ttl` | `60s` | How long, in passthrough mode, an upstream "yes" for a credential and package is reused. |
| `upstreams[].cache.*` | `cache.*` | Per-upstream overrides of the cache policy. |
| `upstreams[].timeouts.connect/response/idle` | `10s/30s/30s` | Time to connect, time to response headers, and longest stall between body chunks. |
| `upstreams[].retry.max_attempts` | `3` | Attempts, including the first. |
| `upstreams[].retry.initial_delay/max_delay` | `200ms/5s` | Exponential backoff with jitter. `Retry-After` is honoured up to `max_delay`. |
| `upstreams[].max_connections` | `16` | Most concurrent connections to this upstream. |
| `routes[].prefix` / `routes[].upstream` | `/<id>/` | Path prefix to upstream. Prefixes may not start with `api`, `packages` or `-`. |
| `auth.required` | `true` if tokens are listed or the relay is not local-only | Whether clients need a relay token (except on passthrough routes). `false` opens a relay others can reach, on purpose. |
| `auth.tokens[]` | none | `name`, `token_env`/`token_file`, optional `upstreams: [ids]` scope, optional `admin: true`. |
| `security.allowed_networks` | everyone | Client CIDRs allowed to connect. |
| `security.stats_require_admin` | `false` | Whether `/-/stats` and `/-/metrics` need an admin token. |
| `security.allow_inline_secrets` | `false` | Allow `token:` values written directly in the file. |
| `routes[].upstreams` | none | Several ids for one prefix, used instead of `upstream`. Git views first: each serves only the package names it owns. The last id may be a hosted upstream. |
| `git.sources[].id` / `url` | required | A git host (`https://github.com/`). Must be `https` unless `allow_http: true`. |
| `git.sources[].repositories` | required | Allowlist: `org/*`, `org/repo`, `group/**`, `*`. |
| `git.sources[].auth` | `none` | `mode` (`none`, `token`, `passthrough`), `token_env`/`token_file`, `username` (default `x-access-token`). |
| `git.sources[].branch_ttl` / `tag_ttl` | `1m` / `1d` | How long refs are served from the mirror before revalidating. |
| `git.sources[].tag_policy` | `follow` | `follow` mirrors moved or deleted tags; `pin` keeps the first-seen commit. |
| `git.sources[].stale_if_error` | `0s` | How long past `branch_ttl` a mirror may be served while the host fails. |
| `git.sources[].max_concurrent_fetches` / `command_timeout` | `4` / `10m` | Upstream git concurrency and per-command timeout. |
| `upstreams[].git.source` | required | For a git view: the git source to read. |
| `upstreams[].git.packages` | none | `name: org/repo`, or `{repository, path, tag_pattern, snapshot_branches}`. |
| `upstreams[].git.convention` | none | `{repository: "org/{{package}}", names: [patterns]}`. |
| `upstreams[].git.tag_pattern` | `v{{version}}` | How tags map to versions. |
| `upstreams[].git.snapshot_branches` / `snapshot_retention` | `[]` / `30d` | Branches exposed as prereleases, and how long unused superseded ones stay listed. |
| `upstreams[].git.metadata_ttl` / `max_archive_size` | `1m` / `cache.max_archive_size` | Listing freshness, and the largest archive built. |

## Caching behaviour

**Metadata** (package listings and advisories):

- Each listing is stored exactly as the upstream sent it, together with its
  `ETag`/`Last-Modified`.
- A listing younger than `metadata_ttl` is served without contacting the
  upstream.
- An older one is revalidated with a conditional request. A `304` only renews
  it.
- If the cached listing doesn't contain a requested version, which can happen
  right after a publish, the relay revalidates immediately rather than
  answering 404.

**Archives:**

- Published versions are immutable, so archives are cached permanently.
- A download goes to a temporary file and is hashed while it streams. It is
  checked against `Content-Length` and against the published `archive_sha256`,
  and only then renamed into place atomically.
- A truncated, corrupt or mismatched download is discarded and retried. It is
  never served.
- When `verify_on_read` is on, cached files are re-hashed before serving. A
  file that changed on disk is detected and re-downloaded.

**Identity:**

- Cache keys always start with the upstream id.
- The relay records each upstream's URL in `<cache>/<id>/upstream.json`. It
  refuses to start if the same id later points at a different URL, so the
  cache of one repository is never served as another's.

**Concurrency:** simultaneous misses for the same resource share a single
upstream request, and requests for different packages run in parallel, up to
`max_connections` per upstream.

**When the upstream fails:**

- Cached archives keep being served.
- Fresh metadata keeps being served.
- Expired metadata is served only within `stale_if_error`. The response then
  carries `X-Pub-Relay-Cache: STALE`.

**Persistence and housekeeping:**

- Keep `cache.directory` on a persistent volume. Interrupted writes
  (`*.partial-*`) are cleaned up at startup.
- The relay never evicts archives on its own. Reclaim space with
  [`pub_relay cache prune`](#managing-the-cache), or remove packages with
  `pub_relay cache remove`. It re-downloads what is needed.
- One cache directory serves one relay at a time. A running relay holds a
  lock on it (`<cache>/.pub_relay.lock`); a second relay on the same cache
  refuses to start.

Every response carries `X-Pub-Relay-Cache` with one of `HIT`, `MISS`,
`REVALIDATED` or `STALE`.

### How the cache is stored

The cache is a plain directory tree, one subdirectory per upstream id:

```text
~/.pub_relay/cache/
├── pub-dev/
│   ├── upstream.json                  # the upstream's URL (identity check)
│   ├── metadata/
│   │   └── http.json                  # version listing, as the upstream sent it
│   ├── advisories/
│   │   └── http.json                  # security advisories
│   └── archives/
│       └── http/
│           ├── 1.2.2.tar.gz           # the archive, byte for byte as published
│           └── 1.2.2.json             # its record: SHA-256, size, published hash;
│                                      #   its modification time = last served
├── onepub/
│   └── …                              # same layout, never shared with pub-dev
├── .git-mirrors/                      # bare mirrors of relayed git repositories
└── .pub_relay.lock                    # held by the running relay
```

- **Archives are kept as published.** Each version is the `.tar.gz` the
  upstream served, unchanged, plus a small JSON record holding its SHA-256,
  its size and the hash the upstream published (`archive_sha256`).
  - The archive is never unpacked or re-packed. Serving it streams one
    file from disk.
- **Listings are kept as received.** The listing is stored exactly as the
  upstream sent it, with its `ETag`/`Last-Modified` and fetch time. Archive
  URLs are rewritten to point at the relay only when a response is sent, so
  the stored copy stays the upstream's.
- **Writes are atomic.** A file is written to a `*.partial-*` temporary and
  renamed into place once complete and verified, so a reader never sees half
  a file.

#### Why the archives stay compressed

`dart pub get` keeps a different kind of cache. `~/.pub-cache` holds each
package *unpacked*, ready for Dart to import, and throws the downloaded
archive away, keeping only its SHA-256 (`hosted-hashes/`). The relay's job is
to hand the archive to other machines, so it keeps the archive itself.

- **Much smaller on disk.** On one development machine, 159 package
  versions took 31 MB as cached archives against 174 MB unpacked in
  `~/.pub-cache`, about 5.6 times less. The exact ratio depends on the
  packages: source code compresses well, binary assets less.
- **Far fewer files.** It's one archive and one record per version: those
  159 versions were 159 archives against about 12,000 unpacked files. That
  means fewer inodes, quicker directory scans, backups and `rsync`, and a
  cache volume that copies or snapshots fast.
- **Verifiable.**
  - The stored bytes are the published bytes, so their SHA-256 can be
    checked against what the upstream published, and against the
    `sha256` in every client's `pubspec.lock`.
  - With `verify_on_read`, a file changed on disk is detected before it is
    served.
  - An unpacked package couldn't give these guarantees: re-packing it
    produces different bytes and a different hash.
- **Cheap to serve.**
  - A hit is a single streamed file with a known `Content-Length`, sent as
    it is; there is no compression work per request.
  - The same bytes go to every client, so their lockfile hashes always
    match.
- **Simple housekeeping.**
  - A version is two files, and a package is one directory. Deleting
    `archives/<package>/` frees exactly that package.
  - Deleting a whole `<cache>/<id>/` frees an upstream, and the relay
    downloads again only what clients ask for.

Because pub never asks the relay for a version that is already in
`~/.pub-cache`, clearing the relay's cache doesn't make `dart pub get`
download anything. To pull packages through the relay again, remove the
relay's entries from pub's own cache, such as
`~/.pub-cache/hosted/<relay host>%58<port>/`, or run with a throwaway
`PUB_CACHE=$(mktemp -d)`.

### Managing the cache

`pub_relay cache` inspects and maintains the cache directory. It selects
the cache like `serve` does (`--config`, `--cache-dir` or the default
location), and reads the configuration without its tokens, so a missing
`token_env` variable doesn't stop it.

```sh
pub_relay cache info                    # where it is, what each upstream holds
pub_relay cache list onepub             # cached versions, sizes, last served
pub_relay cache verify --fix            # re-hash every archive; remove broken ones

pub_relay cache remove pub-dev http@1.2.0     # one version (or `http` for all)
pub_relay cache clear onepub --yes            # one upstream (or --all)
pub_relay cache prune --older-than 90d        # not served for 90 days
pub_relay cache prune --keep-versions 3       # newest 3 versions of each package
pub_relay cache prune --max-size 5GB --dry-run
pub_relay cache clean                   # leftovers only: never a valid archive

pub_relay cache warm pubspec.lock --url http://127.0.0.1:8080   # pre-fetch
pub_relay cache import-pub-cache onepub       # fill from ~/.pub-cache
pub_relay cache export cache.bundle onepub    # one file, for another machine
pub_relay cache import cache.bundle
```

| Command | What it does |
|---|---|
| `info [--json]` | The cache location and total size, whether a relay is using it, and per upstream: packages, archives (and how many are rebuilt), listings and the cached-date range. Also lists git mirrors, interrupted writes, and upstreams no longer in the configuration. |
| `list [<upstream> [<package>]] [--json]` | Every cached archive with its size and last-served time. `--json` adds the SHA-256, the published hash and the cache date. |
| `verify [<upstream>] [--fix]` | Re-hashes every archive against its record. It reports hash and size mismatches, and archives or records missing their pair, then exits 1. `--fix` deletes them; the relay downloads those again when asked. |
| `remove <upstream> <package>[@<version>]...` | Deletes one version (archive and record), or a whole package with its listing and advisories. |
| `clear (<upstream>... \| --all)` | Deletes everything cached for those upstreams; `--all` also deletes the git mirrors. It asks first, and `--yes` is required when there is no terminal. |
| `prune [<upstream>] …` | Evicts archives by policy. `--older-than <duration>` evicts those not served for that long. `--keep-versions <n>` keeps the newest *n* versions of each package. `--max-size <size>` evicts the least recently served until the archives fit. The options combine, and `--dry-run` only lists what would go. |
| `clean [--listing-age 30d]` | Removes interrupted writes, records and archives missing their pair, and listings not fetched for `--listing-age`. It never touches a valid archive. A listing past its TTL is kept: the relay revalidates it cheaply. |
| `warm <pubspec.lock>... [--url <relay>]` | Asks a running relay for every hosted package of the lockfiles, ahead of the builds that need them. It reports a hit, miss or failure for each package. The relay is the one the configuration describes (`server.public_url`, or its host and port), unless `--url` or `$PUB_RELAY_URL` names another. A lockfile entry pointing at the relay's URL or at a configured upstream's URL is found under its route. When none is relayed it exits 1: that usually means the wrong relay. |
| `import-pub-cache <upstream> [--package <name>]...` | Fills an upstream's cache from the packages already unpacked in `~/.pub-cache` (`--pub-cache`, `--from` to pick the source), so they need no download. See below. |
| `export <file> [<upstream>...]` | Writes the upstreams' caches to one bundle file. It is a tar of the cache files plus a manifest; the archives are already compressed. Git mirrors aren't included. The bundle is complete or not written at all, even while a relay is running. |
| `import <file> [--overwrite]` | Loads a bundle. Every upstream in it must be one of this configuration's, at the same URL. Every archive is checked against its record before it is written, and entries already cached are kept. |

**A running relay is respected.**
- `serve` holds the cache lock.
- `verify --fix`, `remove`, `clear`, `prune`, `clean`, `import-pub-cache` and `import` change the cache, so they refuse to run while a relay holds the lock. `--force` overrides that.
- `info`, `list`, `export` and the dry runs only read the cache.
- `warm` goes through the running relay.

**Last served.**
- A cache hit renews the archive record's modification time, at most once an hour.
- That time is what `list` shows and what `prune --older-than` and `prune --max-size` go by.

**Rebuilt archives** (`import-pub-cache`):
- pub keeps packages unpacked and only remembers the original archive's
  hash, so the relay rebuilds each archive from the unpacked files.
- The rebuild always produces the same bytes from the same files, but not
  the upstream's bytes. So the SHA-256 differs from the published one.
- The record marks the archive as rebuilt and keeps the published hash. The
  relay serves the rebuilt hash in its listings, so `dart pub get` accepts
  the archive.
- A `pubspec.lock` that recorded the published hash gets a one-time
  content-hash warning, and pub updates it.
- pub's own cached listings (`hosted/<dir>/.cache/<package>-versions.json`)
  are imported too, for packages the relay has no listing of. `dart pub
  get` asks for the listing before any archive.
- It is meant for filling a cache when an upstream is unreachable (offline,
  or over a download quota). A listing older than `metadata_ttl` is then
  served only within `cache.stale_if_error`, so set that (for example
  `30d`) to work offline. `remove` the rebuilt versions to get the
  originals again.

## Authentication and security

### Secure by default

A relay is open to anyone only when only this machine can reach it.
Anything else needs a client token.

- **Local-only** means all of these hold:
  - `server.host` is a loopback address (`127.0.0.1`, the default, any
    `127.x.x.x`, `::1` or `localhost`).
  - `trust_proxy_headers` is off.
  - `public_url`, if set, is a loopback URL.

  A reverse proxy in front makes the relay public, even when the relay
  itself listens on `127.0.0.1`.
- **A relay others can reach needs `auth.tokens`.** Without them,
  `pub_relay serve`, `config check` and `service install` refuse the
  configuration and name what made the relay reachable. That covers
  `host: 0.0.0.0` (or `--host`), `trust_proxy_headers` and a non-local
  `public_url`.
- **Opting out is explicit.** `auth.required: false` lets anyone who can
  reach the relay use it, for example a pub.dev-only mirror on a trusted
  network. The startup output then says `Client auth: NONE: anyone who can
  reach … can use it`, and a warning is logged. Your `token`-mode upstreams,
  such as a OnePub route, are then readable by all of them.
- **A relay whose every upstream and git source uses passthrough needs no
  relay token.** Each client's own upstream credential is checked for every
  package.

**Relay tokens** protect the relay itself:

```yaml
auth:
  required: true
  tokens:
    - name: ci
      token_env: PUB_RELAY_CI_TOKEN
    - name: contractors
      token_file: /run/secrets/contractor_token
      upstreams: [pub-dev]            # may not use private routes
    - name: ops
      token_env: PUB_RELAY_ADMIN_TOKEN
      admin: true                     # may read /-/stats, /-/metrics
security:
  stats_require_admin: true
```

Clients register a token with `dart pub token add https://pub-relay.example.com`.
When a token is missing or rejected, the relay answers `401` with
`WWW-Authenticate: Bearer realm="pub", message="…"`, so `dart pub` prints a
helpful message.

**Upstream credentials:**

| Mode | Who authenticates upstream | Use it for |
|---|---|---|
| `none` | nobody | pub.dev and other public repositories |
| `token` | the relay's own token | a shared CI or service account |
| `passthrough` | each client's own token, forwarded | private repositories where each person's permissions matter |

In **passthrough** mode, cached content is still shared, but a cached archive
is only served after the upstream has accepted *that* credential for *that*
package within `auth_cache_ttl`. If the upstream is unreachable, access is
denied: passthrough fails closed. On a passthrough route the client's
`Authorization` header belongs to the upstream, so relay tokens are not
checked there.

**Protections built in:**

- **No open proxy or SSRF.**
  - Clients cannot name an upstream URL.
  - Archive locations come only from the upstream's own metadata, and are
    allowed only on the hosts in `allowed_hosts`.
  - Redirects are followed by hand, and every hop is checked.
  - An `https` to `http` downgrade is refused.
- **Credentials stay scoped.** The relay's upstream tokens (and passthrough
  tokens) are sent only to the upstream's own origin. They are never sent to
  a redirect target on another host such as a storage bucket, and never
  appear in rewritten URLs, responses, statistics or logs. Logs are also
  passed through a redactor.
- **Strict input validation.** Package names, versions and route prefixes are
  validated, so path traversal is impossible.
- **Read-only.** Publishing endpoints answer `405`, and request bodies and
  URLs are size-limited.
- **Network restriction.** `security.allowed_networks` limits which clients
  may connect. `X-Forwarded-For` is honoured only with `trust_proxy_headers`.
- **No secrets in the file.** Plaintext secrets in the configuration file are
  refused unless you explicitly allow them. Use `token_env` or `token_file`.
  For a service, keep `token_env` values in the private
  [`pub_relay.env`](#secrets-in-pub_relayenv) rather than in the service
  definition.

## GitHub Actions and other CI

You can run the relay in either of two ways:

- **A shared, long-running relay.** This is the best option: every runner
  shares one warm cache.
- **A relay inside the job,** with the cache persisted through the CI cache.

### Shared relay

```yaml
# .github/workflows/ci.yml
jobs:
  test:
    runs-on: [self-hosted]          # or ubuntu-latest if the relay is reachable
    env:
      PUB_HOSTED_URL: https://pub-relay.example.com
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
      - name: Authenticate to the relay
        run: dart pub token add https://pub-relay.example.com --env-var PUB_RELAY_TOKEN
        env:
          PUB_RELAY_TOKEN: ${{ secrets.PUB_RELAY_TOKEN }}
      - run: dart pub get
      - run: dart test
```

For Flutter, use `subosito/flutter-action` and `flutter pub get` in the same
way. `PUB_HOSTED_URL` applies to both.

### One step for hosted packages and git repositories

`pub_relay setup-client` asks the relay (`/-/client-config`) which hosted
routes and git sources your token may use, then configures the runner:

- `dart pub token add` for each hosted URL;
- a git `insteadOf` rewrite for each allowlisted organization or repository,
  covering both `https://` and `git@host:` URLs;
- a git credential helper for the relay. It reads the token from the
  environment variable whenever git needs it, so **the token is never written
  to disk**. Only the variable's name is stored.

```yaml
    env:
      PUB_RELAY_TOKEN: ${{ secrets.PUB_RELAY_TOKEN }}
      PUB_HOSTED_URL: https://pub-relay.example.com
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
      - run: dart pub global activate pub_relay
      - run: pub_relay setup-client --url https://pub-relay.example.com
      - run: dart pub get       # hosted packages and git: dependencies via the relay
```

`--dry-run` prints the commands instead. `--no-git` and `--no-pub` skip a
part, and `--token-env` names a different variable.

> git matches `insteadOf` rules by plain URL prefix. For an exact-repository
> pattern (`acme/tools`), setup-client therefore maps only
> `…/acme/tools.git`. A bare `…/acme/tools` prefix would also capture
> `acme/tools-extra`. Write those git URLs with `.git`, or prefer
> organization patterns (`acme/*`), which redirect both forms.

### Relay inside the job

The relay runs next to the job, and its cache is persisted with
`actions/cache`. Each run starts warm, and pub.dev is contacted only for
what changed:

```yaml
jobs:
  test:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: dart-lang/setup-dart@v1
      - uses: actions/cache@v4
        with:
          path: ~/.pub_relay_cache
          key: pub-relay-${{ hashFiles('**/pubspec.lock') }}
          restore-keys: pub-relay-
      - name: Start pub_relay
        run: |
          dart pub global activate pub_relay
          pub_relay serve --host 127.0.0.1 --port 8080 \
            --cache-dir ~/.pub_relay_cache --log-level warning &
          for i in $(seq 1 30); do
            pub_relay health --url http://127.0.0.1:8080 && break
            sleep 1
          done
          echo "PUB_HOSTED_URL=http://127.0.0.1:8080" >> "$GITHUB_ENV"
      - run: dart pub get
      - run: dart test
      - name: Relay statistics
        if: always()
        run: pub_relay stats --url http://127.0.0.1:8080
```

### Many runners on one machine

Run one relay per host, for example as a `systemd` service or a container
with `--restart=always`, and point all runners on that host at it. The
deduplication of in-flight downloads is what makes simultaneous builds cheap.

### GitLab CI, Jenkins and others

Export `PUB_HOSTED_URL` in the job environment, and run
`pub_relay setup-client --url <relay>` with the token in `$PUB_RELAY_TOKEN`
(or only `dart pub token add <url> --env-var <VAR>` without git
repositories) before `dart pub get`. Nothing else is CI-specific.

## Monitoring

| Endpoint | Content |
|---|---|
| `GET /-/health` | `{"status": "ok", "version", "cache_writable", "uptime_seconds", "routes", "git"}`. Returns `503` with status `degraded` when the cache cannot be written. Always open. |
| `GET /-/stats` | JSON statistics, overall, per upstream and per git source. Can require an admin token. |
| `GET /-/metrics` | Prometheus text format. Can require an admin token. |
| `GET /-/client-config` | The hosted URLs and git sources a token may use (for `pub_relay setup-client`). |

Per git source, `/-/stats` reports (under `git_sources`):

- requests
- ref hits, revalidations and refreshes
- mirrors created, and stale mirrors served
- `ls-remote` and fetch counts and latency
- bytes served and downloaded, and bandwidth saved
- tag changes
- mirror size

Git views also report, under `git`, `tag_changes`, `skipped_versions` and
`archives_built`.

Statistics are kept overall and per upstream:

- requests
- cache hits, misses and hit ratio, separately for metadata and archives
- bytes served, bytes served from cache, and **bandwidth saved** (the bytes
  served from cache that would otherwise have been downloaded)
- bytes downloaded from upstream
- upstream requests, errors and retries
- upstream latency: average, max and histogram
- download failures, integrity failures and repaired corrupted cache entries
- current cache size

Counters reset when the relay restarts; the cache size is measured live.

```bash
$ pub_relay stats --url https://pub-relay.example.com --token "$PUB_RELAY_ADMIN_TOKEN"
pub_relay 1.0.0 — up 3d4h12m
  Requests:          48211 (12 client errors, 0 server errors, 3 rejected)
  Cache hits:        47390 / misses 806 (hit ratio 98.3%)
  Served:            21.4 GiB, 21.1 GiB from cache
  Downloaded:        412 MiB from upstreams
  Bandwidth saved:   21.1 GiB
  ...
```

Prometheus scrape configuration:

```yaml
scrape_configs:
  - job_name: pub_relay
    metrics_path: /-/metrics
    authorization:
      credentials_file: /etc/prometheus/pub_relay_token
    static_configs:
      - targets: ['pub-relay.example.com:8080']
```

## Troubleshooting

**`pubspec.lock` changes its `url:` lines, or `--enforce-lockfile` fails.**
pub records the hosted URL of each package in the lockfile. With
`PUB_HOSTED_URL` set:

- A lockfile created through the relay records the relay's URL.
- A lockfile committed with `url: "https://pub.dev"` makes `dart pub get`
  rewrite those `url:` lines to the relay. Package versions and `sha256`
  hashes stay identical, because the relay serves byte-identical archives.
- `dart pub get --enforce-lockfile` refuses to make that change.

pub behaves this way with every pub mirror. Here are the options:

- In CI, use plain `dart pub get`. The lockfile still pins versions, and pub
  still verifies every archive against the lockfile's `sha256`. Don't commit
  the rewritten lockfile.
- Or keep `--enforce-lockfile`, and generate the committed lockfile through
  the same relay URL everyone uses.

**`401` / `pub_relay requires a token`.** Run
`dart pub token add <relay url>` with a token listed under `auth.tokens`.
Explicit hosted dependencies use their own hosted URL, so also add the token
for each prefix URL they use, for example
`dart pub token add https://relay.example.com/onepub/`.

**`403 token "x" may not access repository "y"`.** The token's
`upstreams:` scope does not include that upstream.

**`502 repository "x" rejected pub_relay's credentials`.** The upstream
refused the relay's own token (`token` mode). Check the token environment
variable or file, and that it has not expired. The relay log says which
upstream failed.

**`502 … pointed to a location pub_relay may not access`.** The upstream's
`archive_url` or a redirect uses a host outside `allowed_hosts`. Add that host
to the upstream's `allowed_hosts` (only if you trust it).

**`502` or `504` from an upstream.** The upstream is down or slow. Cached
archives keep working. To ride out longer outages for metadata, set
`stale_if_error`. Check `pub_relay stats` for `upstream_errors` and latency.

**A new version is not visible yet.** Listings are cached for
`metadata_ttl`. Lower it for repositories you publish to often. A request for
a specific new version triggers an immediate revalidation.

**`Cannot start: git sources need the git executable`.** Install git 2.31 or
newer on the relay host, or remove the `git:` sections.

**A git tag is missing from a git view.** The tag's commit must have a
`pubspec.yaml` (at the package's `path`) with the same name and the version
from the tag, and no `path:` dependencies. The relay log names every skipped
tag and the reason.

**A version of a git view shows `retracted`.** Its tag was moved or deleted
upstream, or, for a snapshot, the branch moved on. Locked builds keep
working. Tag a new version to publish a change.

**`git clone` through the relay asks for a password.** The relay wants its
token. Run `pub_relay setup-client` (or add
`http.extraHeader "Authorization: Bearer <token>"` for the relay URL), and
make sure `$PUB_RELAY_TOKEN` is set where git runs.

**Explicit `hosted:` dependencies bypass the relay.** This is expected; see
[`PUB_HOSTED_URL` vs explicit `hosted:` dependencies](#pub_hosted_url-vs-explicit-hosted-dependencies).

**Archive URLs point to the wrong host (behind a proxy).** Set
`server.public_url`, or enable `trust_proxy_headers` if your proxy sends
`X-Forwarded-Proto` and `X-Forwarded-Host`.

**`Cannot start: The cache for upstream "x" was filled from …`.** You changed
an upstream's URL but kept its id. Give it a new id, or delete
`<cache>/<id>/`.

**`503 StorageError`.** The cache directory is not writable (full disk or
permissions). `/-/health` reports `degraded` in this state.

**More detail.** Use `--log-level debug` to log every request with its cache
outcome and timing. Tokens are redacted from all logs.

## Embedding

```dart
import 'dart:io';

import 'package:pub_relay/pub_relay.dart';

Future<void> main() async {
  final config = loadRelayConfig(File('pub_relay.yaml'));
  final relay = await PubRelayServer.start(config);
  print('Listening on ${relay.localUrl}');
  // relay.stats holds live counters; relay.close() stops it.
}
```

See [`example/pub_relay_example.dart`](example/pub_relay_example.dart). The
cache storage is behind the `BlobStore` interface, and `FileSystemBlobStore`
is the built-in implementation. Pass another store to
`PubRelayServer.start(config, store: …)` to plug in a different backend, for
example object storage.

## How it works

### Hosted packages

1. `dart pub` asks the relay for `api/packages/<name>`.
2. The route prefix picks the upstream. On a merged route, a git view that
   owns the name wins.
3. The relay checks its client token and its scopes.
4. A fresh cached listing is served directly. An expired one is
   revalidated with `If-None-Match`.
5. Only `archive_url`s are rewritten, so they point back at the relay.
6. The archive request downloads into a temp file while hashing it. The
   relay checks the size and the published `archive_sha256`, then commits
   atomically. Concurrent requests for the same archive wait for that one
   download.

### Git dependencies

1. git's `insteadOf` turns `https://github.com/acme/x` into
   `https://relay/git/github.com/acme/x`.
2. On `info/refs`, the relay serves its mirror within `branch_ttl`.
   Otherwise one `git ls-remote` compares refs, and `git fetch` runs only
   when something changed.
3. `git upload-pack` streams the pack from the mirror.
4. The relay records each commit a client receives as a keep-ref, so the
   commit outlives force-pushes upstream.

### Git-backed packages

1. A git view scans the mirror's tags (and snapshot branches).
2. It validates each commit's `pubspec.yaml`, and records version → commit
   in a persistent registry, where the version is frozen from then on.
3. It serves the Pub API listing, with versions whose tag moved marked
   `retracted`.
4. On first download, it builds the archive from the commit's tree with
   pub's file selection, as a deterministic tar.gz, and caches it
   permanently.

### Security envelope

- The relay never fetches a URL a client supplies. It contacts only
  configured upstreams and their allowlisted hosts, and follows redirects
  hop by hop under the same rules.
- Upstream credentials are sent only to the upstream's own origin. git
  receives them through its environment, never on the command line.
- Package names, versions, route prefixes and repository paths are
  validated before they reach a file path or a URL.
- The relay is read-only: publishing and pushes are refused.

## Roadmap

The `1.0.0` release covers:
- relaying hosted repositories (pub.dev, OnePub, private ones)
- mirroring git repositories
- git-backed hosted packages
- one-step CI setup

The `1.1.0` release adds running the relay as an OS service, the
`pub_relay.env` secrets file and `pub_relay update`.

Planned:
- object-storage cache backends (S3 / GCS) behind the existing `BlobStore`
  interface
- cache eviction policies
- GitHub App token minting for git sources
- built-in TLS termination

## Running the example and tests

```sh
dart pub get
dart analyze
dart test                            # unit + integration (mock repositories, real git)
dart test -t dart-client             # real `dart pub get` through the relay
dart test -t network --run-skipped   # smoke test against the real pub.dev
dart run example/pub_relay_example.dart
```

The tests run against local mock repositories (`test/support/`). They inject
failures:
- truncated or corrupt downloads
- wrong hashes
- timeouts
- `5xx`/`429` responses
- redirects
- authentication failures

Git tests serve real bare repositories through `git http-backend`. They skip
themselves when `git` is missing.

# Author

Graciliano M. Passos: [gmpassos@GitHub][github].

[github]: https://github.com/gmpassos

## License

[Apache License - Version 2.0][apache_license]

[apache_license]: https://www.apache.org/licenses/LICENSE-2.0.txt
