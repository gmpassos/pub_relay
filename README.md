# pub_relay

A caching proxy for Dart and Flutter package repositories.

`pub_relay` sits between `dart pub` / `flutter pub` and your package
repositories (pub.dev, OnePub, any private repository that implements the
[Hosted Pub Repository Specification v2][spec]). It caches package metadata
and archives on disk, so CI runners download each package version **once**
instead of on every build.

- **Transparent:** clients only set `PUB_HOSTED_URL`. Package contents,
  pubspecs and `archive_sha256` hashes pass through unchanged, and lockfile
  hashes still verify.
- **Several repositories at once:** each upstream is served under its own path
  prefix and cached in its own namespace, so `foo 1.0.0` from pub.dev is never
  confused with `foo 1.0.0` from a private repository.
- **Built for CI concurrency:** twenty runners missing the same archive at
  once cause one upstream download. Archives are streamed from disk.
- **Safe:**
  - Archives are SHA-256 verified before they are cached and re-checked
    before they are served.
  - Writes are atomic, so a partial download is never visible to clients.
  - The relay only talks to allowlisted hosts.
  - Upstream credentials never leave the relay.
- **Observable:** health, JSON statistics and Prometheus metrics, per
  upstream: hit ratio, bandwidth saved, upstream latency, failures.
- **Pure Dart:** a single executable, with no external proxy, database or
  runtime.

[spec]: https://github.com/dart-lang/pub/blob/master/doc/repository-spec-v2.md

## Contents

- [Quick start](#quick-start)
- [Installation](#installation)
- [Running the server](#running-the-server)
- [Configuring Dart and Flutter clients](#configuring-dart-and-flutter-clients)
- [`PUB_HOSTED_URL` vs explicit `hosted:` dependencies](#pub_hosted_url-vs-explicit-hosted-dependencies)
- [Multiple repositories and OnePub](#multiple-repositories-and-onepub)
- [Configuration reference](#configuration-reference)
- [Caching behaviour](#caching-behaviour)
- [Authentication and security](#authentication-and-security)
- [GitHub Actions and other CI](#github-actions-and-other-ci)
- [Monitoring](#monitoring)
- [Troubleshooting](#troubleshooting)
- [Embedding](#embedding)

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
  ENTRYPOINT ["/pub_relay", "serve", "--cache-dir", "/cache"]
  ```

  Then run it:

  ```bash
  docker run -d -p 8080:8080 -v pub-relay-cache:/cache \
    -v $PWD/pub_relay.yaml:/pub_relay.yaml \
    -e ONEPUB_TOKEN pub-relay -c /pub_relay.yaml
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
├── secrets/            # token_file targets (chmod 700)
└── cache/              # created automatically
```

The startup banner and `check-config` both print which configuration was
used (`Config: ~/.pub_relay/pub_relay.yaml (default location)`).

Other commands:

| Command | Purpose |
|---|---|
| `pub_relay check-config -c pub_relay.yaml` | Validate a configuration, including that token environment variables and files exist, and print a summary. Exit code 78 on errors. |
| `pub_relay stats [--url URL] [--token T] [--json]` | Print statistics of a running relay. `--url` defaults to `$PUB_RELAY_URL` or `http://127.0.0.1:8080/`, `--token` to `$PUB_RELAY_TOKEN`. |
| `pub_relay health [--url URL]` | Exit 0 if a running relay is healthy, non-zero otherwise. Use it as a container or CI health check. |

At startup the relay prints its routes and the `PUB_HOSTED_URL` to use:

```text
pub_relay 1.0.0
  Config:      /home/relay/.pub_relay/pub_relay.yaml (default location)
  Listening:   http://0.0.0.0:8080/
  Public URL:  https://pub-relay.example.com/
  Cache:       /var/cache/pub_relay
  Client auth: required, 3 token(s)
  Routes:
    /           → pub-dev  https://pub.dev/  (anonymous, metadata TTL 10m)
    /onepub/    → onepub  https://onepub.dev/api/soaddavuhn/  (token from env:ONEPUB_TOKEN, metadata TTL 2m)
  Cached:      1834 file(s), 412 MiB

Point clients at it with:
  export PUB_HOSTED_URL=https://pub-relay.example.com
```

It stops gracefully on Ctrl+C or `SIGTERM`: requests already in progress
finish first.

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
  #   hosted: https://onepub.dev/api/soaddavuhn/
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
    url: https://onepub.dev/api/soaddavuhn/   # your org's hosted URL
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

A complete example with pub.dev, OnePub and a private repository using
passthrough is in [`example/pub_relay.yaml`](example/pub_relay.yaml).

## Configuration reference

Durations are written like `500ms`, `30s`, `10m`, `2h` or `1d`. Sizes are
written like `4096`, `64KB`, `256MB` or `1GiB`. Relative paths resolve against
the configuration file's directory. Unknown keys are reported as errors, so a
typo is caught rather than silently ignored.

| Key | Default | Meaning |
|---|---|---|
| `server.host` | `0.0.0.0` | Address to listen on. |
| `server.port` | `8080` | Port to listen on. |
| `server.public_url` | from `Host` | External base URL, used to build rewritten archive URLs. Set it behind a proxy or when the relay is under a sub-path. |
| `server.trust_proxy_headers` | `false` | Honour `X-Forwarded-Proto/-Host/-Prefix/-For`. Enable only behind a proxy that sets them. |
| `server.max_request_body` | `64KB` | Largest request body accepted. The relay is read-only. |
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
| `upstreams[].auth.auth_cache_ttl` | `60s` | How long, in passthrough mode, an upstream "yes" for a credential and package is reused. |
| `upstreams[].cache.*` | `cache.*` | Per-upstream overrides of the cache policy. |
| `upstreams[].timeouts.connect/response/idle` | `10s/30s/30s` | Time to connect, time to response headers, and longest stall between body chunks. |
| `upstreams[].retry.max_attempts` | `3` | Attempts, including the first. |
| `upstreams[].retry.initial_delay/max_delay` | `200ms/5s` | Exponential backoff with jitter. `Retry-After` is honoured up to `max_delay`. |
| `upstreams[].max_connections` | `16` | Most concurrent connections to this upstream. |
| `routes[].prefix` / `routes[].upstream` | `/<id>/` | Path prefix to upstream. Prefixes may not start with `api`, `packages` or `-`. |
| `auth.required` | `true` if tokens are listed | Whether clients need a relay token (except on passthrough routes). |
| `auth.tokens[]` | none | `name`, `token_env`/`token_file`, optional `upstreams: [ids]` scope, optional `admin: true`. |
| `security.allowed_networks` | everyone | Client CIDRs allowed to connect. |
| `security.stats_require_admin` | `false` | Whether `/-/stats` and `/-/metrics` need an admin token. |
| `security.allow_inline_secrets` | `false` | Allow `token:` values written directly in the file. |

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
- The relay never evicts archives on its own. To reclaim space, stop it and
  delete `<cache>/<id>/archives/` (or individual packages). It re-downloads
  what is needed.
- One cache directory must be used by one relay process at a time.

Every response carries `X-Pub-Relay-Cache` with one of `HIT`, `MISS`,
`REVALIDATED` or `STALE`.

## Authentication and security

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

Export `PUB_HOSTED_URL` in the job environment, and add the token with
`dart pub token add <url> --env-var <VAR>` before `dart pub get`. Nothing else
is CI-specific.

## Monitoring

| Endpoint | Content |
|---|---|
| `GET /-/health` | `{"status": "ok", "version", "cache_writable", "uptime_seconds", "routes"}`. Returns `503` with status `degraded` when the cache cannot be written. Always open. |
| `GET /-/stats` | JSON statistics, overall and per upstream. Can require an admin token. |
| `GET /-/metrics` | Prometheus text format. Can require an admin token. |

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

## Development

```bash
dart test                         # unit and integration tests
dart test -t dart-client          # real `dart pub get` through the relay
dart test -t network --run-skipped  # smoke test against the real pub.dev
```

The tests run against local mock repositories (`test/support/mock_upstream.dart`)
that inject failures: truncated or corrupt downloads, wrong hashes, timeouts,
`5xx`/`429` responses, redirects and authentication.
