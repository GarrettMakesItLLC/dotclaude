#!/usr/bin/env bash
# dotclaude worktree-bootstrap — PostToolUse and PostToolUseFailure hook
# (matcher: Bash).
#
# The COMPLEMENT to worktree-guard.sh: the guard FORCES agents into an isolated
# `.worktrees/` checkout, but a fresh worktree has no `.env.local`, no generated
# Prisma client, etc. — so the agent's very first typecheck/lint/test fails on a
# missing environment instead of on real code. This hook primes it.
#
# Fires after every Bash call, cheaply no-ops unless the command was a
# `git worktree add`, and on a match primes EVERY worktree the command adds (one
# Bash call can add several) DETACHED (#408) —
# this is a PostToolUse hook with its own time budget, and priming can queue for
# minutes behind a check lock on a busy box, so it never runs inline.
#
# Which script primes it:
#   - a repo with a `.claude/repo.json` manifest (docs/repo-manifest.md) ->
#     dotclaude's shared `bin/setup-worktree.sh`, driven by that manifest;
#   - otherwise the repo's own `bin/setup-worktree.sh`, if it has one;
#   - neither -> no-op, so this hook is inert in a repo that hasn't opted in.
#
# The hook's message reaches the agent as `additionalContext` JSON on stdout: a
# PostToolUse hook's stderr is not surfaced on exit 0.
#
# A failed Bash call fires PostToolUseFailure instead, and the add may have
# succeeded before a later command failed, so both events are registered. On a
# failure only a linked worktree with no bootstrap marker and no node_modules is
# primed: the failure may be the add itself, over someone else's tree.
#
# One bootstrap per worktree: a lock in the tree's git-dir is held for as long as
# the detached run lives, and a second trigger meanwhile does nothing.
#
# Fail-open by design: no python3, unparseable input, no match, or any error
# exits 0 and stays silent. A bootstrap hook that blocks a shell is far worse
# than one that occasionally misses — `bin/setup-worktree.sh` is always runnable
# by hand as the fallback.
set -uo pipefail

input="$(cat)"
# Prefilter (#576): exit before any python start when the raw payload cannot
# hold what this hook acts on. A superset test, never a verdict: a payload with a
# \u escape bypasses it, and DOTCLAUDE_NO_PREFILTER=1 turns it off (hooks/prefilter.test.sh).
if [ -z "${DOTCLAUDE_NO_PREFILTER:-}" ]; then
  case "$input" in *worktree*add*|*'\u'*) ;; *) exit 0 ;; esac
fi

# Need python3 to parse the payload; without it, fail open.
command -v python3 >/dev/null 2>&1 || exit 0

# Pull the command string and the shell's cwd out of the PostToolUse payload.
command_str="$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("tool_input", {}).get("command", ""))
except Exception:
    print("")
' 2>/dev/null)" || exit 0
payload_cwd="$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("cwd", "") or "")
except Exception:
    print("")
' 2>/dev/null)" || payload_cwd=""

event="$(printf '%s' "$input" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("hook_event_name", "") or "")
except Exception:
    print("")
' 2>/dev/null)" || event=""
[ "$event" = PostToolUseFailure ] || event=PostToolUse

# Only care about `git worktree add`. Anything else: silent no-op.
#
# Matched on the two words in sequence rather than the literal string
# "git worktree add", because a global flag sits between them in the form that
# creates a worktree in ANOTHER repo — `git -C <dir> worktree add …` — which is
# exactly the case #312 is about, and which the substring test never fired on.
case "$command_str" in
  *worktree*add*) ;;
  *) exit 0 ;;
esac

# Extract the target path: the first non-flag token after `add`. Handles both
# `git worktree add <path> -b <branch>` and `git worktree add -b <branch> <path>`.
targets="$(printf '%s' "$command_str" | python3 -c '
import shlex, sys
try:
    toks = shlex.split(sys.stdin.read())
except Exception:
    sys.exit(0)
# Global options that take a separate value: `git -C <dir> worktree add`.
VALUED = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path"}


def git_invocation(i):
    """True when toks[i] (`worktree`) is the git subcommand: walking back over
    global options and their values reaches a `git` word."""
    j = i - 1
    while j >= 0:
        t = toks[j]
        if t.rsplit("/", 1)[-1] == "git":
            return True
        if t.startswith("-") or (j > 0 and toks[j - 1] in VALUED):
            j -= 1
            continue
        return False
    return False


# `git … worktree add` as a real invocation, so the loose shell prefilter above
# cannot be satisfied by the words appearing anywhere — a commit message,
# `git worktree list && mkdir add`, or a `git add` run inside a `.worktrees/`
# path (#530). With no such invocation there is nothing to prime and nothing to
# sweep for.
pairs = [
    i for i in range(len(toks) - 1)
    if toks[i] == "worktree" and toks[i + 1] == "add" and git_invocation(i)
]
if not pairs:
    print("__NO_WORKTREE_ADD__")
    sys.exit(0)
flags_with_arg = {"-b", "-B", "--reason", "--lock"}
# One line per `git worktree add` in the command: a single Bash call can create
# several, and each is primed.
for pair in pairs:
    rest = toks[pair + 2:]
    skip_next = False
    found = ""
    for t in rest:
        if skip_next:
            skip_next = False
            continue
        if t in flags_with_arg:
            skip_next = True
            continue
        if t.startswith("-"):
            continue
        found = t
        break
    # The directory a relative target is relative to, when the command names one:
    # `git -C <dir> worktree add <rel>`, or the nearest `cd <dir>` before it in the
    # same command. Without it the target resolves against the session cwd, which
    # may be another repo entirely.
    base = ""
    g = pair - 1
    while g >= 0 and toks[g].rsplit("/", 1)[-1] != "git":
        g -= 1
    for k in range(g + 1, pair):
        if toks[k - 1] == "-C":
            base = toks[k]
    if not base:
        for k in range(g):
            if toks[k] == "cd" and (k == 0 or toks[k - 1] in ("&&", ";", "||")) and k + 1 < g:
                base = toks[k + 1]
    print(found + "\t" + base)
' 2>/dev/null)" || exit 0
[ "$targets" != "__NO_WORKTREE_ADD__" ] || exit 0

project_dir="${CLAUDE_PROJECT_DIR:-$PWD}"
# The SHELL's cwd from the payload, not the project dir: an agent inside
# `.worktrees/a` that creates `.worktrees/b` would otherwise resolve to
# `.worktrees/a/.worktrees/b`, find nothing, and give up.
payload_base_cwd="${payload_cwd:-$project_dir}"

messages=""
swept=""

# Prime ONE worktree: choose the script that belongs to the repo that owns it,
# launch it DETACHED, and append a note to $messages. Returns 1, silently, when
# the tree cannot be primed, 2 when the repo is not opted in (no script).
prime_one() {
  local target="$1" owner_repo self_dir shared_script script wt_git_dir log rc_file
  [ -d "$target" ] || return 1

  # The script belongs to the repo the WORKTREE was created in, which is not
  # necessarily the session's project (#312): ask git which repo owns it.
  # `--git-common-dir` resolves to the MAIN checkout's `.git`, whose parent is
  # the repo whose `bin/` holds the script. Falls back to the project dir when
  # git cannot answer.
  owner_repo="$(git -C "$target" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
  if [ -n "$owner_repo" ]; then
    owner_repo="$(dirname "$owner_repo")"
  else
    owner_repo="$project_dir"
  fi
  [ -d "$owner_repo" ] || return 1

  # A manifest opts the repo into dotclaude's shared script. The worktree's own
  # copy is read first — it is tracked, so it is the branch's — then the main
  # checkout's.
  self_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
  shared_script="$self_dir/../bin/setup-worktree.sh"
  if { [ -f "$target/.claude/repo.json" ] || [ -f "$owner_repo/.claude/repo.json" ]; } && [ -x "$shared_script" ]; then
    script="$(cd "$(dirname "$shared_script")" && pwd)/setup-worktree.sh"
  else
    script="$owner_repo/bin/setup-worktree.sh"
    # With no manifest, the repo's own script is dotclaude's SHARED one when the
    # repo is dotclaude itself, and that script refuses a repo with no manifest
    # (rc 1), so the tree could never read "done" (#533). Not opted in.
    if [ -x "$script" ] && [ -x "$shared_script" ] \
       && [ "$(readlink -f "$script")" = "$(readlink -f "$shared_script")" ]; then
      return 2
    fi
  fi
  [ -x "$script" ] || return 2   # not opted in: inert, not a failure

  # Run it DETACHED (#408): priming can queue for minutes behind
  # `bin/with-check-lock.sh`, longer than this hook's own time budget, and a
  # kill partway leaves a half-primed tree. The log and rc marker live in the
  # WORKTREE's own git-dir (`--git-dir`, the per-worktree admin dir) so
  # concurrent primings never collide. The repo's pre-push
  # `setup-worktree --check` catches an incomplete result.
  wt_git_dir="$(git -C "$target" rev-parse --path-format=absolute --git-dir 2>/dev/null)"
  [ -n "$wt_git_dir" ] || wt_git_dir="$target"
  log="$wt_git_dir/worktree-bootstrap.log"
  rc_file="$wt_git_dir/worktree-bootstrap.rc"
  if [ "$event" = PostToolUseFailure ]; then
    [ "$wt_git_dir" != "$(git -C "$target" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ] || return 0
    if [ -e "$rc_file" ] || [ -d "$target/node_modules" ]; then return 0; fi
  fi
  # The detached shell inherits fd 8 and so holds the lock until it exits; the
  # script itself gets it closed, so nothing it spawns can extend the hold.
  if command -v flock >/dev/null 2>&1; then
    exec 8>"$wt_git_dir/worktree-bootstrap.lock"
    flock -n 8 || { exec 8>&-; return 0; }
  fi
  rm -f "$rc_file" 2>/dev/null || true

  # Every path is its own argv entry, so a space or quote can't break the
  # redirection.
  (
    nohup sh -c '"$1" "$2" > "$3" 2>&1 8>&-; echo $? > "$4"' _ \
      "$script" "$target" "$log" "$rc_file" >/dev/null 2>&1 &
  )
  exec 8>&-

  messages="${messages}dotclaude worktree-bootstrap: priming $target in the background with $script.
Log: $log
Done when: $rc_file exists and reads 0. Until then, do not trust a typecheck, lint or test result from that worktree. A 3 means it needs its own npm ci; the log ends with the command.
"
  return 0
}

# Prime the worktree ONE `git worktree add` created (or, when its target is a shell
# expansion, sweep for unprimed linked worktrees).
handle_one() {
  local target="$1" target_base="$2" base_cwd resolved unprimed wt_path first line wt_gd
  base_cwd="$payload_base_cwd"
  # `git -C <dir>` / a leading `cd <dir>` moves the base, when <dir> is literal.
  case "$target_base" in
    "" | *'$'* | *'`'*) ;;
    "~"*) [ -d "$HOME${target_base#\~}" ] && base_cwd="$HOME${target_base#\~}" ;;
    /*) [ -d "$target_base" ] && base_cwd="$target_base" ;;
    *) [ -d "$base_cwd/$target_base" ] && base_cwd="$base_cwd/$target_base" ;;
  esac

  resolved=""
  if [ -n "$target" ]; then
    case "$target" in
      /*) resolved="$target" ;;
      *) resolved="$base_cwd/$target" ;;
    esac
  fi

  # The target is parsed from the LITERAL command string, so a shell variable
  # (`for d in …; do git worktree add .worktrees/$d …; done`) never resolves and
  # the tree it created would go unprimed with no message (#497). When the
  # target ITSELF (or the directory it is relative to) is a shell expansion,
  # sweep the repo's linked worktrees instead: prime every one with neither a rc
  # marker nor `node_modules`, and name any that cannot be primed. A `$`
  # elsewhere in the command is not a reason to sweep (#530): the sweep starts an
  # install in every unprimed tree, and those belong to other agents.
  if [ -n "$resolved" ] && [ -d "$resolved" ] && case "$target" in *'$'*|*'`'*) false ;; *) true ;; esac; then
    prime_one "$resolved" || true
  else
    case "$target$target_base" in
      *'$'*|*'`'*) ;;
      *) return 0 ;;   # a literal target that simply is not there: nothing to do
    esac
    # One sweep per command: the first already started every unprimed tree.
    [ -z "$swept" ] || return 0
    swept=1
    unprimed=""
    wt_path=""
    first=1
    while IFS= read -r line; do
      case "$line" in
        "worktree "*) wt_path="${line#worktree }" ;;
        "")
          if [ -n "$wt_path" ]; then
            if [ "$first" = 1 ]; then
              first=0   # the main checkout is not a linked worktree
            else
              wt_gd="$(git -C "$wt_path" rev-parse --path-format=absolute --git-dir 2>/dev/null)"
              if [ -d "$wt_path" ] && [ -n "$wt_gd" ] \
                 && [ ! -e "$wt_gd/worktree-bootstrap.rc" ] && [ ! -d "$wt_path/node_modules" ]; then
                prime_one "$wt_path"
                [ $? = 1 ] && unprimed="${unprimed}  $wt_path
"
              fi
            fi
          fi
          wt_path=""
          ;;
      esac
    done < <(git -C "$base_cwd" worktree list --porcelain 2>/dev/null; echo)
    if [ -n "$unprimed" ]; then
      messages="${messages}dotclaude worktree-bootstrap: the worktree target in this command could not be resolved (shell variable?) and these linked worktrees have no bootstrap marker and no node_modules, and could not be primed. Run setup-worktree.sh by hand:
${unprimed}"
    fi
  fi
}

while IFS="	" read -r wt_target wt_base; do
  handle_one "$wt_target" "$wt_base"
done <<<"$targets"

[ -n "$messages" ] || exit 0

python3 -c '
import json, sys
print(json.dumps({"hookSpecificOutput": {"hookEventName": sys.argv[2], "additionalContext": sys.argv[1]}}))
' "$messages" "$event" 2>/dev/null || true
exit 0
