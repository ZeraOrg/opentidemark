#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Checks a personal access token used by the workflows (SPEC §17.4), so an expired or
# under-privileged one is reported by name instead of as an obscure git or API error.
#
#   CHECK_TOKEN=<token> scripts/token-check.sh access <secret name> <owner/repo>
#       Fails when GitHub rejects the token or it may not push to the repository.
#   CHECK_TOKEN=<token> scripts/token-check.sh expiry <secret name>
#       Warns when the token expires within 21 days and fails within 7 (a failed run mails the
#       owner), meant as the last step of a workflow so the work itself is still done.
set -euo pipefail

readonly api="${GITHUB_API_URL:-https://api.github.com}"
readonly warn_days=21
readonly fail_days=7
readonly day_seconds=86400

mode="${1:?mode}"
name="${2:?secret name}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
	echo "::error title=$name::$*"
	exit 1
}

request() { # <path>: prints the HTTP status; headers and body go to $work
	# The token is passed on stdin, so it never appears in the process list.
	printf 'header = "Authorization: Bearer %s"\n' "$CHECK_TOKEN" |
		curl -sS --retry 3 --max-time 30 -K - -D "$work/headers" -o "$work/body" -w '%{http_code}' "$api/$1"
}

[[ -n "${CHECK_TOKEN:-}" ]] || fail "the secret $name is not set"

case "$mode" in
access)
	repo="${3:?repository}"
	status="$(request "repos/$repo")"
	case "$status" in
	200) ;;
	401) fail "GitHub rejected $name: it has expired or was revoked; create a new token and replace the secret" ;;
	*) fail "$name cannot read $repo (HTTP $status): check the token's repository access" ;;
	esac
	[[ "$(jq -r '.permissions.push // false' "$work/body")" == true ]] ||
		fail "$name may not write to $repo: give the token Contents (and Workflows) read and write"
	;;
expiry)
	status="$(request rate_limit)"
	[[ "$status" == 200 ]] || fail "GitHub rejected $name (HTTP $status): it has expired or was revoked"
	expires="$(sed -n 's/^github-authentication-token-expiration: *//Ip' "$work/headers" | tr -d '\r')"
	if [[ -z "$expires" ]]; then
		echo "$name does not expire"
		exit 0
	fi
	days=$((($(date -d "$expires" +%s) - $(date +%s)) / day_seconds))
	if ((days < fail_days)); then
		fail "$name expires in $days days ($expires): create a new token and replace the secret now"
	elif ((days < warn_days)); then
		echo "::warning title=$name::$name expires in $days days ($expires)"
	else
		echo "$name is valid for $days more days"
	fi
	;;
*)
	echo "usage: $0 access <secret name> <owner/repo> | expiry <secret name>" >&2
	exit 2
	;;
esac
