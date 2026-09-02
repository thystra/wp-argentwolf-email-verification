<?php
/**
 * Plugin Name: ArgentWolf Email Verification QA Mail Capture
 * Description: Test-only MU plugin that records wp_mail() calls during disposable runtime qualification.
 */

if ( ! defined( 'ABSPATH' ) ) {
	exit;
}

add_filter(
	'pre_wp_mail',
	static function ( $preempt, array $atts ) {
		if ( null !== $preempt ) {
			return $preempt;
		}

		$to = $atts['to'] ?? array();
		$to = is_array( $to ) ? array_values( array_map( 'strval', $to ) ) : array( (string) $to );
		$subject = isset( $atts['subject'] ) ? (string) $atts['subject'] : '';
		$message = isset( $atts['message'] ) ? (string) $atts['message'] : '';
		$url = '';

		if ( preg_match( '~https?://[^\\s]+wrav_ev_action=wrav_verify_email[^\\s]+~', $message, $matches ) ) {
			$url = rtrim( $matches[0], "\\r\\n" );
		}

		$entry = array(
			'timestamp'    => gmdate( 'c' ),
			'to'           => $to,
			'subject'      => $subject,
			'verification' => '' !== $url,
		);

		file_put_contents(
			'/qa/mail.log',
			wp_json_encode( $entry, JSON_UNESCAPED_SLASHES ) . "\n",
			FILE_APPEND | LOCK_EX
		);

		if ( '' !== $url ) {
			file_put_contents( '/qa/latest-verification-url.txt', $url . "\n", LOCK_EX );
		}

		// The disposable QA environment deliberately captures rather than delivers mail.
		return true;
	},
	PHP_INT_MAX,
	2
);

// EOF: tests/integration/fixtures/qa-mail-capture.php
