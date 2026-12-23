#!/usr/bin/env bash
# Self-test for doctor.sh on a fixture repo, with stub optional CLIs so nothing
# slow or networked runs: the npm-ls classifier, manifest-driven checks and env
# files, the three-state tool probe, the worktree `.env` exemption, and the exit
# status (warnings alone pass, any blocker fails).
#   bash bin/doctor.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOC="$HERE/doctor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

unset BASH_ENV REPO_MANIFEST DATABASE_URL
export HOME="$TMP/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME" "$TMP/bin"
for t in jq shellcheck vercel corepack; do printf '#!/bin/sh\nexit 0\n' >"$TMP/bin/$t"; done
printf '#!/bin/sh\n[ -n "${PSQL_OUT:-}" ] && printf "%%s\\n" "$PSQL_OUT"\nexit 0\n' >"$TMP/bin/psql"   # answers like the server when PSQL_OUT is set
printf '#!/bin/sh\nexit 127\n' >"$TMP/bin/railway"   # a shim whose binary never arrived
chmod +x "$TMP/bin/"*
export PATH="$TMP/bin:$PATH"

echo "doctor: --classify-npm-ls"
cat >"$TMP/lock.json" <<'J'
{ "packages": { "node_modules/@wasm/opt": { "optional": true }, "node_modules/stray": {} } }
J
out="$(printf '%s' '{"dependencies":{"@wasm/opt":{"extraneous":true},"stray":{"extraneous":true},"bad":{"invalid":true},"fine":{}}}' | "$DOC" --classify-npm-ls "$TMP/lock.json")"
grep -qx 'warn @wasm/opt extraneous' <<<"$out" && grep -qx 'block stray extraneous' <<<"$out" && grep -qx 'block bad invalid' <<<"$out" && ! grep -q fine <<<"$out" \
  && ok "optional residue warns; other extraneous and invalid block" || bad "classify: $out"

R="$TMP/repo"
git init -q -b main "$R"
mkdir -p "$R/.claude"
cat >"$R/.claude/repo.json" <<'J'
{ "stateDir": "~/.demo",
  "doctor": {
    "envFiles": [ { "path": ".env", "fix": "copy .env.example" }, { "path": "apps/web/.env.local", "fix": "vercel env pull" } ],
    "checks": [ { "name": "soft thing", "run": "test -f soft", "fix": "touch soft", "severity": "warn" },
                { "name": "hard thing", "run": "test -f hard", "fix": "touch hard" } ] } }
J
git -C "$R" add . && git -C "$R" commit -q -m init
run() { OUT="$(cd "${RUN_DIR:-$R}" && "$DOC" 2>&1)"; RC=$?; }

echo "doctor: a failing blocking check fails the run"
run
[ "$RC" = 1 ] && grep -q '✗.*hard thing' <<<"$OUT" && grep -q 'touch hard' <<<"$OUT" && ok "blocker reported with its fix" || bad "rc=$RC $OUT"
grep -q '!.*soft thing' <<<"$OUT" && ok "a warn-severity check warns" || bad "soft: $OUT"
grep -q '!.*apps/web/.env.local missing' <<<"$OUT" && grep -q 'vercel env pull' <<<"$OUT" && ok "missing env file warns with the manifest's fix" || bad "env: $OUT"
grep -q 'railway present on PATH but NOT RUNNABLE' <<<"$OUT" && ok "a tool that cannot report its version is flagged, not called present" || bad "railway: $OUT"
grep -q 'agent shell credentials not built' <<<"$OUT" && ok "missing agent.env noted" || bad "agent.env: $OUT"

echo "doctor: warnings alone pass"
touch "$R/hard"
run
[ "$RC" = 0 ] && grep -q 'warning(s), nothing blocking' <<<"$OUT" && ok "exit 0 with warnings" || bad "rc=$RC $OUT"

echo "doctor: a bare DATABASE_URL in the shell warns"
OUT="$(cd "$R" && DATABASE_URL=postgres://x "$DOC" 2>&1)"
grep -q 'DATABASE_URL is exported' <<<"$OUT" && ok "flagged" || bad "$OUT"

echo "doctor: an ambient production URL must not connect as a role that reads health data"
cat >"$R/.claude/repo.json" <<'J'
{ "stateDir": "~/.demo",
  "doctor": {
    "envFiles": [ { "path": ".env", "fix": "copy .env.example" } ],
    "ambientProd": { "vars": ["DM_PROD_DIRECT_URL", "DM_PROD_READONLY_URL"], "healthTable": "vital_readings" },
    "checks": [] } }
J
amb() { OUT="$(cd "$R" && env "$@" "$DOC" 2>&1)"; RC=$?; }
amb -u DM_PROD_DIRECT_URL -u DM_PROD_READONLY_URL
grep -q 'no ambient production database URL' <<<"$OUT" && ok "nothing exported: passes" || bad "none: $OUT"
amb DM_PROD_DIRECT_URL=postgres://u:secretpw@h/db 'PSQL_OUT=postgres|t|t'
[ "$RC" = 1 ] && grep -q '✗.*DM_PROD_DIRECT_URL connects as postgres and can read vital_readings' <<<"$OUT" && ok "the owner role fails the run" || bad "postgres: rc=$RC $OUT"
! grep -q secretpw <<<"$OUT" && ok "the URL is never printed" || bad "url leaked: $OUT"
amb DM_PROD_DIRECT_URL=postgres://u:p@h/db 'PSQL_OUT=app_owner|t|t'
[ "$RC" = 1 ] && grep -q 'connects as app_owner and can read vital_readings' <<<"$OUT" && ok "a BYPASSRLS role with SELECT fails" || bad "bypassrls: rc=$RC $OUT"
amb DM_PROD_READONLY_URL=postgres://u:p@h/db 'PSQL_OUT=readonly|f|f'
grep -q '✓.*DM_PROD_READONLY_URL connects as readonly, which cannot read vital_readings' <<<"$OUT" && ok "a role without SELECT passes" || bad "readonly: $OUT"
amb DM_PROD_READONLY_URL=postgres://u:p@h/db
grep -q 'DM_PROD_READONLY_URL did not answer' <<<"$OUT" && ! grep -q '✗.*DM_PROD' <<<"$OUT" && ok "an unreachable server is noted, not a failure" || bad "silent: $OUT"
git -C "$R" show HEAD:.claude/repo.json >"$R/.claude/repo.json"

echo "doctor: in a worktree, a missing root .env is expected"
git -C "$R" worktree add -q "$R/.worktrees/w" -b w
touch "$R/.worktrees/w/hard"
RUN_DIR="$R/.worktrees/w" run
grep -q 'no root .env — correct in a worktree' <<<"$OUT" && ! grep -q '! .env missing' <<<"$OUT" && ok "noted, not warned" || bad "$OUT"

echo "doctor: an absolute core.hooksPath into the main checkout is a blocker (#625)"
main_abs="$(cd "$R" && pwd -P)"
mkdir -p "$R/.husky/_"
git -C "$R" config core.hooksPath "$main_abs/.husky/_"
RUN_DIR="$R/.worktrees/w" run
[ "$RC" = 1 ] && grep -q '✗.*core.hooksPath is absolute' <<<"$OUT" && grep -q 'config core.hooksPath .husky/_' <<<"$OUT" \
  && ok "flagged from a worktree, with the relative fix" || bad "absolute hooksPath: rc=$RC $OUT"
run
grep -q '✗.*core.hooksPath is absolute' <<<"$OUT" && ok "flagged from the main checkout too" || bad "absolute in main: $OUT"
git -C "$R" config core.hooksPath .husky/_
run
grep -q '✓.*git hooks active (.husky/_)' <<<"$OUT" && ok "the relative path passes" || bad "relative: $OUT"
git -C "$R" config core.hooksPath "$main_abs/.git/hooks"
run
! grep -q 'core.hooksPath is absolute' <<<"$OUT" && ok "the shared .git/hooks directory is not flagged" || bad "git dir: $OUT"
git -C "$R" config --unset core.hooksPath
rmdir "$R/.husky/_" "$R/.husky"

echo "doctor: NODE_AUTH_TOKEN is judged by a registry GET, not by its source"
cat >"$TMP/registry.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        auth = self.headers.get("Authorization")
        self.send_response(200 if auth == "Bearer tok_good" else 403 if auth else 401); self.end_headers()
srv = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 "$TMP/registry.py" "$TMP/port" & REG=$!
trap 'kill "$REG" 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
PROBE_PORT="$(cat "$TMP/port")"
export DOCTOR_PACKAGES_PROBE_URL="http://127.0.0.1:$PROBE_PORT/pkg" NO_PROXY=127.0.0.1 no_proxy=127.0.0.1
echo '//npm.pkg.github.com/:_authToken=${NODE_AUTH_TOKEN}' >"$R/.npmrc"
tokrun() { OUT="$(cd "$R" && NODE_AUTH_TOKEN="$1" "$DOC" 2>&1)"; }
tokrun tok_good
grep -q 'NODE_AUTH_TOKEN reads @garrettmakesitllc packages' <<<"$OUT" && ok "an accepted token passes" || bad "good: $OUT"
tokrun tok_bad_value
grep -q 'NODE_AUTH_TOKEN is rejected.*HTTP 403' <<<"$OUT" && ok "a rejected token warns with the status" || bad "bad: $OUT"
! grep -q 'tok_bad_value' <<<"$OUT" && ok "the token is never printed" || bad "token leaked: $OUT"
OUT="$(cd "$R" && env -u NODE_AUTH_TOKEN "$DOC" 2>&1)"
grep -q 'NODE_AUTH_TOKEN is unset' <<<"$OUT" && ok "an empty token warns" || bad "unset: $OUT"
# #563: with the shell holding nothing, a token file is a source: gmi.env, the
# repo's own <stateDir>/agent.env, both, or neither.
mkdir -p "$HOME/.config/secrets" "$HOME/.demo"
noenv() { OUT="$(cd "$R" && env -u NODE_AUTH_TOKEN "$DOC" 2>&1)"; }
echo 'export NODE_AUTH_TOKEN=tok_good' >"$HOME/.config/secrets/gmi.env"
noenv
grep -q 'NODE_AUTH_TOKEN from ~/.config/secrets/gmi.env reads' <<<"$OUT" && ok "gmi.env only: its token is probed" || bad "gmi only: $OUT"
rm "$HOME/.config/secrets/gmi.env"
echo "export NODE_AUTH_TOKEN='tok_good'" >"$HOME/.demo/agent.env"
noenv
grep -q 'NODE_AUTH_TOKEN from ~/.demo/agent.env reads' <<<"$OUT" && ok "agent.env only: its token is probed" || bad "agent only: $OUT"
echo 'export NODE_AUTH_TOKEN=tok_good' >"$HOME/.config/secrets/gmi.env"
noenv
grep -q 'NODE_AUTH_TOKEN from ~/.config/secrets/gmi.env reads' <<<"$OUT" && ! grep -q tok_good <<<"$OUT" && ok "both: gmi.env is read first, and the token is not printed" || bad "both: $OUT"
rm "$HOME/.config/secrets/gmi.env" "$HOME/.demo/agent.env"
noenv
grep -q 'NODE_AUTH_TOKEN is unset and no token file' <<<"$OUT" && ok "neither: warns" || bad "neither: $OUT"
OUT="$(cd "$R" && NODE_AUTH_TOKEN=tok_good DOCTOR_PACKAGES_PROBE_URL=http://127.0.0.1:1/x "$DOC" 2>&1)"
grep -q 'registry check was inconclusive' <<<"$OUT" && ok "an unreachable registry is inconclusive, not a rejection" || bad "unreachable: $OUT"

# The upload-post MCP needs a headers helper that finds a key; a static header
# goes out empty from a headless session (#529, #645).
unset UPLOAD_POST_API_KEY
mkdir -p "$HOME/.config/secrets"
echo '{"mcpServers":{"upload-post":{"type":"http"}}}' >"$HOME/.claude.json"
run
grep -q 'registered with a static header' <<<"$OUT" && ok "a static-header registration warns" || bad "upload-post static: $OUT"
echo '{"mcpServers":{"upload-post":{"type":"http","headersHelper":"x"}}}' >"$HOME/.claude.json"
run
grep -q 'no UPLOAD_POST_API_KEY can be found' <<<"$OUT" && ok "a helper with no key warns" || bad "upload-post no key: $OUT"
echo 'UPLOAD_POST_API_KEY=up_fake_value_123' >"$HOME/.config/secrets/upload-post.env"
run
grep -q 'headers helper finds a key' <<<"$OUT" && ! grep -q 'up_fake_value_123' <<<"$OUT" \
  && ok "a findable key passes, and is never printed" || bad "upload-post present: $OUT"
rm "$HOME/.config/secrets/upload-post.env"
echo '{"mcpServers":{}}' >"$HOME/.claude.json"
run
! grep -q 'UPLOAD_POST_API_KEY' <<<"$OUT" && ok "no upload-post MCP, no check" || bad "upload-post absent: $OUT"

# The Playwright MCP's own browser revision, not just any Chromium (#676).
! grep -q 'Playwright MCP' <<<"$OUT" && ok "no playwright MCP, no line" || bad "playwright absent: $OUT"
echo '{"mcpServers":{"playwright":{"command":"npx","args":["-y","@playwright/mcp@latest"]}}}' >"$HOME/.claude.json"
npxd="$HOME/.npm/_npx/x"; mkdir -p "$npxd/node_modules/playwright-core" "$TMP/browsers/chromium-41"
echo '{"_npx":{"packages":["@playwright/mcp@latest"]}}' >"$npxd/package.json"
echo '{"browsers":[{"name":"chromium","revision":"42"}]}' >"$npxd/node_modules/playwright-core/browsers.json"
export PLAYWRIGHT_BROWSERS_PATH="$TMP/browsers"; unset npm_config_cache
run
grep -q '!.*Playwright MCP cannot launch.*chromium-42' <<<"$OUT" && grep -q 'playwright-mcp-browser.sh --install' <<<"$OUT" && ok "a missing browser build warns with the install command" || bad "playwright missing: $OUT"
mkdir -p "$TMP/browsers/chromium-42"; touch "$TMP/browsers/chromium-42/INSTALLATION_COMPLETE"
run
grep -q '✓.*Playwright MCP.*chromium-42' <<<"$OUT" && ok "the installed build passes" || bad "playwright present: $OUT"

exit "$fail"
