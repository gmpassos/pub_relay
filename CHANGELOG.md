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
