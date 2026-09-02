#!/usr/bin/env bash
# Disposable runtime qualification for a publicly downloadable release artifact.
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SLUG="argentwolf-email-verification"
TARGET_FILE="${1:-$ROOT/tests/integration/release-targets/1.0.1.env}"

[[ -f "$TARGET_FILE" ]] || {
    printf 'ERROR: release target not found: %s\n' "$TARGET_FILE" >&2
    exit 2
}

# Target files are trusted, source-controlled test metadata.
# shellcheck disable=SC1090
source "$TARGET_FILE"

: "${PLUGIN_VERSION:?PLUGIN_VERSION is required}"
: "${RELEASE_TAG:?RELEASE_TAG is required}"
: "${RELEASE_COMMIT:?RELEASE_COMMIT is required}"
: "${EXPECTED_SHA256:?EXPECTED_SHA256 is required}"
: "${SOURCE_REPOSITORY_URL:?SOURCE_REPOSITORY_URL is required}"
: "${MIRROR_REPOSITORY_URL:?MIRROR_REPOSITORY_URL is required}"
: "${ARTIFACT_URL:?ARTIFACT_URL is required}"
: "${CHECKSUM_URL:?CHECKSUM_URL is required}"
: "${WORDPRESS_VERSION:?WORDPRESS_VERSION is required}"
: "${PHP_VERSION:?PHP_VERSION is required}"
: "${WPCLI_VERSION:?WPCLI_VERSION is required}"
: "${PLUGIN_CHECK_VERSION:?PLUGIN_CHECK_VERSION is required}"
: "${DB_IMAGE:?DB_IMAGE is required}"

WORDPRESS_VERSION="${QA_WORDPRESS_VERSION:-$WORDPRESS_VERSION}"
PHP_VERSION="${QA_PHP_VERSION:-$PHP_VERSION}"
WPCLI_VERSION="${QA_WPCLI_VERSION:-$WPCLI_VERSION}"
DB_IMAGE="${QA_DB_IMAGE:-$DB_IMAGE}"
KEEP_CONTAINERS="${QA_KEEP_CONTAINERS:-0}"
REPORT_ROOT="${QA_REPORT_ROOT:-$ROOT/test-reports}"

WORDPRESS_IMAGE="wordpress:${WORDPRESS_VERSION}-php${PHP_VERSION}-apache"
WPCLI_IMAGE="wordpress:cli-${WPCLI_VERSION}-php${PHP_VERSION}"
WORDPRESS_CONFIG_EXTRA=$'define(\x27WP_DEBUG_LOG\x27, \x27/qa/debug.log\x27);\ndefine(\x27WP_DEBUG_DISPLAY\x27, false);\ndefine(\x27WP_ENVIRONMENT_TYPE\x27, \x27local\x27);\n@ini_set(\x27display_errors\x27, 0);'
ARTIFACT_FILENAME="${SLUG}-${PLUGIN_VERSION}.zip"
CHECKSUM_FILENAME="${ARTIFACT_FILENAME}.sha256"
RUN_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_ID="aevqa-${RUN_STAMP,,}-$$"
RUN_DIR="$REPORT_ROOT/${RUN_STAMP}-${SLUG}-${PLUGIN_VERSION}-wp${WORDPRESS_VERSION}-php${PHP_VERSION}"
REPORT_FILE="$RUN_DIR/runtime-qualification.log"
REPORT_SHA_FILE="$REPORT_FILE.sha256"
FIFO="$RUN_DIR/.report.fifo"
ARTIFACT_PATH="$RUN_DIR/$ARTIFACT_FILENAME"
CHECKSUM_PATH="$RUN_DIR/$CHECKSUM_FILENAME"
PREVIOUS_ARTIFACT_PATH=""

mkdir -p "$RUN_DIR"
mkfifo "$FIFO"
exec 3>&1 4>&2
tee "$REPORT_FILE" <"$FIFO" >&3 &
TEE_PID=$!
exec >"$FIFO" 2>&1

NETWORKS=()
VOLUMES=()
CONTAINERS=()
FINALIZED=0
CURRENT_PHASE="preflight"
WP_CONTAINER=""
DB_CONTAINER=""
NETWORK=""
WP_VOLUME=""
QA_DIR=""
SITE_URL=""

cleanup_all() {
    local rc="${1:-0}"

    if [[ "$rc" -ne 0 ]]; then
        printf '\n=== Failure diagnostics ===\n'
        printf 'Phase: %s\n' "$CURRENT_PHASE"
        local container
        for container in "${CONTAINERS[@]:-}"; do
            if docker inspect "$container" >/dev/null 2>&1; then
                printf '\n--- docker logs --tail 120 %s ---\n' "$container"
                docker logs --tail 120 "$container" 2>&1 || true
            fi
        done
    fi

    if [[ "$KEEP_CONTAINERS" == "1" ]]; then
        printf '\nQA_KEEP_CONTAINERS=1: preserving Docker resources for inspection.\n'
        printf 'Containers: %s\n' "${CONTAINERS[*]:-none}"
        printf 'Networks: %s\n' "${NETWORKS[*]:-none}"
        printf 'Volumes: %s\n' "${VOLUMES[*]:-none}"
        return
    fi

    printf '\n=== Docker cleanup ===\n'
    local item
    for item in "${CONTAINERS[@]:-}"; do
        docker rm -f "$item" >/dev/null 2>&1 || true
    done
    for item in "${NETWORKS[@]:-}"; do
        docker network rm "$item" >/dev/null 2>&1 || true
    done
    for item in "${VOLUMES[@]:-}"; do
        docker volume rm "$item" >/dev/null 2>&1 || true
    done
}

finalize() {
    local rc=$?
    [[ "$FINALIZED" == "1" ]] && exit "$rc"
    FINALIZED=1
    trap - EXIT INT TERM
    set +e

    cleanup_all "$rc"

    printf '\n=== Runtime qualification %s ===\n' "$([[ "$rc" -eq 0 ]] && printf PASS || printf FAIL)"
    printf 'Finished UTC: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'Report logging ends here; the report checksum is calculated after this stream closes.\n'

    # Close the FIFO-backed terminal log and wait for tee to flush it completely.
    exec 1>&3 2>&4
    wait "$TEE_PID"
    rm -f "$FIFO"

    (
        cd "$(dirname "$REPORT_FILE")" || exit 1
        sha256sum "$(basename "$REPORT_FILE")"
    ) >"$REPORT_SHA_FILE"

    printf '\nRuntime qualification exit code: %d\n' "$rc"
    printf 'Report: %s\n' "$REPORT_FILE"
    printf 'Report SHA-256: '
    cat "$REPORT_SHA_FILE"

    exit "$rc"
}

trap finalize EXIT
trap 'exit 130' INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    return 1
}

pass() {
    printf 'PASS: %s\n' "$*"
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local message="$3"
    [[ "$actual" == "$expected" ]] || fail "$message (expected '$expected', got '$actual')"
    pass "$message"
}

assert_nonempty() {
    local value="$1"
    local message="$2"
    [[ -n "$value" ]] || fail "$message"
    pass "$message"
}

require_command() {
    command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

download_file() {
    local url="$1"
    local destination="$2"
    printf 'Downloading: %s\n' "$url"
    if command -v curl >/dev/null 2>&1; then
        curl --fail --location --show-error --silent \
            --retry 3 --retry-delay 2 \
            --output "$destination" "$url"
    else
        wget --quiet --tries=3 --output-document="$destination" "$url"
    fi
}

remote_peeled_tag_commit() {
    local repository="$1"
    local tag="$2"
    local peeled
    peeled="$(git ls-remote "$repository" "refs/tags/${tag}^{}" | awk 'NR == 1 {print $1}')"
    if [[ -z "$peeled" ]]; then
        peeled="$(git ls-remote "$repository" "refs/tags/${tag}" | awk 'NR == 1 {print $1}')"
    fi
    printf '%s' "$peeled"
}

image_digest() {
    docker image inspect --format '{{index .RepoDigests 0}}' "$1" 2>/dev/null || printf 'digest-unavailable'
}

wp_cli() {
    docker run --rm \
        --network "$NETWORK" \
        --volumes-from "$WP_CONTAINER" \
        --env WORDPRESS_DB_HOST="${DB_CONTAINER}:3306" \
        --env WORDPRESS_DB_USER=wordpress \
        --env WORDPRESS_DB_PASSWORD=wordpress \
        --env WORDPRESS_DB_NAME=wordpress \
        --env WORDPRESS_CONFIG_EXTRA="$WORDPRESS_CONFIG_EXTRA" \
        --user 33:33 \
        "$WPCLI_IMAGE" wp "$@"
}

wait_for_database() {
    local attempts=0
    until docker exec "$DB_CONTAINER" mariadb-admin ping \
        --host=127.0.0.1 --user=root --password=rootpass --silent >/dev/null 2>&1; do
        attempts=$((attempts + 1))
        [[ "$attempts" -lt 60 ]] || fail "database did not become ready"
        sleep 2
    done
}

wait_for_wordpress_files() {
    local attempts=0
    until docker exec "$WP_CONTAINER" test -f /var/www/html/wp-config.php >/dev/null 2>&1; do
        attempts=$((attempts + 1))
        [[ "$attempts" -lt 60 ]] || fail "WordPress container did not create wp-config.php"
        sleep 2
    done
}

wait_for_http() {
    local attempts=0
    until curl --fail --silent --output /dev/null "$SITE_URL/wp-login.php"; do
        attempts=$((attempts + 1))
        [[ "$attempts" -lt 60 ]] || fail "WordPress HTTP endpoint did not become ready"
        sleep 2
    done
}

start_stack() {
    local phase="$1"
    CURRENT_PHASE="$phase:stack"
    NETWORK="${RUN_ID}-${phase}-net"
    WP_VOLUME="${RUN_ID}-${phase}-wp"
    DB_CONTAINER="${RUN_ID}-${phase}-db"
    WP_CONTAINER="${RUN_ID}-${phase}-wp"
    QA_DIR="$RUN_DIR/$phase"

    mkdir -p "$QA_DIR"
    chmod 0777 "$QA_DIR"
    cp "$ARTIFACT_PATH" "$QA_DIR/$ARTIFACT_FILENAME"
    if [[ -n "$PREVIOUS_ARTIFACT_PATH" && -f "$PREVIOUS_ARTIFACT_PATH" ]]; then
        cp "$PREVIOUS_ARTIFACT_PATH" "$QA_DIR/$(basename "$PREVIOUS_ARTIFACT_PATH")"
    fi

    docker network create "$NETWORK" >/dev/null
    NETWORKS+=("$NETWORK")
    docker volume create "$WP_VOLUME" >/dev/null
    VOLUMES+=("$WP_VOLUME")

    docker run -d \
        --name "$DB_CONTAINER" \
        --network "$NETWORK" \
        --env MARIADB_ROOT_PASSWORD=rootpass \
        --env MARIADB_DATABASE=wordpress \
        --env MARIADB_USER=wordpress \
        --env MARIADB_PASSWORD=wordpress \
        "$DB_IMAGE" >/dev/null
    CONTAINERS+=("$DB_CONTAINER")
    wait_for_database

    docker run -d \
        --name "$WP_CONTAINER" \
        --network "$NETWORK" \
        --publish 127.0.0.1::80 \
        --volume "$WP_VOLUME:/var/www/html" \
        --volume "$QA_DIR:/qa" \
        --env WORDPRESS_DB_HOST="${DB_CONTAINER}:3306" \
        --env WORDPRESS_DB_USER=wordpress \
        --env WORDPRESS_DB_PASSWORD=wordpress \
        --env WORDPRESS_DB_NAME=wordpress \
        --env WORDPRESS_DEBUG=1 \
        --env WORDPRESS_CONFIG_EXTRA="$WORDPRESS_CONFIG_EXTRA" \
        "$WORDPRESS_IMAGE" >/dev/null
    CONTAINERS+=("$WP_CONTAINER")
    wait_for_wordpress_files

    local port
    port="$(docker port "$WP_CONTAINER" 80/tcp | awk -F: 'NR == 1 {print $NF}')"
    assert_nonempty "$port" "Docker assigned a localhost HTTP port"
    SITE_URL="http://127.0.0.1:${port}"

    wp_cli core install \
        --url="$SITE_URL" \
        --title="ArgentWolf Email Verification QA" \
        --admin_user=admin \
        --admin_password='QA-Admin-Password-Only-123!' \
        --admin_email=admin@example.test \
        --skip-email

    docker exec "$WP_CONTAINER" mkdir -p /var/www/html/wp-content/mu-plugins
    docker cp \
        "$ROOT/tests/integration/fixtures/qa-mail-capture.php" \
        "$WP_CONTAINER:/var/www/html/wp-content/mu-plugins/qa-mail-capture.php" >/dev/null

    wait_for_http
    pass "Disposable WordPress stack is ready at $SITE_URL"
}

native_register() {
    local login="$1"
    local email="$2"
    local headers="$QA_DIR/register-${login}.headers"
    local body="$QA_DIR/register-${login}.body"
    local status

    status="$(curl --silent --show-error \
        --output "$body" \
        --dump-header "$headers" \
        --write-out '%{http_code}' \
        --data-urlencode "user_login=$login" \
        --data-urlencode "user_email=$email" \
        "$SITE_URL/wp-login.php?action=register")"

    [[ "$status" == "302" || "$status" == "303" ]] || {
        cat "$body" >&2 || true
        fail "native registration did not redirect (HTTP $status)"
    }
    grep -Eiq '^location: .*checkemail=registered' "$headers" || {
        cat "$headers" >&2 || true
        fail "native registration did not redirect to checkemail=registered"
    }
    pass "Native HTTP self-registration created $login"
}

resend_pending_user() {
    local login="$1"
    local form="$QA_DIR/resend-form.html"
    local headers="$QA_DIR/resend-${login}.headers"
    local nonce status

    curl --fail --silent --show-error \
        "$SITE_URL/wp-login.php?wrav_resend_form=1" >"$form"
    nonce="$(sed -n 's/.*name="wrav_ev_nonce" value="\([^"]*\)".*/\1/p' "$form" | head -n 1)"
    assert_nonempty "$nonce" "Public resend form contains a nonce"

    status="$(curl --silent --show-error \
        --output /dev/null \
        --dump-header "$headers" \
        --write-out '%{http_code}' \
        --data-urlencode 'action=wrav_ev_resend' \
        --data-urlencode "wrav_ev_nonce=$nonce" \
        --data-urlencode "user_login=$login" \
        "$SITE_URL/wp-admin/admin-post.php")"

    [[ "$status" == "302" || "$status" == "303" ]] || fail "public resend did not redirect (HTTP $status)"
    grep -Eiq '^location: .*wrav_resent=1' "$headers" || fail "public resend did not return its generic success redirect"
    pass "Public resend endpoint completed without account disclosure"
}

mail_count() {
    if [[ -f "$QA_DIR/mail.log" ]]; then
        wc -l <"$QA_DIR/mail.log" | tr -d ' '
    else
        printf '0'
    fi
}

assert_debug_log_clean() {
    if [[ -s "$QA_DIR/debug.log" ]]; then
        printf '%s\n' '--- WP_DEBUG log ---'
        cat "$QA_DIR/debug.log"
        fail "WP_DEBUG produced runtime output"
    fi
    pass "WP_DEBUG log is empty"
}

run_fresh_install_phase() {
    start_stack fresh
    CURRENT_PHASE="fresh:install"

    wp_cli plugin install "/qa/$ARTIFACT_FILENAME" --activate
    assert_eq "$PLUGIN_VERSION" "$(wp_cli plugin get "$SLUG" --field=version)" "Exact downloaded release ZIP installed"
    wp_cli plugin is-active "$SLUG"
    pass "Plugin is active after fresh installation"

    assert_eq "1" "$(wp_cli user meta get 1 _wrav_ev_verified)" "First activation protects the existing administrator"
    assert_eq "ok" "$(wp_cli eval '$u = wp_authenticate("admin", "QA-Admin-Password-Only-123!"); echo $u instanceof WP_User ? "ok" : "error";')" "Administrator authentication remains available"
    assert_eq "yes" "$(wp_cli eval 'echo wp_is_application_passwords_available() ? "yes" : "no";')" "Application Passwords are globally available in the local QA environment"

    wp_cli option update users_can_register 1 >/dev/null
    native_register smokeuser smokeuser@example.test
    local user_id
    user_id="$(wp_cli user get smokeuser --field=ID)"
    wp_cli user update "$user_id" --user_pass='QA-Smoke-Password-123!' >/dev/null

    assert_eq "0" "$(wp_cli user meta get "$user_id" _wrav_ev_verified)" "Native self-registration is pending"
    assert_eq "pending" "$(wp_cli eval "echo argentwolf_email_verification_get_user_verification_status(${user_id});")" "Public API reports pending status"
    assert_eq "wrav_email_not_verified" "$(wp_cli eval '$u = wp_authenticate("smokeuser", "QA-Smoke-Password-123!"); echo is_wp_error($u) ? $u->get_error_code() : "ok";')" "Pending password authentication is blocked"
    assert_eq "no" "$(wp_cli eval '$u = get_user_by("login", "smokeuser"); echo wp_is_application_passwords_available_for_user($u) ? "yes" : "no";')" "Application Passwords are unavailable to a pending user"

    [[ -s "$QA_DIR/mail.log" ]] || fail "mail capture log was not created"
    grep -Fq '"verification":true' "$QA_DIR/mail.log" || fail "verification mail was not captured"
    grep -Fq 'smokeuser@example.test' "$QA_DIR/mail.log" || fail "verification mail did not target the pending user"
    pass "Verification email was captured through wp_mail()"

    local first_url first_hash first_mail_count
    first_url="$(tr -d '\r\n' <"$QA_DIR/latest-verification-url.txt")"
    first_hash="$(wp_cli user meta get "$user_id" _wrav_ev_token_hash)"
    first_mail_count="$(mail_count)"
    assert_nonempty "$first_url" "Captured verification message contains a verification URL"
    assert_nonempty "$first_hash" "Pending account stores a token hash"

    local ordinary_mail_result ordinary_mail_count
    ordinary_mail_result="$(wp_cli eval 'echo wp_mail("smokeuser@example.test", "Ordinary QA message", "This message should be suppressed.") ? "true" : "false";')"
    ordinary_mail_count="$(mail_count)"
    assert_eq "true" "$ordinary_mail_result" "Pending-only mail is intentionally preempted as handled"
    assert_eq "$first_mail_count" "$ordinary_mail_count" "Pending-only ordinary mail never reaches the capture transport"

    resend_pending_user smokeuser
    assert_eq "$first_hash" "$(wp_cli user meta get "$user_id" _wrav_ev_token_hash)" "Immediate resend honors the cooldown and preserves the token"
    assert_eq "$first_mail_count" "$(mail_count)" "Immediate resend does not emit another verification email"

    local aged_sent_at
    aged_sent_at="$(( $(date +%s) - 600 ))"
    wp_cli user meta update "$user_id" _wrav_ev_sent_at "$aged_sent_at" >/dev/null
    resend_pending_user smokeuser

    local second_hash second_url second_mail_count
    second_hash="$(wp_cli user meta get "$user_id" _wrav_ev_token_hash)"
    second_url="$(tr -d '\r\n' <"$QA_DIR/latest-verification-url.txt")"
    second_mail_count="$(mail_count)"
    [[ "$second_hash" != "$first_hash" ]] || fail "eligible resend did not replace the token hash"
    [[ "$second_url" != "$first_url" ]] || fail "eligible resend did not replace the verification URL"
    [[ "$second_mail_count" -gt "$first_mail_count" ]] || fail "eligible resend did not emit another verification message"
    pass "Eligible resend replaces the token and emits a new verification message"

    local old_headers="$QA_DIR/old-link.headers"
    curl --silent --show-error --output /dev/null --dump-header "$old_headers" "$first_url"
    grep -Eiq '^location: .*wrav_verification=invalid' "$old_headers" || fail "replaced verification link was not rejected"
    pass "Replaced verification link is invalid"

    local new_headers="$QA_DIR/new-link.headers"
    curl --silent --show-error --output /dev/null --dump-header "$new_headers" "$second_url"
    grep -Eiq '^location: .*wrav_verified=1' "$new_headers" || fail "fresh verification link did not produce the verified redirect"

    assert_eq "1" "$(wp_cli user meta get "$user_id" _wrav_ev_verified)" "Verification activates the pending account"
    assert_eq "verified" "$(wp_cli eval "echo argentwolf_email_verification_get_user_verification_status(${user_id});")" "Public API reports verified status"
    assert_eq "" "$(wp_cli eval "echo (string) get_user_meta(${user_id}, '_wrav_ev_token_hash', true);")" "Verification deletes the token hash"
    assert_eq "ok" "$(wp_cli eval '$u = wp_authenticate("smokeuser", "QA-Smoke-Password-123!"); echo $u instanceof WP_User ? "ok" : "error:" . $u->get_error_code();')" "Verified password authentication succeeds"
    assert_eq "yes" "$(wp_cli eval '$u = get_user_by("login", "smokeuser"); echo wp_is_application_passwords_available_for_user($u) ? "yes" : "no";')" "Application Passwords become available after verification"

    wp_cli plugin deactivate "$SLUG" >/dev/null
    wp_cli plugin activate "$SLUG" >/dev/null
    assert_eq "1" "$(wp_cli user meta get "$user_id" _wrav_ev_verified)" "Deactivate/reactivate preserves verified state"

    wp_cli core verify-checksums
    pass "WordPress core verifies against upstream checksums"
    assert_debug_log_clean

    CURRENT_PHASE="fresh:plugin-check"
    wp_cli plugin install plugin-check --version="$PLUGIN_CHECK_VERSION" --activate
    wp_cli plugin check "/qa/$ARTIFACT_FILENAME"
    pass "Plugin Check static checks pass against the exact downloaded ZIP"
    wp_cli plugin check "$SLUG" --require=/var/www/html/wp-content/plugins/plugin-check/cli.php
    pass "Plugin Check runtime checks pass against the installed release"
}

run_upgrade_phase() {
    [[ -n "${UPGRADE_FROM_VERSION:-}" && -n "${PREVIOUS_ARTIFACT_URL:-}" ]] || {
        printf 'SKIP: no previous release configured for upgrade qualification.\n'
        return
    }

    start_stack upgrade
    CURRENT_PHASE="upgrade:baseline"

    local previous_filename
    previous_filename="$(basename "$PREVIOUS_ARTIFACT_PATH")"
    wp_cli plugin install "/qa/$previous_filename" --activate
    assert_eq "$UPGRADE_FROM_VERSION" "$(wp_cli plugin get "$SLUG" --field=version)" "Previous published release installed"

    wp_cli option update users_can_register 1 >/dev/null
    wp_cli user create upgradeverified upgradeverified@example.test \
        --role=subscriber --user_pass='QA-Upgrade-Verified-123!' >/dev/null
    native_register upgradepending upgradepending@example.test

    local verified_id pending_id pending_hash
    verified_id="$(wp_cli user get upgradeverified --field=ID)"
    pending_id="$(wp_cli user get upgradepending --field=ID)"
    wp_cli user update "$pending_id" --user_pass='QA-Upgrade-Pending-123!' >/dev/null
    pending_hash="$(wp_cli user meta get "$pending_id" _wrav_ev_token_hash)"

    assert_eq "1" "$(wp_cli user meta get "$verified_id" _wrav_ev_verified)" "Previous release records the trusted WP-CLI user as verified"
    assert_eq "0" "$(wp_cli user meta get "$pending_id" _wrav_ev_verified)" "Previous release records native registration as pending"
    assert_nonempty "$pending_hash" "Previous release pending account has a live token hash"

    CURRENT_PHASE="upgrade:target"
    wp_cli plugin install "/qa/$ARTIFACT_FILENAME" --force
    wp_cli plugin is-active "$SLUG"
    assert_eq "$PLUGIN_VERSION" "$(wp_cli plugin get "$SLUG" --field=version)" "Target release replaced the previous release in place"
    assert_eq "$PLUGIN_VERSION" "$(wp_cli eval '$state = get_option("wrav_ev_initialized"); echo is_array($state) && isset($state["version"]) ? $state["version"] : "missing";')" "Upgrade state records the target version"
    assert_eq "1" "$(wp_cli user meta get "$verified_id" _wrav_ev_verified)" "Upgrade preserves verified user state"
    assert_eq "0" "$(wp_cli user meta get "$pending_id" _wrav_ev_verified)" "Upgrade preserves pending user state"
    assert_eq "$pending_hash" "$(wp_cli user meta get "$pending_id" _wrav_ev_token_hash)" "Upgrade preserves an outstanding verification token"
    assert_eq "wrav_email_not_verified" "$(wp_cli eval '$u = wp_authenticate("upgradepending", "QA-Upgrade-Pending-123!"); echo is_wp_error($u) ? $u->get_error_code() : "ok";')" "Pending authentication remains blocked after upgrade"

    assert_debug_log_clean
    pass "Upgrade qualification from $UPGRADE_FROM_VERSION to $PLUGIN_VERSION passed"
}

printf '=== ArgentWolf Email Verification runtime qualification ===\n'
printf 'Started UTC: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'Harness root: %s\n' "$ROOT"
printf 'Harness commit: %s\n' "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || printf unknown)"
printf 'Target file: %s\n' "$TARGET_FILE"
printf 'Release tag: %s\n' "$RELEASE_TAG"
printf 'Release commit: %s\n' "$RELEASE_COMMIT"
printf 'Artifact URL: %s\n' "$ARTIFACT_URL"
printf 'Expected artifact SHA-256: %s\n' "$EXPECTED_SHA256"
printf 'WordPress image: %s\n' "$WORDPRESS_IMAGE"
printf 'WP-CLI image: %s\n' "$WPCLI_IMAGE"
printf 'Plugin Check version: %s\n' "$PLUGIN_CHECK_VERSION"
printf 'Database image: %s\n' "$DB_IMAGE"
printf 'Report: %s\n' "$REPORT_FILE"

CURRENT_PHASE="preflight"
require_command docker
require_command git
require_command sha256sum
require_command unzip
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    fail "either curl or wget is required"
fi
# HTTP behavioral tests use curl even when wget is the artifact downloader.
require_command curl

docker info >/dev/null
if [[ "${QA_ALLOW_DIRTY_HARNESS:-0}" != "1" ]]; then
    harness_status="$(git -C "$ROOT" status --short)"
    [[ -z "$harness_status" ]] || {
        printf '%s\n' "$harness_status"
        fail "test harness checkout is dirty; commit/stash changes or set QA_ALLOW_DIRTY_HARNESS=1 deliberately"
    }
fi
pass "Harness checkout is clean"

source_commit="$(remote_peeled_tag_commit "$SOURCE_REPOSITORY_URL" "$RELEASE_TAG")"
mirror_commit="$(remote_peeled_tag_commit "$MIRROR_REPOSITORY_URL" "$RELEASE_TAG")"
assert_eq "$RELEASE_COMMIT" "$source_commit" "Authoritative Forgejo tag resolves to the pinned release commit"
assert_eq "$RELEASE_COMMIT" "$mirror_commit" "GitHub mirror tag resolves to the same release commit"

CURRENT_PHASE="artifact-download"
download_file "$ARTIFACT_URL" "$ARTIFACT_PATH"
download_file "$CHECKSUM_URL" "$CHECKSUM_PATH"
remote_checksum="$(awk 'NF {print $1; exit}' "$CHECKSUM_PATH")"
actual_checksum="$(sha256sum "$ARTIFACT_PATH" | awk '{print $1}')"
assert_eq "$EXPECTED_SHA256" "$remote_checksum" "Published checksum matches the source-controlled release target"
assert_eq "$EXPECTED_SHA256" "$actual_checksum" "Downloaded public release artifact matches the pinned SHA-256"

printf '%s\n' '--- Release package manifest ---'
unzip -Z1 "$ARTIFACT_PATH"
unzip -t "$ARTIFACT_PATH"
expected_manifest="$(printf '%s\n' \
    "$SLUG/" \
    "$SLUG/LICENSE" \
    "$SLUG/readme.txt" \
    "$SLUG/argentwolf-email-verification.php" | sort)"
actual_manifest="$(unzip -Z1 "$ARTIFACT_PATH" | sort)"
assert_eq "$expected_manifest" "$actual_manifest" "Release ZIP contains only the expected runtime package"
archive_version="$(unzip -p "$ARTIFACT_PATH" "$SLUG/argentwolf-email-verification.php" | sed -n 's/^[[:space:]]*\*[[:space:]]*Version:[[:space:]]*//p' | head -n 1 | tr -d '\r')"
assert_eq "$PLUGIN_VERSION" "$archive_version" "Release ZIP plugin header has the target version"

if [[ -n "${UPGRADE_FROM_VERSION:-}" && -n "${PREVIOUS_ARTIFACT_URL:-}" ]]; then
    PREVIOUS_ARTIFACT_PATH="$RUN_DIR/${SLUG}-${UPGRADE_FROM_VERSION}.zip"
    download_file "$PREVIOUS_ARTIFACT_URL" "$PREVIOUS_ARTIFACT_PATH"
    printf 'Previous release SHA-256: %s\n' "$(sha256sum "$PREVIOUS_ARTIFACT_PATH" | awk '{print $1}')"
    if [[ -n "${PREVIOUS_EXPECTED_SHA256:-}" ]]; then
        assert_eq "$PREVIOUS_EXPECTED_SHA256" "$(sha256sum "$PREVIOUS_ARTIFACT_PATH" | awk '{print $1}')" "Previous release matches its pinned SHA-256"
    fi
fi

CURRENT_PHASE="docker-images"
printf '\n=== Pulling pinned runtime images ===\n'
docker pull "$WORDPRESS_IMAGE"
docker pull "$WPCLI_IMAGE"
docker pull "$DB_IMAGE"
printf 'WordPress image digest: %s\n' "$(image_digest "$WORDPRESS_IMAGE")"
printf 'WP-CLI image digest: %s\n' "$(image_digest "$WPCLI_IMAGE")"
printf 'Database image digest: %s\n' "$(image_digest "$DB_IMAGE")"
docker run --rm "$WPCLI_IMAGE" wp --info >/dev/null
pass "Pinned WP-CLI image executes the wp command"

printf '\n=== Fresh-install qualification ===\n'
run_fresh_install_phase

printf '\n=== Upgrade qualification ===\n'
run_upgrade_phase

CURRENT_PHASE="complete"
printf '\nAll configured runtime qualification checks passed.\n'
