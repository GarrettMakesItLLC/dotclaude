#!/usr/bin/env bash
# Self-test for git-push.sh against a local bare remote: the hook runs first and
# on its own, a failing hook pushes nothing, the hook gets git's stdin, a push
# that did not land is reported as such, and the log names itself.
#   bash bin/git-push.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GP="$HERE/git-push.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

export GIT_PUSH_VERIFY_BACKOFF_S=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

git init -q --bare "$TMP/remote.git"
git init -q -b work "$TMP/repo"
cd "$TMP/repo" || exit 1
git remote add origin "$TMP/remote.git"
mkdir -p .hooks
git config core.hooksPath .hooks
git commit -q --allow-empty -m one

HOOKLOG="$TMP/hook.log"
cat > .hooks/pre-push <<H
#!/usr/bin/env bash
echo "args: \$1 \$2" >> "$HOOKLOG"
cat >> "$HOOKLOG"
exit \${HOOK_EXIT:-0}
H
chmod +x .hooks/pre-push

remote_sha() { git --git-dir="$TMP/remote.git" rev-parse --verify --quiet "refs/heads/$1" || true; }
run() { OUT="$("$GP" "$@" 2>&1)"; RC=$?; }

echo "git-push: a passing hook runs first, then the push lands and is verified"
: > "$HOOKLOG"
run origin work
[ "$RC" = 0 ] && ok "exits 0" || bad "rc=$RC $OUT"
[ "$(remote_sha work)" = "$(git rev-parse HEAD)" ] && ok "the ref moved" || bad "ref did not move"
grep -q "✓ origin refs/heads/work is at" <<<"$OUT" && ok "the landing is stated" || bad "no ✓: $OUT"
grep -q "^refs/heads/work $(git rev-parse HEAD) refs/heads/work " "$HOOKLOG" && ok "the hook got git's stdin: local ref, sha, remote ref" || bad "hook stdin: $(cat "$HOOKLOG")"
[ "$(grep -c '^args: origin ' "$HOOKLOG")" = 1 ] && ok "the hook ran exactly once (the push itself skips it)" || bad "hook runs: $(cat "$HOOKLOG")"

echo "git-push: a bare invocation resolves the branch and remote"
git commit -q --allow-empty -m two
git config branch.work.remote origin
git config branch.work.merge refs/heads/work
: > "$HOOKLOG"
run
[ "$RC" = 0 ] && [ "$(remote_sha work)" = "$(git rev-parse HEAD)" ] && ok "pushes the current branch to origin" || bad "bare: rc=$RC $OUT"

echo "git-push: a failing hook pushes nothing and its code is returned"
git commit -q --allow-empty -m three
before="$(remote_sha work)"
HOOK_EXIT=7 run origin work
[ "$RC" = 7 ] && ok "exit code is the hook's" || bad "rc=$RC $OUT"
[ "$(remote_sha work)" = "$before" ] && ok "the remote is untouched" || bad "pushed past a failing hook"
grep -q 'nothing was pushed' <<<"$OUT" && ok "says nothing was pushed" || bad "message: $OUT"

echo "git-push: a rejected push is reported as not landed"
git init -q --bare "$TMP/strict.git"
printf '#!/bin/sh\nexit 1\n' > "$TMP/strict.git/hooks/pre-receive"; chmod +x "$TMP/strict.git/hooks/pre-receive"
git remote add strict "$TMP/strict.git"
run strict work
[ "$RC" != 0 ] && grep -q 'the push did NOT land' <<<"$OUT" && ok "exit non-zero and the mismatch is named" || bad "rejected: rc=$RC $OUT"

echo "git-push: a remote the verifier cannot read is not a pass"
git remote add ghost "$TMP/does-not-exist.git"
run ghost work
[ "$RC" != 0 ] && ok "a failed push to an unreadable remote fails" || bad "ghost: rc=$RC $OUT"

echo "git-push: forms it cannot verify push as-is and say so"
run --dry-run origin work
[ "$RC" = 0 ] && grep -q 'verification skipped (--dry-run)' <<<"$OUT" && ok "--dry-run is skipped, named" || bad "dry-run: rc=$RC $OUT"

echo "git-push: a detached HEAD without a refspec refuses before anything runs"
git checkout -q --detach
: > "$HOOKLOG"
run
[ "$RC" = 1 ] && [ ! -s "$HOOKLOG" ] && ok "refused; the hook did not run" || bad "detached: rc=$RC $OUT"
git checkout -q work

echo "git-push: the log names itself and starts with a nonce"
log="$(sed -n 's/^→ push log: //p' <<<"$OUT" | head -1)"
[ -n "$log" ] && head -1 "$log" | grep -q '^nonce:' && ok "log path printed, nonce first" || bad "log: $log"

echo "git-push: a set verification-stale marker refuses, a cleared or absent one does not"
GD="$(git rev-parse --absolute-git-dir)"
git commit -q --allow-empty -m stale-case
before_remote="$(remote_sha work)"
printf '%s\n%s\n%s\n' aaaaaaaaaaaa111111 bbbbbbbbbbbb222222 'bin/with-check-lock.sh -- npm test' > "$GD/verification-stale"
: > "$HOOKLOG"
run origin work
[ "$RC" = 1 ] && [ ! -s "$HOOKLOG" ] && [ "$(remote_sha work)" = "$before_remote" ] && ok "set: refused before the hook and before any push" || bad "set: rc=$RC $OUT"
grep -q 'aaaaaaaaaaaa → bbbbbbbbbbbb' <<<"$OUT" && grep -q 'Re-run it against the tree you are shipping: bin/with-check-lock.sh -- npm test' <<<"$OUT" \
  && ok "names the before/after SHAs and the command to re-run" || bad "message: $OUT"
run origin :work-nonexistent --delete
grep -q 'refusing to push' <<<"$OUT" && bad "a deletion was refused" || ok "a deletion is not gated by it"
rm -f "$GD/verification-stale"
run origin work
[ "$RC" = 0 ] && [ "$(remote_sha work)" = "$(git rev-parse HEAD)" ] && ok "cleared: pushes" || bad "cleared: rc=$RC $OUT"

echo "git-push: the marker name follows .claude/repo.json envPrefix"
git commit -q --allow-empty -m prefix-case
mkdir -p .claude
echo '{"envPrefix":"MB"}' > .claude/repo.json
printf '%s\n%s\n%s\n' cccccccccccc dddddddddddd 'mb check' > "$GD/verification-stale"
run origin work
[ "$RC" = 0 ] && ok "a bare marker is ignored once the repo has a prefix" || bad "unprefixed marker refused: $OUT"
git commit -q --allow-empty -m prefix-case-2
printf '%s\n%s\n%s\n' eeeeeeeeeeee ffffffffffff 'mb check' > "$GD/mb-verification-stale"
run origin work
[ "$RC" = 1 ] && grep -q 'mb check' <<<"$OUT" && ok "mb-verification-stale refuses" || bad "prefixed marker: rc=$RC $OUT"
rm -f "$GD/verification-stale" "$GD/mb-verification-stale" .claude/repo.json

echo "git-push: a branch cut from origin/dev never pushes onto dev under push.default=upstream (#636)"
git push -q origin work:refs/heads/dev
git fetch -q origin
dev_before="$(remote_sha dev)"
git checkout -q -b feat/cut-from-dev --track origin/dev
git config push.default upstream
for form in "feat/cut-from-dev" "+feat/cut-from-dev" "refs/heads/feat/cut-from-dev"; do
  git commit -q --allow-empty -m "form $form"
  git branch -q --set-upstream-to=origin/dev
  : > "$HOOKLOG"
  run -u origin "$form"
  [ "$RC" = 0 ] && [ "$(remote_sha feat/cut-from-dev)" = "$(git rev-parse HEAD)" ] && [ "$(remote_sha dev)" = "$dev_before" ] \
    && ok "'$form' lands on its own name; dev untouched" || bad "$form: rc=$RC dev=$(remote_sha dev) $OUT"
  grep -q " refs/heads/feat/cut-from-dev " "$HOOKLOG" && ok "and the hook is told that destination" || bad "hook stdin: $(cat "$HOOKLOG")"
done
git branch -q --set-upstream-to=origin/dev
git commit -q --allow-empty -m bare
feature_before="$(remote_sha feat/cut-from-dev)"
for args in "" "origin" "-u origin" "--prune origin"; do
  : > "$HOOKLOG"
  # shellcheck disable=SC2086
  run $args
  [ "$RC" = 1 ] && [ ! -s "$HOOKLOG" ] && [ "$(remote_sha dev)" = "$dev_before" ] && [ "$(remote_sha feat/cut-from-dev)" = "$feature_before" ] \
    && grep -q 'straight onto dev' <<<"$OUT" && ok "bare '$args' is refused before anything runs" || bad "bare '$args': rc=$RC $OUT"
done
run origin HEAD:refs/heads/dev
[ "$RC" = 0 ] && [ "$(remote_sha dev)" = "$(git rev-parse HEAD)" ] && ok "an explicit destination is taken as meant" || bad "explicit: rc=$RC $OUT"
git branch -q --set-upstream-to=origin/feat/cut-from-dev
git commit -q --allow-empty -m same-name
run
[ "$RC" = 0 ] && [ "$(remote_sha feat/cut-from-dev)" = "$(git rev-parse HEAD)" ] && ok "a bare push to a same-named upstream still works" || bad "same-name: rc=$RC $OUT"
run origin feat/cut-from-dev --delete
[ "$RC" = 0 ] && [ -z "$(remote_sha feat/cut-from-dev)" ] && ok "--delete keeps the bare name" || bad "delete: rc=$RC $OUT"

echo "git-push: a rejected ref the remote lacks is not told to rebase onto it"
run strict feat/cut-from-dev
[ "$RC" != 0 ] && grep -q 'the push did NOT land' <<<"$OUT" && ! grep -q 'git rebase' <<<"$OUT" \
  && ok "no rebase suggestion for an absent ref" || bad "absent-ref advice: rc=$RC $OUT"
git config --unset push.default
git checkout -q work

[ "$fail" = 0 ] && echo "git-push: all cases passed"
exit "$fail"
