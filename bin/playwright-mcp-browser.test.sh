#!/usr/bin/env bash
# Self-test for playwright-mcp-browser.sh, on a fake HOME with a fake npx cache
# and a stub npx, so nothing is downloaded.
#   bash bin/playwright-mcp-browser.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI="$HERE/playwright-mcp-browser.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

unset BASH_ENV npm_config_cache
export HOME="$TMP/home" PLAYWRIGHT_BROWSERS_PATH="$TMP/browsers" NPX_LOG="$TMP/npx.log"
mkdir -p "$HOME" "$TMP/bin" "$TMP/browsers"
printf '#!/bin/sh\necho "$PWD: $*" >"$NPX_LOG"\nexit "${NPX_RC:-0}"\n' >"$TMP/bin/npx"
chmod +x "$TMP/bin/npx"
export PATH="$TMP/bin:$PATH"

run() { OUT="$("$CLI" "$@" 2>&1)"; RC=$?; }
register() { printf '{"mcpServers":{"playwright":{"command":"npx","args":["-y","%s","--browser","chromium"]}}}' "$1" >"$HOME/.claude.json"; }
fetched() { # <dir> <spec> <revision>
  local d="$HOME/.npm/_npx/$1"
  mkdir -p "$d/node_modules/playwright-core"
  printf '{"_npx":{"packages":["%s"]}}' "$2" >"$d/package.json"
  printf '{"browsers":[{"name":"webkit","revision":"1"},{"name":"chromium","revision":"%s"}]}' "$3" >"$d/node_modules/playwright-core/browsers.json"
}

echo "playwright-mcp-browser: check"
run
[ "$RC" = 2 ] && grep -q 'not registered' <<<"$OUT" && ok "no registration: cannot tell" || bad "rc=$RC $OUT"
register '@playwright/mcp@latest'
fetched old '@playwright/mcp' 1252
run
[ "$RC" = 2 ] && grep -q 'has not fetched' <<<"$OUT" && ok "another spec's cache entry is not used" || bad "rc=$RC $OUT"
fetched cur '@playwright/mcp@latest' 1259
mkdir -p "$TMP/browsers/chromium-1252" "$TMP/browsers/chromium-1260"
touch "$TMP/browsers/chromium-1252/INSTALLATION_COMPLETE" "$TMP/browsers/chromium-1260/INSTALLATION_COMPLETE"
run
[ "$RC" = 1 ] && grep -q 'launches chromium-1259, which is not installed' <<<"$OUT" && tail -n 1 <<<"$OUT" | grep -q 'playwright-mcp-browser.sh --install$' \
  && ok "neighbouring revisions do not satisfy it; the fix is the last line" || bad "rc=$RC $OUT"
mkdir -p "$TMP/browsers/chromium-1259"
run
[ "$RC" = 1 ] && ok "a build without its completion marker is missing" || bad "rc=$RC $OUT"
touch "$TMP/browsers/chromium-1259/INSTALLATION_COMPLETE"
run
[ "$RC" = 0 ] && ok "the exact revision passes" || bad "rc=$RC $OUT"
[ ! -e "$NPX_LOG" ] && ok "a check never runs npx" || bad "npx ran: $(cat "$NPX_LOG")"

echo "playwright-mcp-browser: --install"
register '@playwright/mcp@0.0.88'
run --install
[ "$RC" = 0 ] && [ "$(cat "$NPX_LOG")" = '/: -y @playwright/mcp@0.0.88 install-browser chrome-for-testing' ] \
  && ok "installs through the registered spec, outside any project" || bad "rc=$RC $(cat "$NPX_LOG")"
rm "$HOME/.claude.json"
NPX_RC=3 run --install
[ "$RC" = 3 ] && grep -q '@playwright/mcp@latest install-browser' "$NPX_LOG" && ok "unregistered: the default spec; a failure keeps its status" || bad "rc=$RC $(cat "$NPX_LOG")"
run --bogus
[ "$RC" = 64 ] && ok "an unknown flag is refused" || bad "rc=$RC"

exit "$fail"
