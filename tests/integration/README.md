# Disposable WordPress runtime qualification

`wordpress-release-smoke.sh` qualifies an already-built release artifact in a
fresh Docker WordPress environment. It is intentionally separate from the
Composer/WordPress test-suite CI jobs.

The harness does not rebuild the plugin and does not copy a developer-local ZIP
into WordPress. It downloads the candidate through the public release URL, checks
the pinned SHA-256, verifies the public Git tag on Forgejo and the downstream
GitHub mirror, then installs that exact ZIP.

## Release asset prerequisite

Before qualification, attach the exact green-CI ZIP and its checksum file to the
Forgejo release for the tag being tested. A pre-release is appropriate while
qualification is still pending. Do not rebuild the ZIP for the release page.

For 1.0.1 the expected public asset names are:

```text
argentwolf-email-verification-1.0.1.zip
argentwolf-email-verification-1.0.1.zip.sha256
```

The harness parses the first field of the checksum file, so the original CI
checksum remains usable even if it contains the historical absolute workspace
pathname. Future release checksums should contain only the ZIP basename.

## Running on a disposable test VM

Clone through the public HTTPS endpoint and detach the exact harness commit you
intend to use:

```bash
git clone \
  https://forgejo.argentwolf.org/alan/wp-plugin-argentwolf-email-verification.git \
  ~/aev-qa/wp-plugin-argentwolf-email-verification

cd ~/aev-qa/wp-plugin-argentwolf-email-verification
git fetch origin --prune --tags
git switch --detach <HARNESS-COMMIT>
git status --short

bash tests/integration/wordpress-release-smoke.sh \
  tests/integration/release-targets/1.0.1.env
```

Requirements on the VM are Docker, Git, `sha256sum`, `unzip`, and `curl`. The
artifact downloader is written so `wget` can also be used, but the HTTP behavior
battery itself currently uses `curl`. The harness pulls its WordPress, WP-CLI,
and database images itself.

Useful environment overrides include:

```bash
QA_WORDPRESS_VERSION=7.1.0 \
QA_PHP_VERSION=8.5 \
bash tests/integration/wordpress-release-smoke.sh \
  tests/integration/release-targets/1.0.1.env
```

Set `QA_KEEP_CONTAINERS=1` only when a failed disposable environment needs manual
inspection. Normal runs remove their Docker containers, networks, and volumes.

## What the battery exercises

The current Email Verification battery covers:

- public Forgejo/GitHub tag provenance;
- public release-asset download and SHA-256 verification;
- exact package manifest and plugin version;
- clean WordPress installation with `WP_DEBUG` and a captured mail transport;
- first-activation administrator safety;
- native HTTP self-registration;
- pending status, password-login blocking, and Application Password blocking;
- verification-mail generation without external delivery;
- pending-recipient mail suppression;
- resend cooldown, token replacement, old-link invalidation, and new-link verification;
- verified login and deactivate/reactivate persistence;
- WordPress core checksum verification;
- Plugin Check against the exact ZIP plus runtime checks against the installed plugin;
- upgrade from the previously published WordPress.org ZIP while preserving verified
  and pending account state.

Each run writes a terminal report below ignored `test-reports/`. Logging is closed
and flushed before the report SHA-256 is calculated. The script then prints the
finished report path and SHA-256 to the terminal and writes a portable adjacent
`.sha256` file. The checksum output is therefore not appended to the report it
hashes.

<!-- EOF: tests/integration/README.md -->
