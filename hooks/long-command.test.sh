#!/usr/bin/env bash
# Every guard that judges a command (or its output) still sees the forbidden form
# at the head of a LONG one. Two limits can hide it (#695):
#   - past 64 KB, `printf "$text" | grep -q` under pipefail reads a match as a
#     miss: grep exits at the first match and printf dies on the closed pipe;
#   - past 128 KB, one environment variable no longer fits an exec, so
#     `INPUT_JSON="$input" python3` never starts.
# Hence both sizes, and a harmless long command that must pass. The commands are
# only fed to the hooks as JSON; none of them runs.
#   bash hooks/long-command.test.sh
set -uo pipefail
unset BASH_ENV

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
bad() { echo "FAIL: $1"; fail=1; }

unset DATABASE_URL DIRECT_URL NODE_AUTH_TOKEN GITHUB_TOKEN WORKTREE_GUARD_OFF GIT_GUARD_ALLOW_DISCARD DOTCLAUDE_NO_PREFILTER
export HOME="$TMP/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
mkdir -p "$HOME" "$TMP/bin"
# npm answers with the wrong major; a token probe never leaves this machine.
printf '#!/bin/sh\n[ "$1" = --version ] && echo 11.4.0\n' >"$TMP/bin/npm"
chmod +x "$TMP/bin/npm"
export PATH="$TMP/bin:$PATH" NPM_TOKEN_PROBE_URL=http://127.0.0.1:1/x

# A repo using the worktree convention, with an uncommitted change and an npm pin.
R="$TMP/repo"
git init -q -b main "$R"
echo .worktrees/ >"$R/.gitignore"
echo one >"$R/tracked.txt"
echo '{ "name": "p", "packageManager": "npm@10.8.2" }' >"$R/package.json"
# shellcheck disable=SC2016  # npm expands it, not this shell
echo '//npm.pkg.github.com/:_authToken=${NODE_AUTH_TOKEN}' >"$R/.npmrc"
git -C "$R" add . && git -C "$R" commit -q -m init
git -C "$R" worktree add -q "$R/.worktrees/wt" -b wt
echo two >>"$R/tracked.txt"
cd "$R" || exit 1

# payload <KB> <head> [Bash|Output|Write|Stop] [file_path]: JSON on stdout. The
# text goes through stdin, since one argument has the same 128 KB limit.
payload() {
  printf '%s' "$2" | KB="$1" KIND="${3:-Bash}" python3 -c '
import json, os, sys
text = sys.stdin.read()
text += "\n" + "true filler line\n" * (int(os.environ["KB"]) * 1024 // 17)
kind, d = os.environ["KIND"], {"session_id": "long", "cwd": os.getcwd()}
if kind == "Output":
    d.update(tool_name="Bash", tool_input={"command": "x"},
             tool_response={"stdout": text, "stderr": "", "interrupted": False, "isImage": False})
elif kind == "Write":
    d.update(tool_name="Write", tool_input={"file_path": sys.argv[1], "content": text})
elif kind == "Stop":
    d.update(stop_hook_active=False, last_assistant_message=text)
else:
    d.update(tool_name="Bash", tool_input={"command": text})
print(json.dumps(d))' "${4:-}"
}

# check <hook> <want rc> <head> [text the block message must carry]
check() {
  local hook="$1" want="$2" head="$3" msg="${4:-}" kb err got
  for kb in 100 200; do
    payload "$kb" "$head" >"$TMP/p.json"
    err="$("$HERE/$hook.sh" <"$TMP/p.json" 2>&1 >/dev/null)"; got=$?
    if [ "$got" != "$want" ]; then
      bad "$hook, ${kb} KB: want $want got $got for: $head"
    elif [ -n "$msg" ] && ! grep -qF -- "$msg" <<<"$err"; then
      bad "$hook, ${kb} KB: the message lacks '$msg' for: $head"
    fi
  done
}

check git-guard 2 'git push --no-verify origin x'
check git-guard 2 'git reset --hard' 'discard'
check git-guard 2 'git checkout -- tracked.txt' 'discard'
check git-guard 0 'git status'
check git-guard 0 'git reset --soft HEAD'

check npm-install-guard 2 'NODE_AUTH_TOKEN="" npm ci'
check npm-install-guard 2 'npm install left-pad'
check npm-install-guard 2 'npm audit fix'
export NODE_AUTH_TOKEN=tok
check npm-install-guard 2 'unset NODE_AUTH_TOKEN; npm ci'
check npm-install-guard 2 'npx npm@10.8.2 install' 'looks like the pinned regeneration path'
unset NODE_AUTH_TOKEN
check npm-install-guard 0 'npm run build'

DB=postgresql://u:p@db.x.example.co
RO="PGOPTIONS='-c default_transaction_read_only=on'"
# shellcheck disable=SC2016  # the guard judges the literal text
check pooler-readonly-guard 2 'psql "$X_URL" -c "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY"'
check pooler-readonly-guard 2 "psql '$DB:5432/p' -c 'ALTER ROLE r SET default_transaction_read_only = on'"
check pooler-readonly-guard 2 "$RO psql '$DB:5432/p'; psql '$DB:6543/p'"
check pooler-readonly-guard 2 "$RO psql '$DB:5432/p'; psql \"\$OTHER_URL\""
check pooler-readonly-guard 2 "$RO psql '$DB:5432/p'; source ./x.env"
check pooler-readonly-guard 0 "$RO psql '$DB:5432/p' -c 'select 1'"

check db-push-guard 2 "DATABASE_URL=$DB/p npx prisma db push"
check db-push-guard 0 'DATABASE_URL=postgresql://u:p@localhost:5432/p npx prisma db push'

check worktree-guard 2 "echo x > $R/a.txt" 'MAIN working tree'
check worktree-guard 0 'echo x > /dev/null'
cd "$R/.worktrees/wt" || exit 1
# shellcheck disable=SC2016
check worktree-guard 2 'cd "$D" && echo x > rel.txt' 'cannot resolve'
cd "$R" || exit 1

check secret-read-guard 2 'cat /x/.config/secrets/fake.env' 'Sanctioned forms'
check secret-read-guard 0 'ls'
check heredoc-guard 2 "$(printf 'cat > n.md <<EOF\nsee \x60date\x60\nEOF')"
check heredoc-guard 0 "$(printf "cat > n.md <<'EOF'\nsee \x60date\x60\nEOF")"
check xtrace-guard 2 'bash -x script.sh'
check xtrace-guard 0 'bash script.sh'

# A large Write is ordinary work: neither guard may refuse it for its size.
payload 200 text Write "$TMP/outside.txt" >"$TMP/p.json"
for hook in worktree-guard secret-read-guard; do
  "$HERE/$hook.sh" <"$TMP/p.json" >/dev/null 2>&1 || bad "$hook refused a 200 KB Write outside any repo"
done

# Judging stays linear: a payload near 1 MB finishes far inside the hook timeout.
payload 900 "echo x > $R/a.txt; git push; npx prisma migrate dev; gh pr create" >"$TMP/p.json"
for hook in git-guard worktree-guard db-push-guard verify-reminder secret-read-guard; do
  # CPU time, not wall clock: a loaded box stretches the latter without the hook doing more work.
  cpu="$( { TIMEFORMAT='%U %S'; time timeout 600 "$HERE/$hook.sh" <"$TMP/p.json" >/dev/null 2>&1; echo "rc $?" >&3; } 3>"$TMP/rc" 2>&1)"
  [ "$(cat "$TMP/rc")" != "rc 124" ] || bad "$hook did not finish a 900 KB command in 600 s"
  awk -v t="$cpu" 'BEGIN { split(t, p, " "); exit !(t != "" && p[1] + p[2] <= 45) }' \
    || bad "$hook used ${cpu:-unknown} s of CPU on a 900 KB command (limit 45)"
done

token="ghp_$(printf 'A%.0s' $(seq 1 36))"
for kb in 100 200; do
  payload "$kb" "$token" Output >"$TMP/p.json"
  "$HERE/credential-output-guard.sh" <"$TMP/p.json" >"$TMP/out" 2>/dev/null
  if ! grep -q 'CREDENTIAL LEAK' "$TMP/out" || grep -qF "$token" "$TMP/out"; then
    bad "credential-output-guard, ${kb} KB: the token was not redacted"
  fi
  payload "$kb" 'gh pr create --fill' >"$TMP/p.json"
  "$HERE/verify-reminder.sh" <"$TMP/p.json" >"$TMP/out" 2>/dev/null
  grep -q 'Verification check' "$TMP/out" || bad "verify-reminder, ${kb} KB: no reminder"
  payload "$kb" 'done' Stop >"$TMP/p.json"
  DOTCLAUDE_HYGIENE_STATE_DIR="$TMP/state$kb" "$HERE/hygiene-stop.sh" <"$TMP/p.json" >"$TMP/out" 2>/dev/null
  grep -q uncommitted "$TMP/out" || bad "hygiene-stop, ${kb} KB: the dirty tree was not named"
done

# Neither shape may come back, including where the text is one line (grep then
# reads it all, so no input shows the miss).
for f in "$HERE"/*.sh; do
  case "$f" in *.test.sh) continue ;; esac
  hits="$(perl -0777 -ne 's/^\s*#.*$//gm; s/\\\n/ /g;
    print "$&\n" while /(?<!\|)\|(?!\|)\s*[ef]?grep\s+-[A-Za-z]*q.{0,40}|\w+="\$(?:input|cmd|command_str)"\s[^\n]*(?:python3|_py)\b/g' "$f")"
  [ -z "$hits" ] || bad "$(basename "$f") pipes into grep -q, or passes a payload in one environment variable: $hits"
done

[ "$fail" = 0 ] && echo "long-command: all cases passed"
exit "$fail"
