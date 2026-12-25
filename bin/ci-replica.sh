#!/usr/bin/env bash
# ci-replica.sh — run a repo's CI locally from a declarative manifest.
#
# Why declarative: an agent reading ci.yml and improvising the equivalent is not
# a gate. Two validators did that on one tree and disagreed about what counted —
# both reported green, each having skipped a different job. A gate two people
# read differently measures nothing. So the jobs live in a committed file,
# `.claude/ci-replica.json`, and this script is the only interpreter.
#
# Guarantees this script makes, each of which has been a real failure somewhere:
#   - exit codes are the command's own; nothing is ever piped into anything
#   - a job that CANNOT run here (macOS, CodeQL) reports NOT-RUN, never PASS
#   - NOT-RUN is called out in the summary, so a green-looking table cannot be
#     mistaken for coverage it does not have
#   - a job starts from an empty environment, as on a runner, plus the allow-list
#     in `job_env_name_allowed` and the names the manifest admits (`allowEnv`,
#     `requiresEnv`). A credential the calling shell exports would otherwise make
#     a module that throws without it pass here and fail in CI, or let a job reach
#     a live service
#   - variables named in `unset` are removed even when the allow-list has them
#
#   ci-replica.sh [--manifest PATH] [--job NAME]... [--data-plane] [--list]
#                 [--log-dir DIR] [--repo-root DIR] [--no-tree-guard]
#                 [--base REF]
#
# --base REF exports CI_REPLICA_BASE=REF to every job: the ref a manifest's
# diff-scoped commands measure against in place of a PR's base. A manifest
# reads it as "${CI_REPLICA_BASE:-origin/dev}" (or its own default). A
# promotion head sits ON its default base, so its range is empty and a scan of
# it passes having read nothing; gate one with --base origin/main.
# Without --base no job sees one: a CI_REPLICA_BASE inherited from the
# caller (an outer replica run with --base, whose job runs this one) is
# removed, so the base a job measures against is always the one this run was
# given.
#
# With --base and no --manifest, a head manifest that differs from REF's in more
# than `$`-prefixed documentation keys is called out before any job runs:
# fleet-merge.sh judges the verdict against the base's manifest, so it would
# refuse the finished run.
#
# npm routed at the degraded mirror by environment
# (npm_config_registry=http://127.0.0.1:PORT/ npm_config_replace_registry_host=always,
# references/degraded-registry.md) reaches the jobs. Any other registry in the
# caller's environment does not.
#
# Every run writes <log-dir>/verdict.json: the SHA and tree state it started
# from, the machine (CI_REPLICA_MACHINE_ID, else the hostname), the manifest's
# sha256, whether it was full or which --job names it selected, and per job the
# result with the UTC time it started and finished.
#
# Exit 0 when no job FAILed, 1 when any did, 2 on a bad manifest or usage.
set -uo pipefail

PROG="$(basename "$0")"
ORIG_ARGS="$*"
MANIFEST=""
MANIFEST_GIVEN=0
LOG_DIR=""
ROOT=""
DATA_PLANE=0
LIST_ONLY=0
TREE_GUARD=1
BASE=""
SELECTED=()

die() { echo "$PROG: $*" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --manifest)  MANIFEST="${2:-}"; MANIFEST_GIVEN=1; shift 2 || die "--manifest needs a path" ;;
    --job)       SELECTED+=("${2:-}"); shift 2 || die "--job needs a name" ;;
    --log-dir)   LOG_DIR="${2:-}"; shift 2 || die "--log-dir needs a path" ;;
    --repo-root) ROOT="${2:-}"; shift 2 || die "--repo-root needs a path" ;;
    --data-plane) DATA_PLANE=1; shift ;;
    --no-tree-guard) TREE_GUARD=0; shift ;;
    --base)      BASE="${2:-}"; shift 2 || die "--base needs a ref"; [ -n "$BASE" ] || die "--base needs a ref" ;;
    --list)      LIST_ONLY=1; shift ;;
    -h|--help)   sed -n '2,'"$(($(grep -n '^set -uo' "$0" | cut -d: -f1) - 1))"'p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option '$1'" ;;
  esac
done

if [ -z "$ROOT" ]; then
  ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" \
    || die "not in a git repository; pass --repo-root"
fi
[ -d "$ROOT" ] || die "repo root '$ROOT' is not a directory"
[ -n "$MANIFEST" ] || MANIFEST="$ROOT/.claude/ci-replica.json"
[ -f "$MANIFEST" ] || die "no manifest at $MANIFEST (see skills/operating-a-fleet/references/ci-replica-manifest.md)"
command -v python3 >/dev/null 2>&1 || die "python3 is required to read the manifest"

PLAN="$(mktemp -d)"

# Paths moved aside for a `withoutFiles` job, as `original<TAB>stashed` lines.
# Restored before the plan directory is removed — an aborted run that leaves a
# repo's `.env.local` renamed is worse than the problem the field solves, so
# the trap covers INT and TERM as well as EXIT (#391).
WITHOUT_ACTIVE="$PLAN/without-active"
: > "$WITHOUT_ACTIVE"
restore_without() {
  [ -s "$WITHOUT_ACTIVE" ] || return 0
  local src stashed
  while IFS="	" read -r src stashed; do
    [ -n "$src" ] || continue
    [ -e "$stashed" ] || continue
    mkdir -p "$(dirname "$src")"
    mv -f "$stashed" "$src"
  done < "$WITHOUT_ACTIVE"
  : > "$WITHOUT_ACTIVE"
}
trap 'restore_without; rm -rf "$PLAN"' EXIT
trap 'restore_without; rm -rf "$PLAN"; exit 130' INT
trap 'restore_without; rm -rf "$PLAN"; exit 143' TERM

# Expand the manifest into one directory per job: .meta (key=value), .cmds (one
# command per line), .env (KEY=VALUE), .unset (one name per line). Passing the
# plan through files instead of shell variables keeps quoting out of the picture
# entirely — a command with quotes, $ or & in it survives byte-for-byte.
MANIFEST="$MANIFEST" PLAN="$PLAN" python3 <<'PY'
import json, os, re, sys

manifest_path = os.environ["MANIFEST"]
plan = os.environ["PLAN"]

def bail(msg):
    print(f"ci-replica: {manifest_path}: {msg}", file=sys.stderr)
    sys.exit(2)

try:
    with open(manifest_path) as fh:
        m = json.load(fh)
except Exception as exc:
    bail(f"is not readable JSON: {exc}")

if not isinstance(m, dict):
    bail("top level must be an object")
if m.get("version") != 1:
    bail(f"unsupported version {m.get('version')!r}; this script speaks version 1")

jobs = m.get("jobs")
if not isinstance(jobs, list) or not jobs:
    bail("`jobs` must be a non-empty array")

global_env = m.get("env") or {}
global_unset = m.get("unset") or []
def env_names(value, where):
    if not isinstance(value, list) or any(
        not isinstance(x, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", x) for x in value
    ):
        bail(f"{where} must be an array of variable names")
    return value

global_allow = env_names(m.get("allowEnv") or [], "top-level `allowEnv`")
if not isinstance(global_env, dict):
    bail("top-level `env` must be an object")
if not isinstance(global_unset, list):
    bail("top-level `unset` must be an array")

with open(os.path.join(plan, "log-dir"), "w") as fh:
    fh.write(str(m.get("logDir") or ".ci-replica"))

names = []
order = []
for i, job in enumerate(jobs):
    if not isinstance(job, dict):
        bail(f"jobs[{i}] must be an object")
    name = job.get("name")
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", name or ""):
        bail(f"jobs[{i}].name must be a [A-Za-z0-9._-] string, got {name!r}")
    if name in names:
        bail(f"duplicate job name {name!r}")
    names.append(name)

    cmds = job.get("commands")
    if not isinstance(cmds, list):
        bail(f"job {name}: `commands` must be an array")
    runnable = job.get("local", True) is not False
    if runnable and not cmds:
        bail(f"job {name}: has no commands; mark it \"local\": false if it cannot run here")
    for c in cmds:
        if not isinstance(c, str) or not c.strip():
            bail(f"job {name}: every command must be a non-empty string")
        if "\n" in c:
            bail(f"job {name}: a command may not contain a newline — put the sequence in a repo script")

    local_reason = job.get("localReason") or ""
    if not runnable and not local_reason:
        bail(f"job {name}: \"local\": false requires `localReason` saying why and where it IS verified")
    needs_dp = bool(job.get("needsDataPlane"))
    dp_reason = job.get("dataPlaneReason") or ""
    if needs_dp and not dp_reason:
        bail(f"job {name}: `needsDataPlane` requires `dataPlaneReason`")

    # `requiresEnv`: variables the job cannot measure anything without (an
    # ops-channel API key). Absent or empty in the runner's environment, the job
    # is NOT-RUN naming the variable, never a PASS on a check that did not run.
    # `unmeasuredExitCodes`: exit codes a command uses to say "I could not read
    # the thing" (an unreachable API) as distinct from "I read it and it is
    # wrong". Those are NOT-RUN too; every other non-zero exit is still a FAIL.
    requires_env = env_names(job.get("requiresEnv") or [], f"job {name}: `requiresEnv`")
    # `allowEnv`: names passed from the runner's environment on top of the
    # built-in allow-list. A variable a job requires is one it must see.
    allow_env = env_names(job.get("allowEnv") or [], f"job {name}: `allowEnv`")
    unmeasured = job.get("unmeasuredExitCodes") or []
    if not isinstance(unmeasured, list) or any(
        not isinstance(x, int) or isinstance(x, bool) or not 1 <= x <= 255 for x in unmeasured
    ):
        bail(f"job {name}: `unmeasuredExitCodes` must be an array of integers 1-255")

    budget = job.get("budgetSeconds", 0)
    if not isinstance(budget, int) or isinstance(budget, bool) or budget < 0:
        bail(f"job {name}: `budgetSeconds` must be a non-negative integer")

    mutates = job.get("mutatesTree") or []
    if not isinstance(mutates, list) or any(
        not isinstance(x, str) or not x.strip() or "\n" in x for x in mutates
    ):
        bail(f"job {name}: `mutatesTree` must be an array of non-empty single-line paths")

    # `withoutFiles`: paths that MUST be absent while this job runs. Two jobs
    # in MuscleBuddy's manifest carried the same instruction as prose — move
    # `apps/web/.env.local` aside, run, put it back — for two different reasons
    # (an authenticated axe scan inheriting a live Supabase session; the
    # ambient-env guard failing on VITE_API_URL disagreement). Neither was
    # enforced, and a validator who forgot got a failure pointing somewhere
    # else entirely (#391).
    without = job.get("withoutFiles") or []
    if not isinstance(without, list):
        bail(f"job {name}: `withoutFiles` must be an array")
    for x in without:
        if not isinstance(x, str) or not x.strip() or "\n" in x:
            bail(f"job {name}: `withoutFiles` entries must be non-empty single-line paths")
        if os.path.isabs(x):
            bail(f"job {name}: withoutFiles {x!r} must be relative to the repo root")
        if os.path.normpath(x).startswith(".."):
            bail(f"job {name}: withoutFiles {x!r} escapes the repo root")

    job_env = job.get("env") or {}
    job_unset = job.get("unset") or []
    if not isinstance(job_env, dict):
        bail(f"job {name}: `env` must be an object")
    if not isinstance(job_unset, list):
        bail(f"job {name}: `unset` must be an array")

    d = os.path.join(plan, "jobs", f"{i:03d}")
    os.makedirs(d)
    order.append(f"{i:03d}\t{name}")
    with open(os.path.join(d, "meta"), "w") as fh:
        fh.write(f"name={name}\n")
        fh.write(f"local={'1' if runnable else '0'}\n")
        fh.write(f"local_reason={local_reason}\n")
        fh.write(f"needs_data_plane={'1' if needs_dp else '0'}\n")
        fh.write(f"data_plane_reason={dp_reason}\n")
        fh.write(f"budget={budget}\n")
        fh.write("requires_env=" + " ".join(requires_env) + "\n")
        fh.write("unmeasured_codes=" + " ".join(str(x) for x in unmeasured) + "\n")
    with open(os.path.join(d, "mutates"), "w") as fh:
        fh.write("".join(x + "\n" for x in mutates))
    with open(os.path.join(d, "without"), "w") as fh:
        fh.write("".join(x + "\n" for x in without))
    with open(os.path.join(d, "allow"), "w") as fh:
        fh.write("".join(x + "\n" for x in global_allow + allow_env + requires_env))
    with open(os.path.join(d, "cmds"), "w") as fh:
        fh.write("".join(c + "\n" for c in cmds))
    merged = dict(global_env)
    merged.update(job_env)
    with open(os.path.join(d, "env"), "w") as fh:
        for k, v in merged.items():
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", str(k)):
                bail(f"job {name}: {k!r} is not a valid environment variable name")
            if "\n" in str(v):
                bail(f"job {name}: env {k} value may not contain a newline")
            fh.write(f"{k}={v}\n")
    with open(os.path.join(d, "unset"), "w") as fh:
        for k in list(global_unset) + list(job_unset):
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", str(k)):
                bail(f"job {name}: cannot unset {k!r} — not a valid variable name")
            fh.write(f"{k}\n")

with open(os.path.join(plan, "order"), "w") as fh:
    fh.write("\n".join(order) + "\n")
PY
[ $? -eq 0 ] || exit 2

[ -n "$LOG_DIR" ] || LOG_DIR="$ROOT/$(cat "$PLAN/log-dir")"
mkdir -p "$LOG_DIR" || die "cannot create log dir $LOG_DIR"

meta_get() { sed -n "s/^$2=//p" "$1/meta" | head -1; }

selected_wanted() {
  [ ${#SELECTED[@]} -eq 0 ] && return 0
  local want
  for want in "${SELECTED[@]}"; do [ "$want" = "$1" ] && return 0; done
  return 1
}

# Validate --job names against the manifest up front: a typo would otherwise run
# nothing and report an all-green empty table.
if [ ${#SELECTED[@]} -gt 0 ]; then
  for want in "${SELECTED[@]}"; do
    grep -q "	$want\$" "$PLAN/order" || die "no job named '$want' in $MANIFEST"
  done
fi

if [ "$LIST_ONLY" = 1 ]; then
  printf '%-24s %-9s %s\n' JOB RUNS-HERE NOTE
  while IFS="	" read -r idx name; do
    d="$PLAN/jobs/$idx"
    if [ "$(meta_get "$d" local)" = 0 ]; then
      printf '%-24s %-9s %s\n' "$name" "no" "$(meta_get "$d" local_reason)"
    elif [ "$(meta_get "$d" needs_data_plane)" = 1 ]; then
      printf '%-24s %-9s %s\n' "$name" "--data-plane" "$(meta_get "$d" data_plane_reason)"
    else
      printf '%-24s %-9s %s\n' "$name" "yes" "$(wc -l < "$d/cmds" | tr -d ' ') command(s)"
    fi
  done < "$PLAN/order"
  exit 0
fi

# One run per worktree. Two runs on one tree interleave: each job's tree-guard
# sees the other run's writes, and a job reads files the other is rewriting, so
# both verdicts are noise. The lock lives in the worktree's own git dir, so
# validators on separate worktrees never contend. It is held on fd 9 for the
# whole run and closed for every job command, so a process a job leaves running
# cannot keep it.
GIT_DIR_ABS="$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null)" \
  || die "cannot resolve the git dir of $ROOT"
RUN_LOCK="$GIT_DIR_ABS/ci-replica.lock"
command -v flock >/dev/null 2>&1 || die "flock is required to hold the worktree lock"
exec 9>>"$RUN_LOCK"
if ! flock -n 9; then
  holder="$(cat "$RUN_LOCK" 2>/dev/null)"
  die "another ci-replica run holds $ROOT (${holder:-holder unknown}); two runs on one worktree corrupt both verdicts — wait for it, or run in a separate worktree"
fi
printf 'pid %s since %s: %s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${ORIG_ARGS:-(no args)}" > "$RUN_LOCK"

# A worktree created moments ago is still being primed by worktree-bootstrap
# (a log, no rc marker yet), and that priming installs into the same
# node_modules a job is about to read (#493). Wait for it rather than race it.
BOOT_WAIT="${CI_REPLICA_BOOTSTRAP_WAIT:-600}"
if [ -e "$GIT_DIR_ABS/worktree-bootstrap.log" ] && [ ! -e "$GIT_DIR_ABS/worktree-bootstrap.rc" ]; then
  echo "ci-replica: worktree-bootstrap is still priming $ROOT; waiting up to ${BOOT_WAIT}s for $GIT_DIR_ABS/worktree-bootstrap.rc" >&2
  waited=0
  while [ ! -e "$GIT_DIR_ABS/worktree-bootstrap.rc" ] && [ "$waited" -lt "$BOOT_WAIT" ]; do
    sleep 5
    waited=$((waited + 5))
  done
  [ -e "$GIT_DIR_ABS/worktree-bootstrap.rc" ] \
    || die "worktree-bootstrap has not finished priming $ROOT after ${BOOT_WAIT}s (see $GIT_DIR_ABS/worktree-bootstrap.log); a run now would race its install"
fi

# A mirrored worktree resolves packages up into the main checkout. One whose
# lockfile asks for other versions runs every job against the wrong packages, and
# reports the failures as the code's. Judged from the install, so it clears
# itself once the tree's own `npm ci` has run.
MAIN_TREE="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")"
if [ "$MAIN_TREE" != "$(cd "$ROOT" && pwd -P)" ] && [ -f "$ROOT/package-lock.json" ] \
  && python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get("worktree",{}).get("strategy") != "mirror")' "$ROOT/.claude/repo.json" 2>/dev/null; then
  unmet_rc=0
  unmet="$(node "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/unmet-packages.mjs" "$ROOT" "$MAIN_TREE")" || unmet_rc=$?
  [ "$unmet_rc" != 3 ] \
    || die "$(wc -l <<<"$unmet") package(s) in $ROOT are not at the version its package-lock.json asks for (first: $(head -1 <<<"$unmet")); every job would test the wrong packages. Install them: (cd $ROOT && ~/.claude/bin/with-check-lock.sh --writer npm ci)"
fi

# A base that does not resolve would make every diff-scoped command fail on
# `git merge-base`, which reads as a finding about the diff. Refuse it here.
if [ -n "$BASE" ]; then
  git -C "$ROOT" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null \
    || die "--base '$BASE' is not a commit in $ROOT (fetch it first?)"
  export CI_REPLICA_BASE="$BASE"
else
  unset CI_REPLICA_BASE
fi

# Judged before the first job, not after the last: the merge gate reads the base's
# manifest, and a full run takes hours.
if [ -n "$BASE" ] && [ "$MANIFEST_GIVEN" = 0 ] \
   && git -C "$ROOT" show "$BASE:.claude/ci-replica.json" > "$PLAN/base-manifest" 2>/dev/null; then
  if ! HEAD_M="$MANIFEST" BASE_M="$PLAN/base-manifest" python3 - <<'CMPPY'
import json, os, sys
def load(path):
    def strip(o): return {k: v for k, v in o.items() if not k.startswith("$")}
    m = strip(json.load(open(path)))
    m["jobs"] = [strip(j) for j in m.get("jobs", [])]
    return m
try:
    sys.exit(0 if load(os.environ["HEAD_M"]) == load(os.environ["BASE_M"]) else 1)
except Exception:
    sys.exit(1)
CMPPY
  then
    echo "ci-replica: WARNING: this manifest differs from $BASE's. fleet-merge.sh judges the verdict against the base's manifest and will refuse this run, unless only commands/expect* changed and it is given --accept-head-manifest. To gate a merge into $BASE: git -C $ROOT show $BASE:.claude/ci-replica.json > FILE, then re-run with --manifest FILE" >&2
  fi
fi

# The caller's variables a job may see. Everything else is dropped: a GitHub
# runner has none of it. Exact names, plus the families whose members only
# locate a toolchain or describe the locale.
job_env_name_allowed() {
  case "$1" in
    PATH|HOME|USER|LOGNAME|SHELL|LANG|LC_*|TERM|TMPDIR|XDG_*) return 0 ;;
    # LD_LIBRARY_PATH: where a box without root keeps the shared libraries a runner
    # installs system-wide. Chromium does not start without them.
    NVM_DIR|ANDROID_*|JAVA_HOME|LD_LIBRARY_PATH) return 0 ;;
    NODE_AUTH_TOKEN|GH_TOKEN|GITHUB_TOKEN|CI_REPLICA_BASE) return 0 ;;
    FLEET_HOLDER|FLEET_LEASE_REF_PREFIX|FLEET_LEASE_REPO|FLEET_LEASE_TTL|SANDBOX_LEASE_HOLDER) return 0 ;;
  esac
  # with-check-lock.sh's knobs, bare or under a repo's envPrefix (MB_CHECK_SLOTS).
  # LOCK_HELD among them: a job inside a held slot must not queue behind itself.
  [[ "$1" =~ ^([A-Z0-9]+_)?CHECK_(SLOTS|LOCK_DIR|LOCK_HELD|TIMEOUT|REPORT_SECS|NARROWED_TIMEOUT|IDLE_STALL_SECS|MAX_LOAD|MIN_AVAIL_MB|MEM_WAIT|NEED_MB)$ ]]
}
MIRROR_ENV=()
if [[ "${npm_config_registry:-}" =~ ^http://127\.0\.0\.1:[0-9]+/?$ ]]; then
  MIRROR_ENV=("npm_config_registry=$npm_config_registry")
  [ -z "${npm_config_replace_registry_host:-}" ] \
    || MIRROR_ENV+=("npm_config_replace_registry_host=$npm_config_replace_registry_host")
fi

echo "ci-replica: $MANIFEST"
echo "            root=$ROOT logs=$LOG_DIR"
[ -n "$BASE" ] && echo "            base=$BASE (CI_REPLICA_BASE)"
[ ${#MIRROR_ENV[@]} -gt 0 ] && echo "            npm registry=$npm_config_registry (degraded mirror)"
echo ""

RESULTS="$PLAN/results"
: > "$RESULTS"
TIMES="$PLAN/times"
: > "$TIMES"
any_fail=0

# The tree and HEAD the run STARTS from: what `verdict.json` describes. A tree
# that is dirty here is measured as-is, so the verdict says so rather than
# naming a commit it did not test.
RUN_SHA=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo "")
RUN_TREE_CLEAN=1
[ -z "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ] || RUN_TREE_CLEAN=0

while IFS="	" read -r idx name; do
  # A deselected job is a row, not an absence. Skipping it silently made a
  # `--job lint --job test` run print "N passed, 0 failed, 0 not run" — a partial
  # run reading as a whole one (MuscleBuddy#8958).
  if ! selected_wanted "$name"; then
    printf 'NOT-RUN  %-22s not selected (--job)\n' "$name"
    printf 'NOT-RUN\t%s\t0\tnot selected (--job)\n' "$name" >> "$RESULTS"
    continue
  fi
  d="$PLAN/jobs/$idx"
  log="$LOG_DIR/$name.log"
  budget="$(meta_get "$d" budget)"

  if [ "$(meta_get "$d" local)" = 0 ]; then
    printf 'NOT-RUN  %-22s %s\n' "$name" "$(meta_get "$d" local_reason)"
    printf 'NOT-RUN\t%s\t0\t%s\n' "$name" "$(meta_get "$d" local_reason)" >> "$RESULTS"
    continue
  fi
  if [ "$(meta_get "$d" needs_data_plane)" = 1 ] && [ "$DATA_PLANE" != 1 ]; then
    printf 'NOT-RUN  %-22s needs a data plane; re-run with --data-plane (%s)\n' \
      "$name" "$(meta_get "$d" data_plane_reason)"
    printf 'NOT-RUN\t%s\t0\tneeds --data-plane: %s\n' "$name" "$(meta_get "$d" data_plane_reason)" >> "$RESULTS"
    continue
  fi

  missing_env=""
  for var in $(meta_get "$d" requires_env); do
    [ -n "${!var:-}" ] || missing_env="$missing_env${missing_env:+, }$var"
  done
  if [ -n "$missing_env" ]; then
    printf 'NOT-RUN  %-22s not run: %s is unset\n' "$name" "$missing_env"
    printf 'NOT-RUN\t%s\t0\tnot run: %s is unset\n' "$name" "$missing_env" >> "$RESULTS"
    continue
  fi

  # The job inherits this environment minus every name that is not allowed, one
  # `env -u NAME` each. Not `env -i NAME=value`: that would put a token in env's
  # argv, which any process can read through ps. Only names, the manifest's own
  # KEY=VALUEs (committed, so not secret; they win) and the mirror's loopback
  # settings are arguments. The names come from `env -0`, what a child really
  # inherits; `compgen -e` misses exported functions (BASH_FUNC_*). `unset` drops
  # a name from the allowed set; exporting it empty is a different thing and
  # several checks cannot tell the difference.
  # No display survives, as on a runner: a stuck WSLg session stops headless
  # Chromium firing requestAnimationFrame, which fails a whole browser suite
  # (#659). A job that needs one names it in `env`.
  # OLDPWD is named outright: the `cd` that starts each command sets it.
  envargs=(-u OLDPWD)
  declare -A manifest_allows=() manifest_unsets=()
  while IFS= read -r k; do [ -n "$k" ] && manifest_allows["$k"]=1; done < "$d/allow"
  while IFS= read -r k; do [ -n "$k" ] && manifest_unsets["$k"]=1; done < "$d/unset"
  # A list that could not be read removes nothing, so it stops the run.
  mapfile -d '' -t inherited < <(command env -0)
  wait "$!" && [ "${#inherited[@]}" -gt 0 ] || die "cannot list the environment (env -0), so no job can be given a clean one"
  for k in "${inherited[@]}"; do
    k="${k%%=*}"
    if [ -z "${manifest_unsets[$k]:-}" ]; then
      if [ -n "${manifest_allows[$k]:-}" ] || job_env_name_allowed "$k"; then continue; fi
    fi
    envargs+=(-u "$k")
  done
  unset inherited
  envargs+=("${MIRROR_ENV[@]+"${MIRROR_ENV[@]}"}")
  while IFS= read -r kv; do [ -n "$kv" ] && envargs+=("$kv"); done < "$d/env"

  echo "==> $name"
  {
    echo "### ci-replica job: $name"
    echo "### root: $ROOT"
    echo "### started: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } > "$log"

  # The tree as this job found it. Every job runs against ONE working tree, in
  # sequence, so a job that writes into it silently changes what every later job
  # measures. GitHub Actions gives each job its own checkout and cannot see this
  # class of failure at all: `build:budget` once left a fetched catalogue behind
  # and the a11y sweep that ran next reported a WCAG violation on a page that
  # exists in no commit (MuscleBuddy#8294).
  tree_before=""
  tree_before_rc=0
  if [ "$TREE_GUARD" = 1 ]; then
    # Its exit status is kept, not discarded: a `git status` that fails leaves
    # an empty snapshot, and two empty snapshots compare equal, so the guard
    # would report a clean tree it never measured.
    tree_before=$(cd "$ROOT" && git status --porcelain -uall 2>"$d/tree-before.err"); tree_before_rc=$?
    # Written to a file, not just held in $tree_before: a dirty tree of any
    # real size (#415 — a job that leaves thousands of files behind) makes
    # the file the only sound way to hand this to python, since the env-var
    # form below is capped by MAX_ARG_STRLEN.
    printf '%s' "$tree_before" > "$d/tree-before"
  fi

  # Move `withoutFiles` aside for the duration of this job only.
  stash_n=0
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    src="$ROOT/$rel"
    [ -e "$src" ] || continue
    stash_n=$(( stash_n + 1 ))
    stashed="$PLAN/without-stash/$idx.$stash_n"
    mkdir -p "$(dirname "$stashed")"
    mv "$src" "$stashed" || die "cannot move $rel aside for job $name"
    printf '%s\t%s\n' "$src" "$stashed" >> "$WITHOUT_ACTIVE"
    echo "### withoutFiles: moved $rel aside for this job" >> "$log"
  done < "$d/without"

  started=$(date +%s)
  started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  rc=0
  failed_cmd=""
  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    echo "    \$ $cmd"
    {
      echo ""
      echo "### \$ $cmd"
    } >> "$log"
    # Bare invocation with a redirect, never a pipe: a pipe would report the
    # LAST stage's status and an OOM-killed command reads as a pass.
    # stdin is /dev/null: the loop reads the job's command list from stdin, so a
    # command that reads it would eat the remaining commands and the job would
    # end 0 as a PASS.
    ( cd "$ROOT" && command env "${envargs[@]}" bash -c "$cmd" 9>&- </dev/null ) >> "$log" 2>&1
    rc=$?
    echo "### exit: $rc" >> "$log"
    if [ "$rc" -ne 0 ]; then failed_cmd="$cmd"; break; fi
  done < "$d/cmds"
  elapsed=$(( $(date +%s) - started ))

  # Before the tree check below, so a moved-aside file never reads as the job
  # having deleted it.
  restore_without

  # Checked after a FAILING job too: the first red job would otherwise hide the
  # dirt it left for the next one, and a timed-out or half-finished command is
  # exactly when a tree gets left mid-write.
  if [ "$TREE_GUARD" = 1 ]; then
    tree_after=$(cd "$ROOT" && git status --porcelain -uall 2>"$d/tree-after.err"); tree_after_rc=$?
    if [ "$tree_before_rc" -ne 0 ] || [ "$tree_after_rc" -ne 0 ]; then
      {
        echo ""
        echo "### tree-guard: git status failed (before: exit $tree_before_rc, after: exit $tree_after_rc), so the tree was not measured"
        cat "$d/tree-before.err" "$d/tree-after.err" 2>/dev/null | sed 's/^/###   /'
      } >> "$log"
      printf '    ! tree-guard: git status failed around %s (before: exit %s, after: exit %s) — refusing to treat an unmeasured tree as clean\n' \
        "$name" "$tree_before_rc" "$tree_after_rc"
      if [ "$rc" -eq 0 ]; then rc=91; failed_cmd="tree-guard: git status failed around $name"; fi
    elif [ "$tree_after" != "$tree_before" ]; then
      # Both snapshots go to FILES under the job dir, not through the
      # environment (#415): a job that leaves thousands of files dirty (WSL's
      # `@lhci/cli` chrome profiles, ~6,500 lines of `git status --porcelain`)
      # makes a single env var over MAX_ARG_STRLEN (128 KiB), which fails
      # `exec` with exit 126 — silently, since the old code never checked the
      # comparison's own exit status, so the guard read a failed exec as "no
      # undeclared files" and passed a dirty tree clean.
      printf '%s' "$tree_after" > "$d/tree-after"
      undeclared="$(
        BEFORE_FILE="$d/tree-before" AFTER_FILE="$d/tree-after" DECL="$d/mutates" python3 - <<'TREEPY'
import os, fnmatch
with open(os.environ["BEFORE_FILE"]) as f:
    before = {l[3:] for l in f.read().splitlines() if len(l) > 3}
with open(os.environ["AFTER_FILE"]) as f:
    after = {l[3:] for l in f.read().splitlines() if len(l) > 3}
declared = [p.strip() for p in open(os.environ["DECL"]) if p.strip()]
changed = sorted(after - before)
for path in changed:
    if not any(fnmatch.fnmatch(path, d) for d in declared):
        print(path)
TREEPY
      )"
      compare_rc=$?
      if [ "$compare_rc" -ne 0 ]; then
        # A guard that cannot run is not a clean tree. Any non-zero exit from
        # the comparison itself — however it happened — fails the job rather
        # than falling through as "$undeclared" being empty.
        {
          echo ""
          echo "### tree-guard: the undeclared-file comparison failed (exit $compare_rc) instead of reporting a result"
        } >> "$log"
        printf '    ! tree-guard: comparison for %s failed (exit %s) — refusing to treat an unmeasured tree as clean\n' \
          "$name" "$compare_rc"
        echo "        Re-run with a smaller diff, or investigate the comparison directly:"
        echo "        BEFORE_FILE=$d/tree-before AFTER_FILE=$d/tree-after DECL=$d/mutates"
        if [ "$rc" -eq 0 ]; then rc=91; failed_cmd="tree-guard: comparison failed for $name"; fi
      elif [ -n "$undeclared" ]; then
        {
          echo ""
          echo "### tree-guard: this job changed files it did not declare:"
          echo "$undeclared" | sed 's/^/###   /'
        } >> "$log"
        printf '    ! tree-guard: %s changed undeclared files:\n' "$name"
        echo "$undeclared" | sed 's/^/        /'
        echo "        Every later job now measures a tree no commit describes."
        echo "        Restore them, or declare them in this job's \`mutatesTree\`."
        if [ "$rc" -eq 0 ]; then rc=91; failed_cmd="tree-guard: undeclared changes after $name"; fi
      fi
    fi
  fi

  unmeasured=0
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 91 ]; then
    for code in $(meta_get "$d" unmeasured_codes); do [ "$rc" = "$code" ] && unmeasured=1; done
  fi

  if [ "$unmeasured" = 1 ]; then
    printf 'NOT-RUN  %-22s unmeasured: exit %s on: %s (log: %s)\n' "$name" "$rc" "$failed_cmd" "$log"
    printf 'NOT-RUN\t%s\t%s\tunmeasured: exit %s on: %s (log: %s)\n' "$name" "$elapsed" "$rc" "$failed_cmd" "$log" >> "$RESULTS"
  elif [ "$rc" -eq 0 ]; then
    flag=""
    if [ "$budget" -gt 0 ] && [ "$elapsed" -gt "$budget" ]; then
      flag=" [over budget: ${elapsed}s > ${budget}s]"
    fi
    printf 'PASS     %-22s %ss%s\n' "$name" "$elapsed" "$flag"
    printf 'PASS\t%s\t%s\t%s\n' "$name" "$elapsed" "${flag# }" >> "$RESULTS"
  else
    any_fail=1
    printf 'FAIL     %-22s %ss  exit %s  %s\n' "$name" "$elapsed" "$rc" "$failed_cmd"
    printf 'FAIL\t%s\t%s\texit %s on: %s (log: %s)\n' "$name" "$elapsed" "$rc" "$failed_cmd" "$log" >> "$RESULTS"
  fi
  # When this job's result was measured. `fleet-merge.sh` orders several
  # verdicts' rows for one job by it, so a later FAIL overrides an earlier PASS.
  printf '%s\t%s\t%s\n' "$name" "$started_at" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$TIMES"
done < "$PLAN/order"

echo ""
echo "──────────────────────────────────────────────────────────────"
printf '%-9s %-24s %-8s %s\n' RESULT JOB SECONDS DETAIL
while IFS="	" read -r status name secs detail; do
  printf '%-9s %-24s %-8s %s\n' "$status" "$name" "$secs" "$detail"
done < "$RESULTS"
echo "──────────────────────────────────────────────────────────────"

# The verdict as an artifact, not prose (MuscleBuddy#8955). `fleet-merge.sh`
# refuses to lift branch protection unless the verdicts it is given are all for
# the exact head SHA, measured a clean tree, ran the BASE branch's manifest, and
# between them PASS every local job, with no job's latest result a FAIL. One full
# run covers every job by itself; `--job` runs on several machines can cover the
# set together. A hand-written `ALL GREEN` comment is a report of these files,
# never a substitute for them.
VERDICT="$LOG_DIR/verdict.json"
RESULTS="$RESULTS" PLAN="$PLAN" VERDICT="$VERDICT" RUN_SHA="$RUN_SHA" \
RUN_TREE_CLEAN="$RUN_TREE_CLEAN" MANIFEST="$MANIFEST" BASE="${BASE:-}" \
DATA_PLANE="$DATA_PLANE" FULL="$([ ${#SELECTED[@]} -eq 0 ] && echo 1 || echo 0)" \
SELECTED_JOBS="$(printf '%s\n' "${SELECTED[@]+"${SELECTED[@]}"}")" TIMES="$TIMES" \
MACHINE="${CI_REPLICA_MACHINE_ID:-}" ANY_FAIL="$any_fail" python3 - <<'VERDICTPY' || die "could not write $VERDICT"
import hashlib, json, os, datetime, socket
meta = {}
for line in open(os.path.join(os.environ["PLAN"], "order")):
    line = line.rstrip("\n")
    if not line:
        continue
    idx, name = line.split("\t", 1)
    kv = dict(l.rstrip("\n").split("=", 1) for l in open(os.path.join(os.environ["PLAN"], "jobs", idx, "meta")) if "=" in l)
    meta[name] = kv
times = {}
for line in open(os.environ["TIMES"]):
    parts = line.rstrip("\n").split("\t")
    if len(parts) == 3:
        times[parts[0]] = (parts[1], parts[2])
full = os.environ["FULL"] == "1"
selected = [n for n in os.environ["SELECTED_JOBS"].splitlines() if n]
jobs = []
for line in open(os.environ["RESULTS"]):
    parts = line.rstrip("\n").split("\t")
    if len(parts) < 3:
        continue
    status, name, secs = parts[0], parts[1], parts[2]
    detail = parts[3] if len(parts) > 3 else ""
    m = meta.get(name, {})
    jobs.append({
        "name": name,
        "result": status,
        "seconds": int(secs) if secs.isdigit() else 0,
        "detail": detail,
        "local": m.get("local") == "1",
        "needsDataPlane": m.get("needs_data_plane") == "1",
        "selected": full or name in selected,
        "startedAt": times.get(name, (None, None))[0],
        "finishedAt": times.get(name, (None, None))[1],
    })
with open(os.environ["MANIFEST"], "rb") as fh:
    manifest_sha = hashlib.sha256(fh.read()).hexdigest()
verdict = {
    "schema": 2,
    "sha": os.environ["RUN_SHA"],
    "machine": os.environ["MACHINE"] or socket.gethostname(),
    "treeClean": os.environ["RUN_TREE_CLEAN"] == "1",
    "full": full,
    "selectedJobs": None if full else selected,
    "dataPlane": os.environ["DATA_PLANE"] == "1",
    "base": os.environ["BASE"] or None,
    "manifestSha256": manifest_sha,
    "finishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "jobs": jobs,
    "exit": 1 if os.environ["ANY_FAIL"] == "1" else 0,
}
with open(os.environ["VERDICT"], "w") as fh:
    json.dump(verdict, fh, indent=2)
    fh.write("\n")
VERDICTPY

pass=$(grep -c '^PASS'    "$RESULTS" || true)
failn=$(grep -c '^FAIL'   "$RESULTS" || true)
notrun=$(grep -c '^NOT-RUN' "$RESULTS" || true)
echo "$pass passed, $failn failed, $notrun not run.  Logs: $LOG_DIR"
echo "verdict: $VERDICT  sha256=$(sha256sum "$VERDICT" | cut -d' ' -f1)"
if [ "$notrun" -gt 0 ]; then
  echo ""
  echo "NOT-RUN is not PASS. $notrun job(s) above were not measured here — carry them"
  echo "into the run report on the coordination issue rather than implying coverage."
fi
if [ "$failn" -gt 0 ]; then
  echo ""
  echo "Re-run one job alone with --job <name>. A job over budget only in-suite is"
  echo "contention from sibling agents; over budget when run alone is structural."
fi
exit "$any_fail"
