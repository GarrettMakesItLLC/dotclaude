#!/usr/bin/env bash
# Self-test for setup-worktree.sh on fixture repos with stub install commands
# (no npm, no network): the install strategy (hook shims, env files, install
# under the lock, retry, scope verification, prisma/post steps, the sweep lock,
# --check) and the mirror strategy (nested copies, .bin links, workspace links,
# drift detection and refresh, a stale main tree refused, .bin links re-pointed
# once the worktree has its own package, packages a branch moved left out of the
# nest, lock timeouts, the envPrefix-named stamp and the state postSteps see).
#   bash bin/setup-worktree.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SW="$HERE/setup-worktree.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

command -v node >/dev/null 2>&1 || { echo "  skip: node is required for the mirror strategy"; exit 0; }
unset BASH_ENV REPO_MANIFEST NODE_AUTH_TOKEN
export HOME="$TMP/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export CHECK_LOCK_DIR="$TMP/locks" CHECK_MAX_LOAD=999999 CHECK_MIN_AVAIL_MB=0 CHECK_TIMEOUT=60
mkdir -p "$HOME/.config/secrets" "$CHECK_LOCK_DIR"
echo 'export NODE_AUTH_TOKEN=ghp_frompat' >"$HOME/.config/secrets/gmi.env"

run() { OUT="$("$SW" "$@" 2>&1)"; RC=$?; }

# --------------------------------------------------------------------------
echo "setup-worktree: install strategy"
R="$TMP/inst"
git init -q -b main "$R"
mkdir -p "$R/.claude" "$R/apps/web"
cat >"$R/.claude/repo.json" <<'J'
{ "stateDir": "~/.inst",
  "worktree": { "strategy": "install",
    "envFiles": ["apps/web/.env"],
    "install": "sh \"$MAIN_TREE/install-stub.sh\"",
    "requireScopes": ["@gmi"],
    "prismaGenerate": "touch prisma.generated",
    "postSteps": ["touch post.ran"],
    "lockWorktree": "agent worktree — test" } }
J
git -C "$R" add . && git -C "$R" commit -q -m init
mkdir -p "$R/.husky/_" && echo shim >"$R/.husky/_/h"
echo 'VITE=1' >"$R/apps/web/.env"
echo 'DATABASE_URL=live' >"$R/.env"
# The stub fails on its first call when FAIL_ONCE exists, records whether it ran
# under the writer lock and which token it saw, and installs the scope only when
# NO_SCOPE is absent.
cat >"$R/install-stub.sh" <<'S'
if [ -f "$MAIN_TREE/FAIL_ONCE" ]; then rm -f "$MAIN_TREE/FAIL_ONCE"; exit 1; fi
echo "held=${CHECK_LOCK_HELD:-} token=${NODE_AUTH_TOKEN:-}" >>"$MAIN_TREE/install.log"
echo "${npm_config_replace_registry_host:-unset}" >"$MAIN_TREE/replace-host.log"
if [ -n "${NPM_CONFIG_USERCONFIG:-}" ]; then
  { grep -c '^allow-scripts' "$NPM_CONFIG_USERCONFIG" || true; grep -c '^//npm.pkg.github.com/:_authToken' "$NPM_CONFIG_USERCONFIG" || true; } | paste -sd' ' >"$MAIN_TREE/npmrc.log"
  echo "$NPM_CONFIG_USERCONFIG" >"$MAIN_TREE/npmrc.path"
fi
mkdir -p node_modules/lodash
[ -f "$MAIN_TREE/NO_SCOPE" ] || mkdir -p node_modules/@gmi/x
S
git -C "$R" worktree add -q "$R/.worktrees/a" -b a
W="$R/.worktrees/a"
run "$W"
[ "$RC" = 0 ] && ok "exits 0" || bad "rc=$RC $OUT"
[ -f "$W/.husky/_/h" ] && ok "husky shims copied" || bad "no shims"
[ -f "$W/apps/web/.env" ] && [ ! -f "$W/.env" ] && ok "listed env files copied, root .env withheld" || bad "env copy wrong"
grep -q 'held=1 token=ghp_frompat' "$R/install.log" && ok "install ran under the writer lock with the PAT from gmi.env" || bad "install.log: $(cat "$R/install.log" 2>&1)"
[ -f "$W/prisma.generated" ] && [ -f "$W/post.ran" ] && ok "prisma and post steps ran in the worktree" || bad "steps did not run"
git -C "$R" worktree list --porcelain | grep -A3 "worktree $W" | grep -q '^locked' && ok "worktree locked against sweeps" || bad "not locked"
run --check "$W"
[ "$RC" = 0 ] && ok "--check passes on a bootstrapped tree" || bad "--check rc=$RC $OUT"
rm -rf "$W/node_modules/@gmi"
run --check "$W"
[ "$RC" = 1 ] && grep -q '@gmi' <<<"$OUT" && ok "--check names a missing scope" || bad "--check rc=$RC $OUT"

printf 'allow-scripts=esbuild\n//npm.pkg.github.com/:_authToken=secret\n' >"$HOME/.npmrc"
rm -rf "$W/node_modules"; rm -f "$R/npmrc.log"
run "$W"
[ "$RC" = 0 ] && [ "$(cat "$R/npmrc.log" 2>/dev/null)" = "0 1" ] && ok "install sees a userconfig without allow-scripts but with the auth line" || bad "userconfig: rc=$RC $(cat "$R/npmrc.log" 2>&1) $OUT"
[ ! -e "$(cat "$R/npmrc.path")" ] && grep -q '^allow-scripts=esbuild' "$HOME/.npmrc" && ok "temp userconfig removed; ~/.npmrc untouched" || bad "userconfig cleanup"
! grep -q 'secret' <<<"$OUT" && ok "no credential printed" || bad "credential printed"
rm -f "$HOME/.npmrc" "$R/npmrc.log"
rm -rf "$W/node_modules"; run "$W"
[ "$RC" = 0 ] && [ ! -e "$R/npmrc.log" ] && ok "no allow-scripts: userconfig left alone" || bad "plain: rc=$RC"

# A lockfile of vendored tarballs must not be rewritten onto the degraded mirror (#706); one with
# GitHub Packages pins needs the rewrite.
lock_line='"resolved": "file:vendor/gmi/x-1.0.0.tgz"'
echo "{ $lock_line }" >"$W/package-lock.json"
rm -rf "$W/node_modules"; run "$W"
[ "$RC" = 0 ] && [ "$(cat "$R/replace-host.log")" = never ] && ok "a vendored lockfile installs with host rewriting off" || bad "vendored: rc=$RC $(cat "$R/replace-host.log") $OUT"
echo '{ "resolved": "https://npm.pkg.github.com/download/@garrettmakesitllc/x/1.0.0/0" }' >>"$W/package-lock.json"
rm -rf "$W/node_modules"; run "$W"
[ "$RC" = 0 ] && [ "$(cat "$R/replace-host.log")" = unset ] && ok "a lockfile with GitHub Packages pins keeps it" || bad "mixed: rc=$RC $(cat "$R/replace-host.log") $OUT"
rm -f "$W/package-lock.json"

touch "$R/FAIL_ONCE"; : >"$R/install.log"
run "$W"
[ "$RC" = 0 ] && [ "$(wc -l <"$R/install.log")" = 1 ] && ok "a failed install is retried once from an empty tree" || bad "retry: rc=$RC $OUT"
touch "$R/NO_SCOPE"; rm -rf "$W/node_modules"
run "$W"
[ "$RC" = 1 ] && grep -q 'missing @gmi after install' <<<"$OUT" && ok "an install that silently omitted a scope fails" || bad "scope: rc=$RC $OUT"
rm -f "$R/NO_SCOPE"
run "$R"
[ "$RC" = 0 ] && grep -q 'main checkout, nothing to bootstrap' <<<"$OUT" && ok "the main checkout is left alone" || bad "main: $OUT"

# An install that rewrites a clean tracked lockfile has it put back (#493); a
# lockfile the branch had already edited is left as the branch had it.
echo '{"lockfileVersion": 3}' >"$R/package-lock.json"
git -C "$R" add package-lock.json && git -C "$R" commit -q -m lock
cat >>"$R/install-stub.sh" <<'S'
[ -f "$MAIN_TREE/REWRITE_LOCK" ] && echo '{"rewritten": "by npm 11"}' >package-lock.json
true
S
git -C "$R" worktree add -q "$R/.worktrees/b" -b b
WB="$R/.worktrees/b"
touch "$R/REWRITE_LOCK"
run "$WB"
[ "$RC" = 0 ] && git -C "$WB" diff --quiet -- package-lock.json && grep -q 'restored package-lock.json' <<<"$OUT" \
  && ok "a clean lockfile the install rewrote is restored" || bad "lock restore: rc=$RC dirty=$(git -C "$WB" diff --stat) $OUT"
echo '{"branch": "edit"}' >"$WB/package-lock.json"
run "$WB"
grep -q '"rewritten"' "$WB/package-lock.json" && ! grep -q 'restored package-lock.json' <<<"$OUT" \
  && ok "a lockfile the branch had edited is not restored" || bad "dirty lock: $(cat "$WB/package-lock.json") $OUT"

# The clean check belongs to the moment the lock is granted (#688): an edit made
# while the install queues is someone's work. The holder keeps the gate until the
# edit is in, so the run is known to have queued across it.
rm -f "$R/REWRITE_LOCK"
hold_gate() { ( exec 7>"$CHECK_LOCK_DIR/check.gate.lock"; flock 7; : >"$TMP/held"; while [ ! -e "$TMP/release" ]; do sleep 0.1; done ) & HOLD=$!; for _ in $(seq 1 100); do [ -e "$TMP/held" ] && break; sleep 0.1; done; }
if command -v flock >/dev/null 2>&1; then
  git -C "$WB" checkout -q -- package-lock.json
  rm -f "$TMP/held" "$TMP/release"; : >"$R/install.log"
  hold_gate
  "$SW" "$WB" >"$TMP/queued.out" 2>&1 & SWP=$!
  for _ in $(seq 1 200); do [ -e "$CHECK_LOCK_DIR/check.queued.info" ] && break; sleep 0.1; done
  [ -e "$CHECK_LOCK_DIR/check.queued.info" ] && [ ! -s "$R/install.log" ] && ok "the install is queued behind the holder" || bad "never queued: $(cat "$TMP/queued.out")"
  echo '{"edited": "while queued"}' >"$WB/package-lock.json"
  : >"$TMP/release"; wait "$HOLD"; wait "$SWP"; RC=$?
  [ "$RC" = 0 ] && [ -s "$R/install.log" ] && grep -q 'while queued' "$WB/package-lock.json" && ! grep -q 'restored package-lock.json' "$TMP/queued.out" \
    && ok "a lockfile edited while the install was queued is left as it is" || bad "queued edit: rc=$RC $(cat "$WB/package-lock.json") $(cat "$TMP/queued.out")"
  git -C "$WB" checkout -q -- package-lock.json

  # A lock that is never granted is reported as that, once, with node_modules
  # kept: it is not a failed install (#691).
  rm -f "$TMP/held" "$TMP/release"; : >"$R/install.log"; mkdir -p "$WB/node_modules/keep"
  hold_gate
  OUT="$(CHECK_TIMEOUT=2 CHECK_REPORT_SECS=1 "$SW" "$WB" 2>&1)"; RC=$?
  : >"$TMP/release"; wait "$HOLD"
  [ "$RC" = 75 ] && grep -q 'the install did not start' <<<"$OUT" && ! grep -q 'install failed' <<<"$OUT" \
    && [ -d "$WB/node_modules/keep" ] && [ ! -s "$R/install.log" ] \
    && ok "a lock timeout exits 75 and is not called a failed install" || bad "lock timeout: rc=$RC $OUT"
fi
printf '#!/bin/sh\necho "$CHECK_TIMEOUT" >"%s"\nshift\nexec "$@"\n' "$TMP/wait.seen" >"$TMP/lockwait" && chmod +x "$TMP/lockwait"
OUT="$(env -u CHECK_TIMEOUT SETUP_WORKTREE_LOCK="$TMP/lockwait" "$SW" "$WB" 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$TMP/wait.seen")" = 3600 ] && ok "the install outwaits the lock's default deadline" || bad "default wait: rc=$RC $(cat "$TMP/wait.seen") $OUT"
OUT="$(CHECK_TIMEOUT=0 SETUP_WORKTREE_LOCK="$TMP/lockwait" "$SW" "$WB" 2>&1)"
[ "$(cat "$TMP/wait.seen")" = 0 ] && ok "a caller's CHECK_TIMEOUT wins" || bad "explicit wait: $(cat "$TMP/wait.seen") $OUT"
rm -f "$R/REWRITE_LOCK"

# --------------------------------------------------------------------------
echo "setup-worktree: mirror strategy"
M="$TMP/mir"
git init -q -b main "$M"
mkdir -p "$M/.claude" "$M/apps/web" "$M/packages/core"
cat >"$M/.claude/repo.json" <<'J'
{ "worktree": { "strategy": "mirror", "linkRootBin": true, "workspaceScope": "@demo",
                "checkSteps": ["test -f apps/web/package.json"] } }
J
echo '{ "name": "@demo/web", "version": "0.0.0" }' >"$M/apps/web/package.json"
echo '{ "name": "@demo/core", "version": "0.0.0" }' >"$M/packages/core/package.json"
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" } } }' >"$M/package-lock.json"
git -C "$M" add . && git -C "$M" commit -q -m init
# The main tree's install: a nested dep, a root bin, npm's install stamp.
mkdir -p "$M/apps/web/node_modules/foo" "$M/node_modules/tool/bin" "$M/node_modules/.bin"
echo '{ "name": "foo", "version": "1.0.0" }' >"$M/apps/web/node_modules/foo/package.json"
echo 'module.exports = 1' >"$M/apps/web/node_modules/foo/index.js"
echo '#!/bin/sh' >"$M/node_modules/tool/bin/t.js"
ln -s ../tool/bin/t.js "$M/node_modules/.bin/tool"
sleep 1; echo '{}' >"$M/node_modules/.package-lock.json"
git -C "$M" worktree add -q "$M/.worktrees/b" -b b
V="$M/.worktrees/b"
run "$V"
[ "$RC" = 0 ] && ok "exits 0" || bad "rc=$RC $OUT"
[ -f "$V/apps/web/node_modules/foo/index.js" ] && [ ! -L "$V/apps/web/node_modules" ] && ok "nested deps copied as real files" || bad "no nested copy"
[ -L "$V/node_modules/.bin/tool" ] && [ "$(readlink "$V/node_modules/.bin/tool")" = "$M/node_modules/tool/bin/t.js" ] && ok ".bin links point at the resolved main-tree binary" || bad ".bin: $(ls -la "$V/node_modules/.bin" 2>&1)"
[ "$(readlink "$V/node_modules/@demo/core")" = "../../packages/core" ] && ok "workspace scope linked to this worktree's own package" || bad "scope link: $(ls -la "$V/node_modules/@demo" 2>&1)"
run --check "$V"
[ "$RC" = 0 ] && ok "--check passes, checkSteps ran" || bad "--check rc=$RC $OUT"

# A branch whose lockfile moved a package is primed, not ready (#699).
mkdir -p "$M/node_modules/bar"
echo '{ "name": "bar", "version": "1.0.0" }' >"$M/node_modules/bar/package.json"
UL="$V/package-lock.json"; cp "$UL" "$TMP/ul.bak"
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" }, "node_modules/bar": { "version": "2.0.0" }, "node_modules/opt": { "version": "1.0.0", "optional": true } } }' >"$UL"
run "$V"
[ "$RC" = 3 ] && grep -q 'NOT READY' <<<"$OUT" && grep -q 'node_modules/bar wants 2.0.0, has 1.0.0' <<<"$OUT" && ! grep -q 'node_modules/opt wants' <<<"$OUT" && ! grep -q ' ready (mirror)' <<<"$OUT" \
  && ok "a moved package with no install of its own exits 3, NOT READY" || bad "moved package: rc=$RC $OUT"
mkdir -p "$V/node_modules/bar"
echo '{ "name": "bar", "version": "2.0.0" }' >"$V/node_modules/bar/package.json"
run "$V"
[ "$RC" = 0 ] && grep -q ' ready (mirror)' <<<"$OUT" && ok "it is ready once its own install has the version" || bad "after install: rc=$RC $OUT"
cp "$TMP/ul.bak" "$UL"; rm -rf "$M/node_modules/bar" "$V/node_modules/bar"

# The main tree takes an update and installs it; the branch has merged the same lockfile.
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "2.0.0" } } }' >"$M/package-lock.json"
git -C "$M" commit -q -am 'foo 2' && git -C "$V" merge -q --ff-only main
sleep 1; touch "$M/node_modules/.package-lock.json"
echo '{ "name": "foo", "version": "2.0.0" }' >"$M/apps/web/node_modules/foo/package.json"
echo 'x' >"$M/apps/web/node_modules/foo/new.js"
run --check "$V"
[ "$RC" = 1 ] && grep -q 'held at a version.*apps/web/foo' <<<"$OUT" && ok "--check reports a copy the main tree moved off" || bad "drift: rc=$RC $OUT"
run "$V"
[ "$RC" = 0 ] && grep -q '"2.0.0"' "$V/apps/web/node_modules/foo/package.json" && [ -f "$V/apps/web/node_modules/foo/new.js" ] && ok "a re-run refreshes the drifted package" || bad "refresh: rc=$RC $OUT"
rm "$V/apps/web/node_modules/foo/index.js"
run --check "$V"
[ "$RC" = 1 ] && grep -q 'missing or incomplete: apps/web/foo' <<<"$OUT" && ok "a same-version copy missing files is caught" || bad "incomplete: rc=$RC $OUT"

sleep 1; touch "$M/package-lock.json"
run "$V"
[ "$RC" = 1 ] && grep -q 'predate its own package-lock.json' <<<"$OUT" && ok "a main tree older than its lockfile is refused as a source" || bad "stale main: rc=$RC $OUT"

# --check on a worktree with a fresh install of its own must not demand a main-tree
# `npm ci`, which worktree-guard forbids from a worktree session (#587).
run --check "$V"
grep -q 'predate its own package-lock.json' <<<"$OUT" && ok "--check still refuses a stale main when the worktree has no install of its own" || bad "no own install: rc=$RC $OUT"
mkdir -p "$V/node_modules"; sleep 1; echo '{}' >"$V/node_modules/.package-lock.json"
run --check "$V"
! grep -q 'predate its own package-lock.json' <<<"$OUT" && ok "--check ignores a stale main when the worktree's own install is current" || bad "own install: rc=$RC $OUT"
run "$V"
[ "$RC" = 1 ] && grep -q 'predate its own package-lock.json' <<<"$OUT" && ok "a real setup still refuses a stale main as a copy source" || bad "setup: rc=$RC $OUT"
rm -rf "$V/node_modules"

# --------------------------------------------------------------------------
# A fresh mirror fixture: main tree with one nested dep (apps/web: foo@1), a root
# tool with a .bin link, the install stamp, and one worktree. $1 = dir, $2 = the
# manifest JSON.
mk_mirror() {
  local m="$1"
  git init -q -b main "$m"
  mkdir -p "$m/.claude" "$m/apps/web"
  printf '%s\n' "$2" >"$m/.claude/repo.json"
  echo '{ "name": "@demo/web", "version": "0.0.0" }' >"$m/apps/web/package.json"
  echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" }, "apps/web/node_modules/bar": { "version": "1.0.0" } } }' >"$m/package-lock.json"
  git -C "$m" add . && git -C "$m" commit -q -m init
  mkdir -p "$m/apps/web/node_modules/foo" "$m/apps/web/node_modules/bar/bin" "$m/apps/web/node_modules/.bin" "$m/node_modules/tool/bin" "$m/node_modules/.bin"
  echo '{ "name": "foo", "version": "1.0.0" }' >"$m/apps/web/node_modules/foo/package.json"
  echo '{ "name": "bar", "version": "1.0.0" }' >"$m/apps/web/node_modules/bar/package.json"
  echo '#!/bin/sh' >"$m/apps/web/node_modules/bar/bin/bar.js"
  ln -s ../bar/bin/bar.js "$m/apps/web/node_modules/.bin/bar"
  echo '#!/bin/sh' >"$m/node_modules/tool/bin/t.js"
  ln -s ../tool/bin/t.js "$m/node_modules/.bin/tool"
  touch -d '2000-01-01' "$m/package-lock.json"
  echo '{}' >"$m/node_modules/.package-lock.json"
  git -C "$m" worktree add -q "$m/.worktrees/w" -b w
}

echo "setup-worktree: mirror — a worktree with packages of its own"
P="$TMP/own"
mk_mirror "$P" '{ "envPrefix": "DEMO", "worktree": { "strategy": "mirror", "linkRootBin": true,
  "postSteps": ["env | grep ^SETUP_WORKTREE_ | sort >>\"$WORKTREE/.step-env\"; echo --- >>\"$WORKTREE/.step-env\""] } }'
X="$P/.worktrees/w"
run "$X"
[ "$RC" = 0 ] && ok "exits 0" || bad "rc=$RC $OUT"
[ -f "$(git -C "$X" rev-parse --path-format=absolute --git-dir)/demo-nested-deps-stamp" ] && ok "the copy stamp is named from envPrefix" || bad "no demo-nested-deps-stamp"
grep -q '^SETUP_WORKTREE_STALE=1$' "$X/.step-env" && grep -q '^SETUP_WORKTREE_COPIED_STAMP=$' "$X/.step-env" \
  && grep -q "^SETUP_WORKTREE_LOCK=.*with-check-lock.sh$" "$X/.step-env" \
  && ok "postSteps see the state from before the copy (stale, nothing copied yet)" || bad "step env: $(cat "$X/.step-env")"
: >"$X/.step-env"
run "$X"
grep -q '^SETUP_WORKTREE_STALE=0$' "$X/.step-env" && grep -q '^SETUP_WORKTREE_COPIED_STAMP=[0-9]' "$X/.step-env" \
  && ok "a re-run tells postSteps the copy is current and stamped" || bad "step env: $(cat "$X/.step-env")"

# The worktree gains its own copy of the root tool (an install run here). The
# .bin link still runs the MAIN tree's copy against this tree's packages.
mkdir -p "$X/node_modules/tool/bin" && echo '#!/bin/sh' >"$X/node_modules/tool/bin/t.js"
run --check "$X"
[ "$RC" = 1 ] && grep -q "main tree's copy of a package this worktree has itself: tool" <<<"$OUT" \
  && ok "--check names a .bin link that splits one tool across two trees" || bad "split --check: rc=$RC $OUT"
[ "$(readlink "$X/node_modules/.bin/tool")" = "$P/node_modules/tool/bin/t.js" ] && ok "--check changed nothing" || bad "--check wrote"
run "$X"
[ "$RC" = 0 ] && [ "$(readlink "$X/node_modules/.bin/tool")" = "../tool/bin/t.js" ] && grep -q 're-pointed 1 root bin' <<<"$OUT" \
  && ok "a run re-points it at the worktree's own package, relative" || bad "re-point: rc=$RC $(readlink "$X/node_modules/.bin/tool") $OUT"
run --check "$X"
[ "$RC" = 0 ] && ok "--check passes once re-pointed" || bad "--check after re-point: rc=$RC $OUT"

echo "setup-worktree: mirror — a branch that hoisted a nested package"
H="$TMP/hoist"
mk_mirror "$H" '{ "worktree": { "strategy": "mirror",
  "postSteps": ["printf %s \"$SETUP_WORKTREE_EXEMPT\" >\"$WORKTREE/.exempt\""] } }'
Y="$H/.worktrees/w"
# The branch moved bar out of apps/web to its own root at 2.0.0 and installed it.
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" }, "node_modules/bar": { "version": "2.0.0" } } }' >"$Y/package-lock.json"
mkdir -p "$Y/node_modules/bar" && echo '{ "name": "bar", "version": "2.0.0" }' >"$Y/node_modules/bar/package.json"
run "$Y"
[ "$RC" = 0 ] && ok "exits 0" || bad "rc=$RC $OUT"
[ -f "$Y/apps/web/node_modules/foo/package.json" ] && ok "a package the branch did not move is still copied" || bad "foo not copied"
[ ! -e "$Y/apps/web/node_modules/bar" ] && ok "the moved package is not copied back into the nest to shadow the branch's own" || bad "bar was copied: $(ls "$Y/apps/web/node_modules")"
[ ! -e "$Y/apps/web/node_modules/.bin" ] && ok "its now-dangling .bin link is removed" || bad ".bin left: $(ls -la "$Y/apps/web/node_modules/.bin" 2>&1)"
grep -qx 'bar' "$Y/.exempt" && ok "postSteps are told which packages the branch moved" || bad "exempt: $(cat "$Y/.exempt" 2>&1)"

echo "setup-worktree: mirror — a nested package moved while a same-named copy did not"
N="$TMP/nested"
mk_mirror "$N" '{ "worktree": { "strategy": "mirror",
  "postSteps": ["printf %s \"$SETUP_WORKTREE_EXEMPT\" >\"$WORKTREE/.exempt\""] } }'
Z="$N/.worktrees/w"
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" }, "apps/web/node_modules/bar": { "version": "1.0.0" }, "node_modules/zed/node_modules/bar": { "version": "0.5.0" } } }' >"$N/package-lock.json"
git -C "$N" commit -qam "two copies of bar"
# Rewritten after the install stamp, so dated back or the main tree reads as stale.
touch -d '2000-01-01' "$N/package-lock.json"
echo '{ "lockfileVersion": 3, "packages": { "apps/web/node_modules/foo": { "version": "1.0.0" }, "apps/web/node_modules/bar": { "version": "2.0.0" }, "node_modules/zed/node_modules/bar": { "version": "0.5.0" } } }' >"$Z/package-lock.json"
run "$Z"
grep -qx 'bar' "$Z/.exempt" && ok "the moved nested package is exempt" || bad "exempt: $(cat "$Z/.exempt" 2>&1) $OUT"

echo "setup-worktree: mirror — a check-lock timeout is named, not blamed on the source"
L="$TMP/lock"
mk_mirror "$L" '{ "worktree": { "strategy": "mirror" } }'
Z="$L/.worktrees/w"
printf '#!/bin/sh\nexit 75\n' >"$TMP/lock75" && chmod +x "$TMP/lock75"
OUT="$(SETUP_WORKTREE_LOCK="$TMP/lock75" "$SW" "$Z" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'timed out before copying: apps/web' <<<"$OUT" && ! grep -q INCOMPLETE <<<"$OUT" \
  && ok "a freshly written source is not copied past the lock, and says why" || bad "rc=$RC $OUT"
OUT="$(SETUP_WORKTREE_LOCK="$TMP/lock75" SETUP_WORKTREE_STABLE_SECS=0 "$SW" "$Z" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q 'retried unlocked' <<<"$OUT" && [ -f "$Z/apps/web/node_modules/foo/package.json" ] \
  && ok "a quiet source is copied unlocked after a timeout" || bad "rc=$RC $OUT"
rm -rf "$Z/apps/web/node_modules/foo"
run --check "$Z"
[ "$RC" = 1 ] && [ "$(grep -o 'apps/web/foo' <<<"$OUT" | wc -l)" = 1 ] && ok "a missing package is named once" || bad "dup: $OUT"

echo "setup-worktree: credential nudges"
N="$TMP/nudge"
mk_mirror "$N" '{ "stateDir": "~/.nudge", "ops": { "channel": true }, "worktree": { "strategy": "mirror" } }'
mv "$HOME/.config/secrets/gmi.env" "$TMP/gmi.env.away"
run "$N/.worktrees/w"
grep -q 'ops secrets not found' <<<"$OUT" && grep -q 'agent shell creds not found' <<<"$OUT" \
  && grep -q 'no GitHub Packages token' <<<"$OUT" && ok "a fresh machine is told what to build" || bad "nudges: $OUT"
mv "$TMP/gmi.env.away" "$HOME/.config/secrets/gmi.env"
run "$N/.worktrees/w"
! grep -q 'no GitHub Packages token' <<<"$OUT" && ok "gmi.env holding the PAT silences the token nudge" || bad "token nudge: $OUT"

echo "setup-worktree: an absolute core.hooksPath into the main checkout (#625)"
K="$TMP/hp"
mk_mirror "$K" '{ "worktree": { "strategy": "mirror" } }'
K="$(cd "$K" && pwd -P)"
git -C "$K" config core.hooksPath "$K/.husky/_"
run --check "$K/.worktrees/w"
[ "$RC" = 1 ] && grep -q 'config core.hooksPath .husky/_' <<<"$OUT" && [ "$(git -C "$K" config core.hooksPath)" = "$K/.husky/_" ] \
  && ok "--check names the repair and writes nothing" || bad "check: rc=$RC $OUT"
run "$K/.worktrees/w"
[ "$(git -C "$K" config core.hooksPath)" = .husky/_ ] && grep -q "restored to the relative '.husky/_'" <<<"$OUT" \
  && ok "bootstrap restores the relative path" || bad "repair: rc=$RC $(git -C "$K" config core.hooksPath) $OUT"
git -C "$K" config core.hooksPath "$K/.husky/_"
run "$K"
[ "$RC" = 0 ] && [ "$(git -C "$K" config core.hooksPath)" = .husky/_ ] && ok "so does a run on the main checkout" || bad "main repair: rc=$RC $OUT"
git -C "$K" config core.hooksPath /opt/hooks
run "$K"
[ "$(git -C "$K" config core.hooksPath)" = /opt/hooks ] && ok "a hooks directory outside the checkout is left alone" || bad "outside: $OUT"

echo "setup-worktree: envFileSkipIf withholds a matching env file only"
E="$TMP/skip"
git init -q -b main "$E"
mkdir -p "$E/.claude" "$E/apps/web" "$E/apps/server"
cat >"$E/.claude/repo.json" <<'J'
{ "worktree": { "strategy": "mirror",
    "envFiles": ["apps/web/.env", "apps/server/.env"],
    "envFileSkipIf": [
      { "file": "apps/web/.env", "contains": "sandboxref" },
      { "file": "apps/server/.env", "contains": "absent" }] } }
J
git -C "$E" add .claude && git -C "$E" commit -q -m init
echo 'URL=https://sandboxref.example' >"$E/apps/web/.env"
echo 'URL=sandboxref' >"$E/apps/server/.env"
git -C "$E" worktree add -q "$E/.worktrees/a" -b a
run "$E/.worktrees/a"
[ ! -e "$E/.worktrees/a/apps/web/.env" ] && grep -q 'not copied: apps/web/.env' <<<"$OUT" \
  && ok "the matching file is withheld and named" || bad "skip: rc=$RC $OUT"
[ -f "$E/.worktrees/a/apps/server/.env" ] && ok "a file its entry does not match is copied" || bad "copy: rc=$RC $OUT"

echo "setup-worktree: a repo with no manifest is refused"
git init -q "$TMP/none"
run "$TMP/none"
[ "$RC" = 1 ] && grep -q 'has not opted in' <<<"$OUT" && ok "refused" || bad "rc=$RC $OUT"

echo "setup-worktree: a second run never proceeds beside one still bootstrapping"
lk="${TMPDIR:-/tmp}/setup-worktree.$(printf '%s' "$W" | cksum | cut -d' ' -f1).lock"
( exec 9>"$lk"; flock 9; touch "$TMP/held"; sleep 3 ) & holder=$!
for _ in $(seq 1 100); do [ -e "$TMP/held" ] && break; sleep 0.05; done
before="$(wc -l <"$R/install.log")"
OUT="$(SETUP_WORKTREE_WAIT_SECS=1 "$SW" "$W" 2>&1)"; RC=$?
[ "$RC" = 75 ] && [ "$(wc -l <"$R/install.log")" = "$before" ] && ok "exits 75 and installs nothing" || bad "rc=$RC $OUT"
wait "$holder"

exit "$fail"
