#!/usr/bin/env bash
# Self-test for ci-replica.sh. Builds throwaway manifests in a temp repo and
# asserts the properties the gate depends on: real exit codes, NOT-RUN never
# reading as PASS, `unset` actually removing a variable from the child, logs
# written per job, and a malformed manifest refused rather than half-run.
#   bash bin/ci-replica.test.sh
set -uo pipefail
unset BASH_ENV # it would override the variables set below

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CIR="$HERE/ci-replica.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

ROOT="$TMP/repo"
mkdir -p "$ROOT/.claude"
git init --quiet "$ROOT"

# manifest-json -> OUT / RC
run() {
  local manifest="$1"; shift
  printf '%s' "$manifest" > "$ROOT/.claude/ci-replica.json"
  OUT="$("$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs" "$@" 2>&1)"; RC=$?
}

echo "ci-replica: exit codes are the command's own"
run '{"version":1,"jobs":[
  {"name":"green","commands":["true","echo hello"]},
  {"name":"red","commands":["exit 7"]}
]}'
[ "$RC" = 1 ] && ok "a failing job makes the run exit 1" || bad "expected rc=1, got $RC: $OUT"
grep -q 'PASS.*green' <<<"$OUT" && ok "the passing job reads PASS" || bad "no PASS row: $OUT"
grep -q 'FAIL.*red' <<<"$OUT"   && ok "the failing job reads FAIL" || bad "no FAIL row: $OUT"
grep -q 'exit 7' <<<"$OUT"      && ok "the real exit code is reported, not a pipe's" || bad "exit code lost: $OUT"

echo "ci-replica: a command that would read clean behind a pipe"
# `false | tail -1` exits 0. Run bare, it must fail.
run '{"version":1,"jobs":[{"name":"oomish","commands":["false"]}]}'
[ "$RC" = 1 ] && ok "a bare failing command is not masked" || bad "masked failure: rc=$RC $OUT"

echo "ci-replica: remaining commands in a job are skipped after a failure"
run '{"version":1,"jobs":[{"name":"chain","commands":["exit 3","touch '"$TMP"'/should-not-exist"]}]}'
[ -e "$TMP/should-not-exist" ] && bad "ran a command after a failure" || ok "stops the job at the first failure"

echo "ci-replica: NOT-RUN is never PASS"
run '{"version":1,"jobs":[
  {"name":"ok","commands":["true"]},
  {"name":"macos","local":false,"localReason":"macOS runner only","commands":[]}
]}'
[ "$RC" = 0 ] && ok "a NOT-RUN job does not fail the run" || bad "rc=$RC: $OUT"
grep -q 'NOT-RUN.*macos' <<<"$OUT" && ok "the unrunnable job reads NOT-RUN" || bad "no NOT-RUN row: $OUT"
grep -q 'macOS runner only' <<<"$OUT" && ok "its reason is printed" || bad "reason not printed: $OUT"
grep -q 'NOT-RUN is not PASS' <<<"$OUT" \
  && ok "the summary says NOT-RUN is not coverage" || bad "silent hole in the gate: $OUT"

echo "ci-replica: data-plane jobs are opt-in"
DP='{"version":1,"jobs":[{"name":"e2e","needsDataPlane":true,"dataPlaneReason":"truncates the shared branch","commands":["touch '"$TMP"'/dp-ran"]}]}'
run "$DP"
[ -e "$TMP/dp-ran" ] && bad "ran a data-plane job without --data-plane" || ok "skipped without --data-plane"
grep -q 'NOT-RUN' <<<"$OUT" && ok "and reports it NOT-RUN" || bad "silently skipped: $OUT"
run "$DP" --data-plane
[ -e "$TMP/dp-ran" ] && ok "--data-plane runs it" || bad "--data-plane did not run it: $OUT"

echo "ci-replica: requiresEnv reports NOT-RUN, naming the variable, instead of running"
RQ='{"version":1,"jobs":[{"name":"monitor","requiresEnv":["CIR_TEST_KEY"],"commands":["touch '"$TMP"'/rq-ran"]}]}'
unset CIR_TEST_KEY
run "$RQ"
[ -e "$TMP/rq-ran" ] && bad "ran a requiresEnv job with the variable unset" || ok "skipped with the variable unset"
grep -q 'NOT-RUN.*monitor.*CIR_TEST_KEY is unset' <<<"$OUT" && ok "NOT-RUN names the missing variable" || bad "no named NOT-RUN: $OUT"
CIR_TEST_KEY="" run "$RQ"
[ -e "$TMP/rq-ran" ] && bad "an empty variable counts as set" || ok "an empty variable counts as unset"
CIR_TEST_KEY=x run "$RQ"
[ -e "$TMP/rq-ran" ] && ok "runs once the variable is set" || bad "did not run with the variable set: $OUT"

echo "ci-replica: unmeasuredExitCodes are NOT-RUN, every other non-zero exit stays FAIL"
UM='{"version":1,"jobs":[{"name":"probe","unmeasuredExitCodes":[2],"commands":["exit CODE"]}]}'
run "${UM/CODE/2}"
grep -q 'NOT-RUN.*probe.*unmeasured: exit 2' <<<"$OUT" && ok "exit 2 reads NOT-RUN" || bad "exit 2 not unmeasured: $OUT"
grep -q '^PASS.*probe' <<<"$OUT" && bad "an unmeasured job read PASS" || ok "and never PASS"
[ "$RC" = 0 ] && ok "an unmeasured job alone does not fail the run" || bad "unmeasured made the run fail: rc=$RC"
run "${UM/CODE/1}"
grep -q '^FAIL.*probe' <<<"$OUT" && [ "$RC" = 1 ] && ok "exit 1 is still a FAIL" || bad "exit 1 not FAIL: rc=$RC $OUT"
run "${UM/CODE/0}"
grep -q '^PASS.*probe' <<<"$OUT" && ok "exit 0 is still PASS" || bad "exit 0 not PASS: $OUT"

echo "ci-replica: env and unset reach the child"
export CIR_TEST_LEAK="ambient"
run '{"version":1,"env":{"CIR_TEST_SET":"from-manifest"},"unset":["CIR_TEST_LEAK"],"jobs":[
  {"name":"envcheck","commands":["test \"$CIR_TEST_SET\" = from-manifest","test -z \"${CIR_TEST_LEAK-}\""]}
]}'
[ "$RC" = 0 ] && ok "env is set and unset is removed in the child" || bad "env handling: rc=$RC $OUT"
run '{"version":1,"env":{"A":"global"},"jobs":[
  {"name":"override","env":{"A":"job"},"commands":["test \"$A\" = job"]}
]}'
[ "$RC" = 0 ] && ok "a job-level env value wins over the global one" || bad "override: rc=$RC $OUT"

echo "ci-replica: a job starts from an empty environment plus the allow-list (#686)"
export CIR_SENTINEL="shell-credential"
SEES='"commands":["test \"${CIR_SENTINEL-}\" = shell-credential"]'
HIDDEN='"commands":["test -z \"${CIR_SENTINEL+set}\""]'
run '{"version":1,"jobs":[{"name":"a",'"$HIDDEN"'}]}'
[ "$RC" = 0 ] && ok "a job cannot see a variable only the caller's shell exports" || bad "sentinel leaked: rc=$RC $OUT"
run '{"version":1,"allowEnv":["CIR_SENTINEL"],"jobs":[{"name":"a",'"$SEES"'}]}'
[ "$RC" = 0 ] && ok "a top-level allowEnv lets it through" || bad "global allowEnv: rc=$RC $OUT"
run '{"version":1,"jobs":[{"name":"a","allowEnv":["CIR_SENTINEL"],'"$SEES"'},{"name":"b",'"$HIDDEN"'}]}'
[ "$RC" = 0 ] && ok "a job's allowEnv lets it through to that job alone" || bad "job allowEnv: rc=$RC $OUT"
run '{"version":1,"jobs":[{"name":"a","requiresEnv":["CIR_SENTINEL"],'"$SEES"'}]}'
[ "$RC" = 0 ] && ok "requiresEnv implies allowEnv" || bad "requiresEnv not implied: rc=$RC $OUT"
run '{"version":1,"unset":["CIR_SENTINEL","NODE_AUTH_TOKEN"],"allowEnv":["CIR_SENTINEL"],"jobs":[{"name":"a","commands":["test -z \"${CIR_SENTINEL+set}${NODE_AUTH_TOKEN+set}\""]}]}'
[ "$RC" = 0 ] && ok "unset wins over both allow-lists" || bad "unset lost: rc=$RC $OUT"
run '{"version":1,"allowEnv":["CIR_SENTINEL"],"env":{"CIR_SENTINEL":"manifest"},"jobs":[{"name":"a","commands":["test \"$CIR_SENTINEL\" = manifest"]}]}'
[ "$RC" = 0 ] && ok "the manifest's own value wins over an allowed ambient one" || bad "ambient beat env: rc=$RC $OUT"
echo 'export CIR_SENTINEL=from-profile' > "$TMP/profile"
BASH_ENV="$TMP/profile" run '{"version":1,"jobs":[{"name":"a",'"$HIDDEN"'}]}'
[ "$RC" = 0 ] && ok "BASH_ENV does not re-source a profile into a job" || bad "profile re-sourced: rc=$RC $OUT"
# shellcheck disable=SC2016  # expanded by the job's shell
NODE_AUTH_TOKEN=n GH_TOKEN=g GITHUB_TOKEN=h ANDROID_HOME=/a JAVA_HOME=/j NVM_DIR=/n LC_ALL=C XDG_CACHE_HOME=/x \
  LD_LIBRARY_PATH=/l \
  CHECK_SLOTS=1 MB_CHECK_LOCK_HELD=1 FLEET_HOLDER=f SANDBOX_LEASE_HOLDER=s \
  run '{"version":1,"jobs":[{"name":"a","commands":["test -n \"$PATH\" && test -n \"$HOME\"","test \"$NODE_AUTH_TOKEN$GH_TOKEN$GITHUB_TOKEN$ANDROID_HOME$JAVA_HOME$NVM_DIR$LC_ALL$XDG_CACHE_HOME$LD_LIBRARY_PATH\" = ngh/a/j/nC/x/l","test \"$CHECK_SLOTS$MB_CHECK_LOCK_HELD$FLEET_HOLDER$SANDBOX_LEASE_HOLDER\" = 11fs"]}]}'
[ "$RC" = 0 ] && ok "toolchain, package-token, lock and lease variables pass" || bad "allow-list: rc=$RC $OUT"
cir_leak() { :; }; export -f cir_leak
run '{"version":1,"jobs":[{"name":"a","commands":["! type cir_leak 2>/dev/null","test \"$(env | grep -c BASH_FUNC_)\" = 0"]}]}'
[ "$RC" = 0 ] && ok "a job cannot see an exported shell function" || bad "function leaked: rc=$RC $OUT"
unset -f cir_leak

# Allowed values are secrets, and argv is world-readable: every program the
# runner starts by name logs its arguments, and no value may be in the log.
ARGV="$TMP/argv.log"; mkdir -p "$TMP/spy"
for tool in env bash python3 git; do
  real="$(command -v "$tool")"
  printf '#!/bin/sh\nprintf "%%s\\n" "%s" "$@" >>"%s"\nexec "%s" "$@"\n' "$tool" "$ARGV" "$real" > "$TMP/spy/$tool"
  chmod +x "$TMP/spy/$tool"
done
# shellcheck disable=SC2016  # expanded by the job's shell
PATH="$TMP/spy:$PATH" NODE_AUTH_TOKEN=argv-spy-token GH_TOKEN=argv-spy-gh \
  run '{"version":1,"allowEnv":["CIR_SENTINEL"],"env":{"PLAIN":"manifest-value"},"jobs":[{"name":"a","commands":["test \"$CIR_SENTINEL$NODE_AUTH_TOKEN$GH_TOKEN\" = shell-credentialargv-spy-tokenargv-spy-gh"]}]}'
[ "$RC" = 0 ] && grep -qx 'PLAIN=manifest-value' "$ARGV" && grep -qx bash "$ARGV" \
  && ok "allowed values reach the job, and the spy sees the runner's argv" || bad "argv spy: rc=$RC $OUT"
# The job's own command names shell-credentialargv-spy-…; that line is the manifest's.
! grep -vF 'test "$CIR_SENTINEL' "$ARGV" | grep -E 'shell-credential|argv-spy' >/dev/null \
  && ok "no allowed value appears in any argv the runner builds" || bad "a value reached argv: $(grep -nE 'shell-credential|argv-spy' "$ARGV")"
MB_CHECK_ISSUE_TOKEN=x CHECK_SLOTS_KEY=x run '{"version":1,"jobs":[{"name":"a","commands":["test -z \"${MB_CHECK_ISSUE_TOKEN+set}${CHECK_SLOTS_KEY+set}\""]}]}'
[ "$RC" = 0 ] && ok "a name that only resembles a lock knob does not" || bad "lock pattern too wide: rc=$RC $OUT"
unset CIR_SENTINEL

echo "ci-replica: npm routed at the degraded mirror reaches the jobs; any other registry does not (#684)"
MIRJOB='{"version":1,"jobs":[{"name":"a","commands":["test \"${npm_config_registry-}|${npm_config_replace_registry_host-}\" = \"WANT\""]}]}'
npm_config_registry=http://127.0.0.1:4873/ npm_config_replace_registry_host=always run "${MIRJOB/WANT/http://127.0.0.1:4873/|always}"
[ "$RC" = 0 ] && grep -q 'npm registry=http://127.0.0.1:4873/' <<<"$OUT" && ok "the mirror passes, and the header names it" || bad "mirror env: rc=$RC $OUT"
npm_config_registry=https://registry.example.com/ npm_config_replace_registry_host=always run "${MIRJOB/WANT/|}"
[ "$RC" = 0 ] && ok "a remote registry is dropped" || bad "remote registry leaked: rc=$RC $OUT"
npm_config_registry=http://127.0.0.1:4873.example.com/ run "${MIRJOB/WANT/|}"
[ "$RC" = 0 ] && ok "a host that only starts like loopback is dropped" || bad "lookalike host leaked: rc=$RC $OUT"

echo "ci-replica: logs"
run '{"version":1,"jobs":[{"name":"logged","commands":["echo marker-in-log"]}]}'
[ -f "$TMP/logs/logged.log" ] && ok "a per-job log is written" || bad "no log file"
grep -q 'marker-in-log' "$TMP/logs/logged.log" 2>/dev/null && ok "the log holds the command output" || bad "output not captured"
grep -q '### exit: 0' "$TMP/logs/logged.log" 2>/dev/null && ok "the log records the exit code" || bad "exit code not logged"

echo "ci-replica: budget flag"
run '{"version":1,"jobs":[{"name":"slow","budgetSeconds":0,"commands":["true"]},{"name":"tight","budgetSeconds":1,"commands":["sleep 2"]}]}'
grep -q 'over budget' <<<"$OUT" && ok "an over-budget job is flagged" || bad "no budget flag: $OUT"
grep -q 'PASS.*tight' <<<"$OUT" && ok "over budget is still a PASS, not a FAIL" || bad "budget turned into a failure: $OUT"
grep -q 'contention' <<<"$OUT" && bad "the discriminator hint should only print when something failed" \
  || ok "no discriminator hint on an all-green run"
run '{"version":1,"jobs":[{"name":"broken","commands":["exit 4"]}]}'
grep -q 'contention' <<<"$OUT" \
  && ok "on a failure it prints the alone-vs-in-suite discriminator" || bad "no discriminator on failure: $OUT"

echo "ci-replica: selection"
run '{"version":1,"jobs":[{"name":"a","commands":["touch '"$TMP"'/sel-a"]},{"name":"b","commands":["touch '"$TMP"'/sel-b"]}]}' --job b
[ -e "$TMP/sel-b" ] && [ ! -e "$TMP/sel-a" ] && ok "--job runs only the named job" || bad "selection wrong: $OUT"
run '{"version":1,"jobs":[{"name":"a","commands":["true"]}]}' --job typo
[ "$RC" = 2 ] && ok "an unknown --job is refused, not silently an empty green run" || bad "typo accepted: rc=$RC $OUT"

echo "ci-replica: a --job run names every job it left out"
run '{"version":1,"jobs":[{"name":"a","commands":["true"]},{"name":"b","commands":["true"]},{"name":"c","commands":["true"]}]}' --job b
grep -q 'NOT-RUN.*a .*not selected' <<<"$OUT" && grep -q 'NOT-RUN.*c .*not selected' <<<"$OUT" \
  && ok "deselected jobs read NOT-RUN (not selected)" || bad "deselected jobs silent: $OUT"
grep -q '1 passed, 0 failed, 2 not run' <<<"$OUT" \
  && ok "and are counted, so the summary cannot read as a whole run" || bad "summary miscounts: $OUT"
grep -q 'NOT-RUN is not PASS' <<<"$OUT" && ok "the NOT-RUN banner fires for a partial run" || bad "no banner: $OUT"

echo "ci-replica: every run writes verdict.json"
V="$TMP/logs/verdict.json"
[ -f "$V" ] && ok "verdict.json is written" || bad "no verdict at $V: $OUT"
[ "$(jq -r .full "$V")" = false ] && ok "a --job run is recorded as full=false" || bad "partial run marked full: $(cat "$V")"
[ "$(jq -c .selectedJobs "$V")" = '["b"]' ] && ok "and names the jobs it selected" || bad "selectedJobs: $(cat "$V")"
[ "$(jq -r '[.jobs[]|"\(.name):\(.selected)"]|join(",")' "$V")" = "a:false,b:true,c:false" ] \
  && ok "each row says whether it was selected" || bad "selected flags: $(cat "$V")"
jq -e '.jobs[1].finishedAt|test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")' "$V" >/dev/null \
  && jq -e '.jobs[1].startedAt <= .jobs[1].finishedAt' "$V" >/dev/null \
  && ok "a job that ran records when it started and finished" || bad "job times: $(cat "$V")"
[ "$(jq -c '[.jobs[0].finishedAt, .jobs[2].finishedAt]' "$V")" = '[null,null]' ] \
  && ok "a deselected job records no time" || bad "deselected times: $(cat "$V")"
[ "$(jq -r .machine "$V")" = "$(hostname)" ] && ok "the machine defaults to the hostname" || bad "machine: $(jq -r .machine "$V")"
[ "$(jq -r .schema "$V")" = 2 ] && ok "the verdict is schema 2" || bad "schema: $(jq -r .schema "$V")"
OUT="$(CI_REPLICA_MACHINE_ID=laptop-kvm "$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs" --job b 2>&1)"
[ "$(jq -r .machine "$V")" = laptop-kvm ] && ok "CI_REPLICA_MACHINE_ID names the machine" || bad "machine override: $(jq -r .machine "$V") $OUT"
run '{"version":1,"jobs":[{"name":"a","commands":["true"]},{"name":"r","commands":["exit 4"]},{"name":"m","local":false,"localReason":"mac","commands":[]}]}'
[ "$(jq -r .full "$V")" = true ] && ok "a run with no --job is full=true" || bad "full run not marked: $(cat "$V")"
[ "$(jq -r .exit "$V")" = 1 ] && ok "a failing run records exit 1" || bad "exit not recorded: $(cat "$V")"
[ "$(jq -r '[.jobs[]|.name+":"+.result]|join(",")' "$V")" = "a:PASS,r:FAIL,m:NOT-RUN" ] \
  && ok "each job's result is recorded in manifest order" || bad "jobs wrong: $(cat "$V")"
[ "$(jq -r '.jobs[2].local' "$V")" = false ] && ok "a job's local flag rides along" || bad "local flag missing"
[ "$(jq -r .manifestSha256 "$V")" = "$(sha256sum "$ROOT/.claude/ci-replica.json" | cut -d' ' -f1)" ] \
  && ok "the manifest's sha256 is recorded" || bad "manifest hash wrong"
grep -q "verdict: $V  sha256=" <<<"$OUT" && ok "the run prints the verdict path and its hash" || bad "verdict not announced: $OUT"

echo "ci-replica: --list"
run '{"version":1,"jobs":[{"name":"a","commands":["false"]},{"name":"m","local":false,"localReason":"macOS","commands":[]}]}' --list
[ "$RC" = 0 ] && ok "--list exits 0" || bad "--list rc=$RC"
grep -q 'RUNS-HERE' <<<"$OUT" && ok "--list prints the runs-here column" || bad "no table: $OUT"

echo "ci-replica: a malformed manifest is refused, not half-run"
for bad_manifest in \
  '{"version":2,"jobs":[{"name":"a","commands":["true"]}]}' \
  '{"version":1}' \
  '{"version":1,"jobs":[]}' \
  '{"version":1,"jobs":[{"name":"a b","commands":["true"]}]}' \
  '{"version":1,"jobs":[{"name":"a","commands":["true"]},{"name":"a","commands":["true"]}]}' \
  '{"version":1,"jobs":[{"name":"a","commands":["echo one\necho two"]}]}' \
  '{"version":1,"jobs":[{"name":"a","local":false,"commands":[]}]}' \
  '{"version":1,"jobs":[{"name":"a","needsDataPlane":true,"commands":["true"]}]}' \
  '{"version":1,"jobs":[{"name":"a","commands":[]}]}' \
  '{"version":1,"jobs":[{"name":"a","requiresEnv":["not a name"],"commands":["true"]}]}' \
  '{"version":1,"jobs":[{"name":"a","allowEnv":["not a name"],"commands":["true"]}]}' \
  '{"version":1,"allowEnv":"PATH","jobs":[{"name":"a","commands":["true"]}]}' \
  '{"version":1,"jobs":[{"name":"a","unmeasuredExitCodes":[0],"commands":["true"]}]}' \
  'not json at all'
do
  run "$bad_manifest"
  [ "$RC" = 2 ] || bad "expected rc=2 for manifest: $bad_manifest (got $RC: $OUT)"
done
ok "every malformed manifest exits 2"

run '{"version":1,"jobs":[{"name":"a","commands":["true"]}]}' --manifest "$TMP/nope.json"
[ "$RC" = 2 ] && ok "a missing manifest exits 2 and says where the schema is" || bad "missing manifest: rc=$RC"
grep -q 'ci-replica-manifest' <<<"$OUT" && ok "and points at the schema doc" || bad "no pointer: $OUT"

echo "ci-replica: a job that changes the tree the next job measures"
# Every job runs against ONE working tree in sequence, so an undeclared write
# silently changes what every later job reads. CI cannot see this class at all:
# it gives each job its own checkout.
( cd "$ROOT" && echo base > tracked.txt && git add -A \
  && git -c user.email=t@t -c user.name=t commit -qm fixture )

run '{"version":1,"jobs":[
  {"name":"clean","commands":["true"]},
  {"name":"dirties","commands":["echo changed > tracked.txt"]}
]}'
[ "$RC" = 1 ] && ok "an undeclared write fails the run" || bad "expected rc=1, got $RC: $OUT"
grep -q 'tree-guard' <<<"$OUT"  && ok "and says tree-guard" || bad "no tree-guard row: $OUT"
grep -q 'tracked.txt' <<<"$OUT" && ok "and names the file it changed" || bad "file not named: $OUT"
grep -q 'PASS.*clean' <<<"$OUT" && ok "the job before it still reads PASS" || bad "clean job lost: $OUT"
( cd "$ROOT" && git checkout -q -- tracked.txt )

run '{"version":1,"jobs":[
  {"name":"declared","commands":["echo changed > tracked.txt"],"mutatesTree":["tracked.txt"]}
]}'
[ "$RC" = 0 ] && ok "a DECLARED write passes" || bad "declared write rejected: $OUT"
( cd "$ROOT" && git checkout -q -- tracked.txt )

# A new directory: `git status --porcelain` collapses it to `gen/` unless
# -uall is passed, and then no file-level pattern can ever match it.
run '{"version":1,"jobs":[
  {"name":"newdir","commands":["mkdir -p gen && echo x > gen/a.generated.ts"],"mutatesTree":["gen/*.generated.ts"]}
]}'
[ "$RC" = 0 ] && ok "a declared file inside a NEW directory passes" || bad "new-dir glob not matched: $OUT"
( cd "$ROOT" && rm -rf gen )

run '{"version":1,"jobs":[
  {"name":"red-and-dirty","commands":["echo changed > tracked.txt; exit 3"]}
]}'
grep -q 'tree-guard' <<<"$OUT" && ok "a FAILING job is still checked for dirt" || bad "guard skipped on failure: $OUT"
( cd "$ROOT" && git checkout -q -- tracked.txt )

run '{"version":1,"jobs":[
  {"name":"dirties","commands":["echo changed > tracked.txt"]}
]}' --no-tree-guard
[ "$RC" = 0 ] && ok "--no-tree-guard turns it off" || bad "opt-out ignored: $OUT"
( cd "$ROOT" && git checkout -q -- tracked.txt )

run '{"version":1,"jobs":[{"name":"bad","commands":["true"],"mutatesTree":"tracked.txt"}]}'
[ "$RC" = 2 ] && ok "a non-array mutatesTree is refused" || bad "expected rc=2, got $RC: $OUT"

echo "ci-replica: a tree dirty enough to overflow an env var still fails (#415)"
# #415: the guard used to hand both snapshots to python through the
# environment. A single env value over MAX_ARG_STRLEN (128 KiB) makes that
# `exec` fail with 126, and the old code read the empty capture as "no
# undeclared files" — a fail-open. 8000 untracked files comfortably clears
# 128 KiB of `git status --porcelain -uall` output (WSL's @lhci/cli left
# ~6,500 lines behind in the real repro).
run '{"version":1,"jobs":[
  {"name":"leaves-a-mess","commands":["mkdir -p bigdirt && seq 1 8000 | xargs -I{} touch bigdirt/f{}"]}
]}'
[ "$RC" = 1 ] && ok "an oversized dirty tree still fails the run, not silently PASS" \
  || bad "fail-open on an oversized status: rc=$RC $OUT"
grep -q 'tree-guard' <<<"$OUT" && ok "and it's reported as a tree-guard failure" \
  || bad "no tree-guard mention: $OUT"
grep -qE 'PASS +leaves-a-mess' <<<"$OUT" && bad "the dirty job must not read PASS" || ok "not reported PASS"
( cd "$ROOT" && rm -rf bigdirt )

echo "ci-replica: a tree-guard that cannot run git status is not a clean tree"
# Both snapshots used to be `git status … || true`: a failing status left two
# empty strings, which compare equal, and the job read PASS on a tree nobody
# measured. A corrupt index is one real way status fails.
run '{"version":1,"jobs":[
  {"name":"breaks-status","commands":["cp .git/index ../index.bak && echo garbage > .git/index"]}
]}'
( cd "$ROOT" && mv ../index.bak .git/index )
[ "$RC" = 1 ] && ok "a failed git status fails the run" || bad "fail-open on a failed git status: rc=$RC $OUT"
grep -q 'tree-guard: git status failed' <<<"$OUT" && ok "and says the tree was not measured" || bad "no tree-guard status row: $OUT"
git -C "$ROOT" status --porcelain >/dev/null || bad "fixture index not restored"

echo "ci-replica: --base reaches every job as CI_REPLICA_BASE"
# The repo needs a commit for --base to resolve against.
git -C "$ROOT" -c user.email=t@t -c user.name=t commit --quiet --allow-empty -m base >/dev/null 2>&1
BASEJOB='{"version":1,"allowEnv":["EXPECT_BASE"],"jobs":[{"name":"base","commands":["test \"${CI_REPLICA_BASE-unset}\" = \"$EXPECT_BASE\""]}]}'
EXPECT_BASE="unset" run "$BASEJOB"
[ "$RC" = 0 ] && ok "without --base, CI_REPLICA_BASE is not set" || bad "leaked a base: rc=$RC $OUT"
# An outer replica run with --base exports it to the job that runs this one
# (#521). The inner run was given no base, so its jobs must not see the outer.
CI_REPLICA_BASE=inherited EXPECT_BASE="unset" run "$BASEJOB"
[ "$RC" = 0 ] && ok "a caller's CI_REPLICA_BASE does not reach a run without --base" || bad "inherited the caller's base: rc=$RC $OUT"
CI_REPLICA_BASE=inherited EXPECT_BASE=HEAD run "$BASEJOB" --base HEAD
[ "$RC" = 0 ] && ok "--base wins over a caller's CI_REPLICA_BASE" || bad "caller's base won over --base: rc=$RC $OUT"
EXPECT_BASE=HEAD run "$BASEJOB" --base HEAD
[ "$RC" = 0 ] && ok "--base HEAD exports CI_REPLICA_BASE=HEAD" || bad "base not exported: rc=$RC $OUT"
grep -q 'base=HEAD' <<<"$OUT" && ok "and the header names it" || bad "header silent about base: $OUT"
run "$BASEJOB" --base no-such-ref
[ "$RC" = 2 ] && ok "an unresolvable --base is refused before any job runs" || bad "expected rc=2, got $RC: $OUT"
# The empty-range refusal a manifest pairs with it: HEAD..HEAD scans nothing.
run '{"version":1,"jobs":[{"name":"scan","commands":["n=$(git rev-list --count \"$(git merge-base \"${CI_REPLICA_BASE:-HEAD~0}\" HEAD)..HEAD\"); [ \"$n\" -gt 0 ]"]}]}' --base HEAD
[ "$RC" = 1 ] && ok "a manifest's empty-range refusal fails the job on a base equal to HEAD" || bad "empty range passed: rc=$RC $OUT"

echo "ci-replica: --base warns before the run when the base's manifest would refuse the verdict (#685)"
printf '%s' '{"version":1,"$n":"old","jobs":[{"name":"a","$m":"old","commands":["true"]}]}' > "$ROOT/.claude/ci-replica.json"
git -C "$ROOT" add .claude/ci-replica.json
git -C "$ROOT" -c user.email=t@t -c user.name=t commit --quiet -m manifest
run '{"version":1,"$n":"new","jobs":[{"name":"a","$m":"new","commands":["true"]}]}' --base HEAD
[ "$RC" = 0 ] && ! grep -q "differs from HEAD's" <<<"$OUT" && ok "a note-only difference is silent" || bad "note-only warned: rc=$RC $OUT"
run '{"version":1,"jobs":[{"name":"a","commands":["true"],"budgetSeconds":9}]}' --base HEAD
grep -q "differs from HEAD's" <<<"$OUT" && ok "any other difference is called out" || bad "no warning: $OUT"
[ "$(grep -n "differs from HEAD's" <<<"$OUT" | cut -d: -f1)" -lt "$(grep -n '==> a' <<<"$OUT" | cut -d: -f1)" ] && ok "before the first job runs" || bad "warned late: $OUT"
cp "$ROOT/.claude/ci-replica.json" "$TMP/given.json"
run '{"version":1,"jobs":[{"name":"a","commands":["true"]}]}' --base HEAD --manifest "$TMP/given.json"
! grep -q "differs from HEAD's" <<<"$OUT" && ok "an explicit --manifest is the caller's choice" || bad "warned on --manifest: $OUT"

echo "ci-replica: one run per worktree"
# A run that blocks until released holds the lock; a second run on the same
# root must refuse at once (rc 2) and name the holder, while a run on another
# worktree is unaffected. The blocker is the job, so the lock is held by a run
# that is genuinely in progress, not a fixture file.
printf '%s' '{"version":1,"jobs":[{"name":"hold","commands":["while [ ! -e '"$TMP"'/release ]; do sleep 0.1; done"]}]}' > "$ROOT/.claude/ci-replica.json"
"$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs-hold" >/dev/null 2>&1 &
HOLD_PID=$!
# Wait until the background run actually holds the lock (its own pid in the
# lock file); on a loaded box manifest parsing alone can take seconds, and a
# second run started before then would become the holder itself.
for _ in $(seq 1 600); do grep -q "^pid $HOLD_PID " "$ROOT/.git/ci-replica.lock" 2>/dev/null && break; sleep 0.1; done
grep -q "^pid $HOLD_PID " "$ROOT/.git/ci-replica.lock" 2>/dev/null || bad "the holding run never took the lock"
# Release the holder however this case ends, so a regression cannot hang the suite.
trap 'touch "$TMP/release"; rm -rf "$TMP"' EXIT
OUT="$(timeout 120 "$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs-second" 2>&1)"; RC=$?
[ "$RC" = 2 ] && ok "a second run on the same worktree is refused" || bad "concurrent run not refused: rc=$RC $OUT"
grep -q "another ci-replica run holds" <<<"$OUT" && grep -q "pid $HOLD_PID" <<<"$OUT" \
  && ok "and the refusal names the holder's pid" || bad "refusal does not name the holder: $OUT"
OTHER="$TMP/other"
mkdir -p "$OTHER/.claude"; git init --quiet "$OTHER"
printf '%s' '{"version":1,"jobs":[{"name":"ok","commands":["true"]}]}' > "$OTHER/.claude/ci-replica.json"
OUT="$("$CIR" --repo-root "$OTHER" --log-dir "$TMP/logs-other" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "a run on a different worktree is not blocked" || bad "unrelated worktree blocked: rc=$RC $OUT"
touch "$TMP/release"; wait "$HOLD_PID"; HRC=$?
[ "$HRC" = 0 ] && ok "the holding run itself completes" || bad "holding run failed: rc=$HRC"
run '{"version":1,"jobs":[{"name":"after","commands":["true"]}]}'
[ "$RC" = 0 ] && ok "the lock is free again once the holder exits" || bad "lock leaked past the holder: rc=$RC $OUT"
# A job that leaves a process running must not keep the worktree locked.
run '{"version":1,"jobs":[{"name":"daemon","commands":["(sleep 30 &) ; true"]}]}'
run '{"version":1,"jobs":[{"name":"next","commands":["true"]}]}'
[ "$RC" = 0 ] && ok "a process a job leaves running does not hold the lock" || bad "leftover child kept the lock: rc=$RC $OUT"

echo "ci-replica: waits for an in-flight worktree bootstrap (#493)"
# A bootstrap log with no rc marker is a priming still installing into the tree.
echo priming > "$ROOT/.git/worktree-bootstrap.log"
OUT="$(CI_REPLICA_BOOTSTRAP_WAIT=1 "$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs-boot" 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q "has not finished priming" <<<"$OUT" \
  && ok "a run is refused while the bootstrap never finishes" || bad "ran during a bootstrap: rc=$RC $OUT"
( sleep 2; echo 0 > "$ROOT/.git/worktree-bootstrap.rc" ) &
OUT="$(CI_REPLICA_BOOTSTRAP_WAIT=30 "$CIR" --repo-root "$ROOT" --log-dir "$TMP/logs-boot2" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "still priming" <<<"$OUT" \
  && ok "a run waits for the bootstrap, then proceeds" || bad "did not wait then run: rc=$RC $OUT"
rm -f "$ROOT/.git/worktree-bootstrap.log" "$ROOT/.git/worktree-bootstrap.rc"

echo "ci-replica: refuses a mirrored worktree on the wrong package versions (#699)"
MR="$TMP/mirror-main"; git init -q -b main "$MR"
mkdir -p "$MR/.claude" "$MR/node_modules/bar"
echo '{"worktree":{"strategy":"mirror"}}' >"$MR/.claude/repo.json"
echo '{"version":1,"jobs":[{"name":"a","commands":["true"]}]}' >"$MR/.claude/ci-replica.json"
echo node_modules >"$MR/.gitignore"
echo '{"lockfileVersion":3,"packages":{"node_modules/bar":{"version":"2.0.0"}}}' >"$MR/package-lock.json"
echo '{"name":"bar","version":"1.0.0"}' >"$MR/node_modules/bar/package.json"
git -C "$MR" add . && git -C "$MR" -c user.name=t -c user.email=t@t commit -q -m init
git -C "$MR" worktree add -q "$TMP/mirror-wt" -b wt
OUT="$("$CIR" --repo-root "$TMP/mirror-wt" --log-dir "$TMP/logs-mir" 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q "node_modules/bar wants 2.0.0, has 1.0.0" <<<"$OUT" && grep -q "npm ci" <<<"$OUT" \
  && ok "refused before the first job, naming the install" || bad "ran on wrong packages: rc=$RC $OUT"
mkdir -p "$TMP/mirror-wt/node_modules/bar"; echo '{"name":"bar","version":"2.0.0"}' >"$TMP/mirror-wt/node_modules/bar/package.json"
OUT="$("$CIR" --repo-root "$TMP/mirror-wt" --log-dir "$TMP/logs-mir2" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "runs once the tree has its own install" || bad "still refused: rc=$RC $OUT"

echo "ci-replica: a command that reads stdin cannot truncate the job list"
run '{"version":1,"jobs":[
  {"name":"eats-stdin","commands":["cat >/dev/null","false"]},
  {"name":"after","commands":["true"]}
]}'
[ "$RC" = 1 ] && grep -qE 'FAIL +eats-stdin' <<<"$OUT" \
  && ok "the command after a stdin reader still runs and fails the job" || bad "stdin reader truncated the job: rc=$RC $OUT"
grep -qE 'PASS +after' <<<"$OUT" \
  && ok "the next job still runs after a stdin reader" || bad "stdin reader ate the job list: $OUT"

echo "ci-replica: a job sees no display unless the manifest sets one"
DISPLAY=:0 WAYLAND_DISPLAY=wayland-0 run '{"version":1,"jobs":[{"name":"headless","commands":["test -z \"${DISPLAY-}${WAYLAND_DISPLAY-}\""]}]}'
[ "$RC" = 0 ] && ok "the caller's display is not inherited" || bad "display leaked into the job: rc=$RC $OUT"
DISPLAY=:0 run '{"version":1,"env":{"DISPLAY":":7"},"jobs":[{"name":"headed","commands":["test \"$DISPLAY\" = :7"]}]}'
[ "$RC" = 0 ] && ok "a manifest's own DISPLAY reaches the job" || bad "manifest DISPLAY lost: rc=$RC $OUT"

echo "ci-replica: the shipped example manifest is valid"
EXAMPLE="$(cd "$HERE/.." && pwd)/skills/operating-a-fleet/references/ci-replica.example.json"
if [ -f "$EXAMPLE" ]; then
  OUT="$("$CIR" --repo-root "$ROOT" --manifest "$EXAMPLE" --list 2>&1)"; RC=$?
  [ "$RC" = 0 ] && ok "the documented example loads" || bad "example manifest rejected: $OUT"
  grep -q 'ios-simulator' <<<"$OUT" && ok "and declares its unrunnable jobs" || bad "example missing local:false jobs"
else
  bad "example manifest not found at $EXAMPLE"
fi

[ "$fail" = 0 ] && echo "ci-replica: all cases passed"
exit "$fail"
