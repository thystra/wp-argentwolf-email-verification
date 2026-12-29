<?php
/**
 * Dependency-free verification-contract tests.
 *
 * File: tests/run.php
 */

$root     = dirname( __DIR__ );
$failures = array();

$assert = static function ( bool $condition, string $message ) use (
	&$failures
): void {
	if ( ! $condition ) {
		$failures[] = $message;
	}
};

$main     = file_get_contents(
	$root . '/argentwolf-email-verification.php'
);
$readme   = file_get_contents( $root . '/readme.txt' );
$composer = json_decode(
	(string) file_get_contents( $root . '/composer.json' ),
	true
);
$workflow        = file_get_contents( $root . '/.forgejo/workflows/ci.yml' );
$build_release   = file_get_contents( $root . '/scripts/build-release.sh' );
$runtime_harness = file_get_contents(
	$root . '/tests/integration/wordpress-release-smoke.sh'
);
$legacy          = file_get_contents(
	$root . '/docs/legacy-api-deprecation.md'
);

preg_match(
	'/^[\h]*\*[\h]+Version:[\h]*(\S+)[\h]*$/m',
	(string) $main,
	$header
);
preg_match(
	'/^Stable tag:[\h]*(\S+)[\h]*$/m',
	(string) $readme,
	$stable
);

$assert(
	'1.0.3' === ( $header[1] ?? null ),
	'Plugin header version must be 1.0.3.'
);
$assert(
	'1.0.3' === ( $stable[1] ?? null ),
	'Stable Tag must be 1.0.3.'
);
$assert(
	str_contains(
		(string) $main,
		'Plugin Name: ArgentWolf Email Verification'
	),
	'Plugin display name must remain canonical.'
);
$assert(
	str_contains(
		(string) $main,
		'Plugin URI: https://forgejo.argentwolf.org/alan/wp-plugin-argentwolf-email-verification'
	),
	'Plugin URI must point to the authoritative Forgejo repository.'
);
$assert(
	str_contains(
		(string) $main,
		'Author URI: https://forgejo.argentwolf.org/alan'
	),
	'Author URI must point to the Forgejo profile.'
);
$assert(
	str_contains(
		(string) $main,
		'function argentwolf_email_verification_is_user_verified'
	),
	'Boolean verification API must remain public.'
);
$assert(
	str_contains(
		(string) $main,
		'function argentwolf_email_verification_get_user_verification_status'
	),
	'Status verification API must remain public.'
);
$assert(
	str_contains(
		(string) $main,
		"'argentwolf_email_verification_user_verified'"
	),
	'Canonical verified action must remain available.'
);
$assert(
	str_contains( (string) $main, 'private const META_VERIFIED' ),
	'Legacy verification metadata must remain encapsulated.'
);
$assert(
	'>=8.4' === ( $composer['require']['php'] ?? null ),
	'Composer runtime floor must be PHP 8.4 or later.'
);
$assert(
	'8.4.0' === (
		$composer['config']['platform']['php'] ?? null
	),
	'Composer dependency resolution must target PHP 8.4.'
);
$assert(
	'^9.6.16' === (
		$composer['require-dev']['phpunit/phpunit'] ?? null
	),
	'WordPress 7.2 integration must use PHPUnit 9.6.'
);
$assert(
	str_contains( (string) $workflow, "php-version: '8.5'" ),
	'CI must use PHP 8.5 for fixed-version jobs.'
);
$assert(
	str_contains( (string) $workflow, "- '8.5'" ),
	'CI must exercise PHP 8.5.'
);
$assert(
	str_contains( (string) $workflow, "- '8.6'" ),
	'CI must exercise PHP 8.6.'
);
$assert(
	! str_contains( (string) $workflow, "- '8.4'" ) && ! str_contains( (string) $workflow, "php-version: '8.4'" ),
	'CI must not use PHP 8.4.'
);
$assert(
	! str_contains( (string) $workflow, "- '7.4'" ),
	'CI must not advertise unsupported PHP 7.4.'
);
$assert(
	3 === substr_count( (string) $workflow, 'runs-on: forgejo-workstation' ),
	'All three Forgejo CI jobs must target the forgejo-workstation runner label.'
);
$assert(
	! str_contains( (string) $workflow, 'runs-on: ubuntu-latest' ),
	'Forgejo CI must not target GitHub-hosted ubuntu-latest runners.'
);
$assert(
	str_contains( (string) $workflow, 'WordPress 7.2 integration' ),
	'CI must exercise the WordPress 7.2 integration suite.'
);
$assert(
	str_contains( (string) $workflow, 'mysql:3306' ),
	'Forgejo WordPress integration tests must address the MySQL service by name.'
);
$assert(
	str_contains(
		(string) $workflow,
		'https://data.forgejo.org/actions/checkout@'
	),
	'CI checkout must use the Forgejo-hosted checkout action.'
);
$assert(
	str_contains(
		(string) $workflow,
		'https://code.forgejo.org/actions/upload-artifact@'
	),
	'CI artifact upload must use the Forgejo-compatible upload action.'
);
$assert(
	str_contains( (string) $build_release, 'cd "$DIST"' )
		&& str_contains( (string) $build_release, 'sha256sum "$(basename "$archive")"' ),
	'Release checksums must be generated from inside dist with a portable ZIP basename.'
);
$assert(
	! str_contains( (string) $build_release, 'sha256sum "$archive" > "$archive.sha256"' ),
	'Release checksums must not record an absolute build-workspace path.'
);
$assert(
	str_contains(
		(string) $runtime_harness,
		'"$WPCLI_IMAGE" wp "$@"'
	),
	'Runtime qualification must invoke the wp executable explicitly in the WP-CLI image.'
);
$assert(
	2 === substr_count(
		(string) $runtime_harness,
		'--env WORDPRESS_CONFIG_EXTRA="$WORDPRESS_CONFIG_EXTRA"'
	),
	'Runtime qualification must pass the same WordPress config extras to the web and WP-CLI containers.'
);
$assert(
	str_contains( (string) $runtime_harness, 'WP_ENVIRONMENT_TYPE' )
		&& str_contains(
			(string) $runtime_harness,
			'wp_is_application_passwords_available()'
		),
	'Runtime qualification must enable and verify core Application Password availability before per-user checks.'
);
$assert(
	str_contains(
		(string) $legacy,
		'No removal before 1.0.0'
	),
	'Legacy-hook policy must prohibit pre-1.0 removal.'
);

if ( array() !== $failures ) {
	foreach ( $failures as $failure ) {
		fwrite( STDERR, "FAIL: {$failure}\n" );
	}

	exit( 1 );
}

fwrite(
	STDOUT,
	"All dependency-free verification-contract tests passed.\n"
);

// EOF: tests/run.php
