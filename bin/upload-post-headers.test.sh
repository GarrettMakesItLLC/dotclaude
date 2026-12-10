#!/usr/bin/env bash
# Self-test for upload-post-headers.sh, on a fake HOME with fake keys.
#   bash bin/upload-post-headers.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI="$HERE/upload-post-headers.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
export HOME="$TMP"
unset UPLOAD_POST_API_KEY BASH_ENV

want() { [ "$2" = "$3" ] || { echo "FAIL ($1): $3"; fail=1; }; }

out="$("$CLI" 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] || { echo "FAIL (no key): rc=$rc $out"; fail=1; }

mkdir -p "$TMP/.musclebuddy" "$TMP/.config/secrets"
echo "export UPLOAD_POST_API_KEY='from-ops'" >"$TMP/.musclebuddy/ops.env"
want "ops.env, headless" '{"Authorization":"ApiKey from-ops"}' "$("$CLI")"
echo 'UPLOAD_POST_API_KEY="from.secrets"' >"$TMP/.config/secrets/upload-post.env"
want "secrets file first" '{"Authorization":"ApiKey from.secrets"}' "$("$CLI")"
want "environment first" '{"Authorization":"ApiKey from-env"}' "$(UPLOAD_POST_API_KEY=from-env "$CLI")"
want "base64url JWT" '{"Authorization":"ApiKey aa_b.cc-d.e_f"}' "$(UPLOAD_POST_API_KEY=aa_b.cc-d.e_f "$CLI")"
out="$(UPLOAD_POST_API_KEY='a"b' "$CLI" 2>/dev/null)"; rc=$?
[ "$rc" = 1 ] && [ -z "$out" ] || { echo "FAIL (unsafe key): rc=$rc"; fail=1; }

[ "$fail" = 0 ] && echo "upload-post-headers: all cases passed"
exit "$fail"
