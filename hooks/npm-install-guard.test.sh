#!/usr/bin/env bash
# Self-test for npm-install-guard.sh against fixture repos, a stub `npm`, and a
# local stub of the GitHub Packages registry: the lockfile-pin rule (blocks a
# rewriting command under the wrong npm major, allows `npm ci`, the corepack
# path and an unpinned repo, refuses `npx npm@<pin>`), and the token rule
# (empty, gh-derived, invalid and valid tokens; files a login shell would source).
#   bash hooks/npm-install-guard.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/npm-install-guard.sh"
TMP="$(mktemp -d)"
fail=0

unset BASH_ENV NODE_AUTH_TOKEN GITHUB_TOKEN
export HOME="$TMP/home" TMPDIR="$TMP" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
mkdir -p "$HOME" "$TMP/bin"
printf '#!/bin/sh\n[ "$1" = --version ] && echo 11.4.0\n' >"$TMP/bin/npm"
printf '#!/bin/sh\n[ "$1 $2" = "auth token" ] && echo gho_fromgh\n' >"$TMP/bin/gh"
chmod +x "$TMP/bin/npm" "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

cat >"$TMP/registry.py" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_HEAD(self): self.do_GET()
    def do_GET(self):
        ok = self.headers.get("Authorization") == "Bearer ghp_good"
        self.send_response(200 if ok else 401); self.end_headers()
srv = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 "$TMP/registry.py" "$TMP/port" & REG=$!
trap 'kill "$REG" 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
NPM_TOKEN_PROBE_URL="http://127.0.0.1:$(cat "$TMP/port")/pkg"
export NPM_TOKEN_PROBE_URL NO_PROXY=127.0.0.1 no_proxy=127.0.0.1

PINNED="$TMP/pinned"; mkdir -p "$PINNED"
echo '{ "name": "p", "packageManager": "npm@10.8.2" }' >"$PINNED/package.json"
echo '//npm.pkg.github.com/:_authToken=${NODE_AUTH_TOKEN}' >"$PINNED/.npmrc"
FREE="$TMP/free"; mkdir -p "$FREE"
echo '{ "name": "f" }' >"$FREE/package.json"

check() {
  local want="$1" dir="$2" cmd="$3" got
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$cmd" "$dir" \
    | (cd "$dir" && "$GUARD") >/dev/null 2>&1
  got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL: want exit $want, got $got in $(basename "$dir") (NODE_AUTH_TOKEN=${NODE_AUTH_TOKEN:-unset}): $cmd"
    fail=1
  fi
}

echo "npm-install-guard: token rule"
check 2 "$PINNED" "npm ci"
check 2 "$PINNED" 'NODE_AUTH_TOKEN="$(gh auth token)" npm ci'
check 0 "$FREE" "npm ci"
export NODE_AUTH_TOKEN=ghp_bad
check 2 "$PINNED" "npm ci"
export NODE_AUTH_TOKEN=ghp_good
check 0 "$PINNED" "npm ci"
check 0 "$PINNED" "npm run build"
unset NODE_AUTH_TOKEN
mkdir -p "$HOME/.config/secrets"
echo 'export NODE_AUTH_TOKEN=ghp_good' >"$HOME/.config/secrets/gmi.env"
check 0 "$PINNED" "npm ci"
rm "$HOME/.config/secrets/gmi.env"
mkdir -p "$PINNED/.claude" "$HOME/.pin"
echo '{ "stateDir": "~/.pin" }' >"$PINNED/.claude/repo.json"
git init -q "$PINNED"
echo "export NODE_AUTH_TOKEN='ghp_good'" >"$HOME/.pin/agent.env"
check 0 "$PINNED" "npm ci"
rm "$HOME/.pin/agent.env"

echo "npm-install-guard: the remedy names a token source that exists on this machine (#553)"
refusal() {
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","cwd":sys.argv[2],"tool_input":{"command":sys.argv[1]}}))' "$1" "$2" \
    | { (cd "$2" && "$GUARD") >/dev/null; } 2>&1
}
has() { # <label> <haystack> <needle> <want: yes|no>
  # Not `printf | grep -q`: under pipefail a match can read as a miss (#695).
  if grep -qF -- "$3" <<<"$2"; then got=yes; else got=no; fi
  [ "$got" = "$4" ] || { echo "FAIL: $1 (wanted '$3' present=$4)"; fail=1; }
}
unset NODE_AUTH_TOKEN
out="$(refusal 'NODE_AUTH_TOKEN="" npm ci' "$PINNED")"
has "no source file: does not advise a missing gmi.env" "$out" '. ~/.config/secrets/gmi.env' no
has "no source file: says no file exports a token" "$out" 'No file on this machine exports NODE_AUTH_TOKEN' yes
echo "export NODE_AUTH_TOKEN='ghp_good'" >"$HOME/.pin/agent.env"
out="$(refusal 'NODE_AUTH_TOKEN="" npm ci' "$PINNED")"
has "agent.env only: names agent.env" "$out" '. ~/.pin/agent.env && <your command>' yes
has "agent.env only: does not name gmi.env" "$out" 'gmi.env' no
echo 'export NODE_AUTH_TOKEN=ghp_good' >"$HOME/.config/secrets/gmi.env"
out="$(refusal 'NODE_AUTH_TOKEN="" npm ci' "$PINNED")"
has "gmi.env present: names gmi.env" "$out" '. ~/.config/secrets/gmi.env && <your command>' yes
export NODE_AUTH_TOKEN=ghp_bad
out="$(refusal 'npm ci' "$PINNED")"
has "invalid token: names an existing source" "$out" '. ~/.config/secrets/gmi.env && <your command>' yes
unset NODE_AUTH_TOKEN
rm -f "$HOME/.pin/agent.env" "$HOME/.config/secrets/gmi.env"

echo "npm-install-guard: sourcing a known token file on the command line (#563)"
unset NODE_AUTH_TOKEN
check 2 "$PINNED" "sh -c '. ~/.pin/agent.env; npm ci'"
echo "export NODE_AUTH_TOKEN='ghp_good'" >"$HOME/.pin/agent.env"
check 0 "$PINNED" "sh -c '. ~/.pin/agent.env; npm ci'"
check 0 "$PINNED" ". $HOME/.pin/agent.env && npm ci"
check 0 "$PINNED" 'source "$HOME/.pin/agent.env" && npm ci'
echo 'export NODE_AUTH_TOKEN=ghp_bad' >"$HOME/.config/secrets/gmi.env"
check 2 "$PINNED" ". ~/.config/secrets/gmi.env && npm ci"
check 0 "$PINNED" ". ~/.pin/agent.env && npm ci"
echo 'export NODE_AUTH_TOKEN=ghp_good' >"$HOME/.config/secrets/gmi.env"
echo 'export NODE_AUTH_TOKEN=ghp_bad' >"$HOME/.pin/agent.env"
check 0 "$PINNED" ". ~/.config/secrets/gmi.env && npm ci"
rm -f "$HOME/.pin/agent.env" "$HOME/.config/secrets/gmi.env"
echo 'export NODE_AUTH_TOKEN=ghp_good' >"$HOME/elsewhere.env"
check 2 "$PINNED" ". ~/elsewhere.env && npm ci"
rm -f "$HOME/elsewhere.env"
check 2 "$PINNED" "npm ci"

echo "npm-install-guard: empty-token spellings and multi-line commands (#451)"
export NODE_AUTH_TOKEN=ambient-token
check 2 "$PINNED" 'NODE_AUTH_TOKEN="" npm ci'
check 2 "$PINNED" "NODE_AUTH_TOKEN='' npm ci"
check 2 "$PINNED" 'export NODE_AUTH_TOKEN=; npm ci'
check 2 "$PINNED" 'export NODE_AUTH_TOKEN="" && npm ci'
check 2 "$PINNED" 'env -u NODE_AUTH_TOKEN npm ci'
check 2 "$PINNED" 'unset NODE_AUTH_TOKEN; npm ci'
check 2 "$PINNED" 'NODE_AUTH_TOKEN=tok env --unset=NODE_AUTH_TOKEN npm ci'
check 2 "$PINNED" "$(printf 'echo hi\nNODE_AUTH_TOKEN="" npm ci')"
check 0 "$PINNED" 'npm ci'
check 0 "$PINNED" "$(printf '# refresh deps\nnpm ci')"
unset NODE_AUTH_TOKEN
check 0 "$PINNED" 'unset NODE_AUTH_TOKEN; NODE_AUTH_TOKEN=tok npm ci'
check 2 "$PINNED" "$(printf '# refresh deps\nnpm install left-pad')"
check 2 "$PINNED" "$(printf 'echo installing\nnpm ci')"
check 2 "$PINNED" "$(printf '# a comment\n# another\nnpm ci')"
check 2 "$PINNED" "$(printf 'cd . \n\nnpm ci')"
check 2 "$PINNED" "$(printf 'echo start && \\\n  npm ci')"
check 0 "$PINNED" "$(printf "cat > notes.md <<'EOF'\nrun npm ci first\nEOF")"
check 0 "$PINNED" "$(printf '# npm ci would go here\necho done')"

echo "npm-install-guard: degraded registry on (bin/degraded-registry.sh)"
unset NODE_AUTH_TOKEN
printf '# >>> dotclaude degraded-registry (bin/degraded-registry.sh off removes this) >>>\nregistry=http://127.0.0.1:4873/\n# <<< dotclaude degraded-registry <<<\n' >"$HOME/.npmrc"
check 0 "$PINNED" "npm ci"
check 2 "$PINNED" "corepack npm@10.8.2 install left-pad"
rm "$HOME/.npmrc"
check 2 "$PINNED" "npm ci"

echo "npm-install-guard: lockfile pin"
export NODE_AUTH_TOKEN=ghp_good
check 2 "$PINNED" "npm install lodash"
check 2 "$PINNED" "npm i"
check 2 "$PINNED" "npm update"
check 2 "$PINNED" "npm --prefix . install"
check 2 "$PINNED" "npm audit fix"
check 2 "$PINNED" "npx npm@10.8.2 install"
# Text that only mentions npm runs nothing (#644); the same words in command
# position, through a wrapper, a substitution or a shell, are still judged.
check 0 "$PINNED" "sed -i 's/npx npm@10.8.2 install/corepack npm@10.8.2 install/' ci.yml"
check 0 "$PINNED" 'grep -rn "npx npm@10.8.2 install" .github'
check 0 "$PINNED" 'git -C . commit -m "ci: drop npx npm@10.8.2 install"'
check 0 "$PINNED" 'echo "npm install" >> notes.txt'
check 2 "$PINNED" "grep -q x f && npx npm@10.8.2 install"
check 2 "$PINNED" "sh -c 'npx npm@10.8.2 install'"
check 2 "$PINNED" "timeout 600 npx --yes npm@10.8.2 install"
check 2 "$PINNED" 'echo "$(npx npm@10.8.2 install)"'
check 2 "$PINNED" 'echo "npm install" | bash'
check 2 "$PINNED" "grep npm@10.8.2 package.json && npm install"
check 0 "$PINNED" "corepack npm@10.8.2 install"
check 0 "$PINNED" "npm audit"
check 0 "$PINNED" "pnpm install"
check 0 "$FREE" "npm install lodash"
check 2 "$TMP" "cd $PINNED && npm install"

printf 'not json' | "$GUARD" >/dev/null 2>&1 || { echo "FAIL: garbage input did not fail open"; fail=1; }

[ "$fail" = 0 ] && echo "npm-install-guard: all cases passed"
exit "$fail"
