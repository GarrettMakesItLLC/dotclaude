#!/usr/bin/env bash
# Self-test for dot-sync-auto.sh. A stub stands in for dot-sync.sh and every
# scenario uses a throwaway state dir, so nothing real is pulled or built.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/dot-sync-auto.sh"
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
stub="$tmp/stub.sh"
cat >"$stub" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$DOT_SYNC_STATE_DIR/calls"
[ "${STUB_FAIL:-0}" = 1 ] && exit 1
exit 0
STUB
chmod +x "$stub"

run() { # run <mode> [env...] — unsets CLAUDECODE unless the caller sets it
  local mode="$1"; shift
  env -u CLAUDECODE DOT_SYNC_STATE_DIR="$state" DOT_SYNC_BIN="$stub" "$@" bash "$SCRIPT" "$mode"
}
wait_for() { local _; for _ in $(seq 1 50); do [ -e "$1" ] && return 0; sleep 0.1; done; return 1; }

state="$tmp/s1"
run pre-claude; rc=$?
[ "$rc" = 0 ] && ok "pre-claude exits 0" || bad "pre-claude exit $rc"
grep -qx -- "--skip-checks --no-repos" "$state/calls" && ok "pre-claude pulls dot repos only" || bad "pre-claude args: $(cat "$state/calls" 2>/dev/null)"
run pre-claude
[ "$(wc -l <"$state/calls")" = 1 ] && ok "pre-claude throttled within TTL" || bad "pre-claude ran twice inside TTL"

state="$tmp/s2"
run background
wait_for "$state/bg.stamp" && ok "background completes detached" || bad "background never finished"
grep -qx -- "--fix --build-mcp --kb" "$state/calls" && ok "background runs fix+mcp+kb" || bad "background args: $(cat "$state/calls" 2>/dev/null)"
[ ! -e "$state/needs-human" ] && ok "success leaves no needs-human marker" || bad "marker on success"
run background
sleep 0.3
[ "$(wc -l <"$state/calls")" = 1 ] && ok "background throttled within TTL" || bad "background ran twice inside TTL"

state="$tmp/s3"
run background STUB_FAIL=1
wait_for "$state/bg.stamp" && [ -s "$state/needs-human" ] && ok "failure writes needs-human" || bad "no needs-human after failure"
run status | grep -q "needs a human" && ok "status reports it" || bad "status silent"

state="$tmp/s4"
run pre-claude CLAUDECODE=1
[ ! -e "$state/calls" ] && ok "skipped inside a Claude process" || bad "ran inside Claude"
run pre-claude DOT_SYNC_AUTO_OFF=1
[ ! -e "$state/calls" ] && ok "DOT_SYNC_AUTO_OFF disables" || bad "ignored DOT_SYNC_AUTO_OFF"

state="$tmp/s5"
mkdir -p "$state"; exec 7>"$state/pre.lock"; flock -n 7
run pre-claude
[ ! -e "$state/calls" ] && ok "does not queue behind a running sync" || bad "ran despite lock"
exec 7>&-

bash "$SCRIPT" bogus >/dev/null 2>&1; [ $? = 0 ] && ok "bad mode still exits 0" || bad "bad mode exit non-zero"

[ "$fail" = 0 ] && echo "dot-sync-auto.test: all passed" || echo "dot-sync-auto.test: FAILURES"
exit "$fail"
