#!/usr/bin/env bash
# Self-test for xtrace-guard.sh: a traced shell is refused unless BASH_ENV is
# removed for it, and an ordinary -x on anything else is not. Commands are only
# fed to the hook as JSON; none of them runs.
#   bash hooks/xtrace-guard.test.sh
set -uo pipefail
unset BASH_ENV

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/xtrace-guard.sh"
fail=0

# check <expected rc> <command> [safe form the block message must name]
check() {
  local want="$1" cmd="$2" form="${3:-env -u BASH_ENV bash -x}" json rc err
  json="$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$cmd")"
  err="$(printf '%s' "$json" | "$GUARD" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" != "$want" ]; then
    echo "FAIL: want $want got $rc for: $cmd"; fail=1
  elif [ "$want" = 2 ]; then
    case "$err" in
      *"$form"*) ;;
      *) echo "FAIL: block message does not name the safe form for: $cmd"; fail=1 ;;
    esac
  fi
}
block() { check 2 "$1"; }
allow() { check 0 "$1"; }
block_startup() { check 2 "$1" 'without -l/-i'; }

# --- shell flags ------------------------------------------------------------
block 'bash -x script.sh'
block 'sh -x script.sh'
block 'dash -x script.sh'
block '/bin/bash -ex script.sh'
block 'bash -e -x script.sh'
block 'bash -euxo pipefail -c true'
block 'bash -o xtrace script.sh'
block 'bash -eo xtrace script.sh'
block 'bash -o pipefail -x script.sh'
block 'bash --norc -x script.sh'
block 'bash --rcfile rc -x script.sh'
block 'bash -v script.sh'
block 'bash -o verbose script.sh'
block 'bash --verbose script.sh'
block 'bash -xc "echo hi"'
block '"bash" -x script.sh'
block 'ba"sh" -x script.sh'
block 'bash "-x" script.sh'
block '$SHELL -x script.sh'
block '"$BASH" -x script.sh'
block 'bash 2>&1 -x script.sh'
block 'bash -x script.sh 2>/dev/null'
block $'bash \\\n  -x script.sh'

# --- SHELLOPTS --------------------------------------------------------------
block 'SHELLOPTS=xtrace bash script.sh'
block 'SHELLOPTS=errexit:xtrace ./script.sh'
block 'env SHELLOPTS=xtrace bash script.sh'
block 'export SHELLOPTS=verbose'
block 'SHELLOPTS=xtrace'

# --- command positions ------------------------------------------------------
block 'cd /tmp && bash -x script.sh'
block 'true; bash -x script.sh'
block 'curl -s u | bash -x'
block $'echo a\nbash -x script.sh'
block '( bash -x script.sh )'
block 'if bash -x script.sh; then echo ok; fi'
block 'for f in a b; do bash -x "$f"; done'
block 'FOO=1 bash -x script.sh'
block 'env FOO=1 bash -x script.sh'
block 'env -u OTHER bash -x script.sh'
block 'timeout 5 bash -x script.sh'
block 'timeout -s KILL 5 bash -x script.sh'
block 'sudo -u someone bash -x script.sh'
block 'nohup nice -n 5 bash -x script.sh'
block 'time bash -x script.sh'
block 'ls | xargs -n 1 bash -x'
block 'find . -name "*.sh" -exec bash -x {} \;'
# shellcheck disable=SC2088  # the tilde is part of the command under test
block '~/.claude/bin/with-check-lock.sh bash -x script.sh'
block 'bash -c "bash -x script.sh"'
block "eval 'bash -x script.sh'"
block "env -S 'bash -x' script.sh"
block 'echo $(bash -x script.sh)'
block 'echo "$(bash -x script.sh 2>&1)"'
block 'out=`bash -x script.sh`'
block 'echo "$( (cd /tmp); bash -x script.sh )"'
block 'echo "$((1+2))"; bash -x script.sh'
block "echo \$'it\\'s'; bash -x script.sh"
block 'diff <(bash -x a.sh) b'
block $'bash <<\'EOF\'\nbash -x script.sh\nEOF'
block 'bash <<< "bash -x script.sh"'
block $'bash -x <<\'EOF\'\ntrue\nEOF'

# --- BASH_ENV removed: allowed ----------------------------------------------
allow 'env -u BASH_ENV bash -x script.sh'
allow 'env -u BASH_ENV sh -x script.sh'
allow 'env -uBASH_ENV bash -x script.sh'
allow 'env --unset=BASH_ENV bash -x script.sh'
allow 'env --unset BASH_ENV bash -o xtrace script.sh'
allow 'env -i bash -x script.sh'
allow 'BASH_ENV= bash -x script.sh'
allow 'env BASH_ENV= bash -x script.sh'
allow 'env -u BASH_ENV SHELLOPTS=xtrace bash script.sh'
allow 'env -u BASH_ENV timeout 5 bash -x script.sh'
allow 'timeout 5 env -u BASH_ENV bash -x script.sh'
allow 'env -u BASH_ENV bash -c "bash -x script.sh"'
allow 'unset BASH_ENV; bash -x script.sh'
allow 'cd /tmp && unset BASH_ENV && bash -x script.sh'
allow 'echo "$(env -u BASH_ENV bash -x script.sh 2>&1)"'

# --- the removal covers only what it applies to ------------------------------
block 'env -u BASH_ENV true; bash -x script.sh'
block 'env -u BASH_ENV bash a.sh && bash -x b.sh'
block '(unset BASH_ENV); bash -x script.sh'
block 'BASH_ENV=/some/file bash -x script.sh'
block 'env -u BASH_ENV BASH_ENV=/some/file bash -x script.sh'
block 'env -u BASH_ENV echo "$(bash -x script.sh)"'

# --- login and interactive shells --------------------------------------------
block_startup 'bash -lx script.sh'
block_startup 'bash -ix script.sh'
block_startup 'bash -lv script.sh'
block_startup 'bash -x -l script.sh'
block_startup 'bash --login -x script.sh'
block_startup 'bash --login -o xtrace script.sh'
block_startup 'bash -i -o verbose'
block_startup 'env -u BASH_ENV bash -lx script.sh'
block_startup 'env -u BASH_ENV bash -ix script.sh'
block_startup 'env -u BASH_ENV bash -lv script.sh'
block_startup 'env -u BASH_ENV bash --login -x script.sh'
block_startup 'env -i bash -lx script.sh'
block_startup 'BASH_ENV= bash -ixc true'
block_startup 'unset BASH_ENV; bash -lx script.sh'
block_startup 'env -u BASH_ENV sh -lx script.sh'
block_startup 'env -u BASH_ENV sh --noprofile --norc -lx script.sh'
block_startup 'env -u BASH_ENV bash --norc -lx script.sh'
block_startup 'env -u BASH_ENV bash --noprofile -ix script.sh'
block_startup 'env -u BASH_ENV bash --noprofile --norc --posix -ix'
block_startup 'env -u BASH_ENV bash --noprofile --norc -o posix -ix'
block_startup 'env -u BASH_ENV SHELLOPTS=xtrace bash -l script.sh'
block_startup 'unset BASH_ENV; export SHELLOPTS=xtrace; bash -l script.sh'
block_startup 'exec -l bash -x script.sh'
block_startup 'env -u BASH_ENV timeout 5 bash -lx script.sh'
# a startup file may set BASH_ENV again for the shells inside
block 'env -u BASH_ENV bash -lc "bash -x script.sh"'

block_startup 'env -u BASH_ENV bash --noprofile --norc -lx script.sh'
block_startup 'env -u BASH_ENV bash --noprofile --norc -lv script.sh'
block_startup 'env -u BASH_ENV bash --noprofile --norc -ix script.sh'
block_startup 'env -u BASH_ENV bash --noprofile --norc --login -o xtrace script.sh'
block_startup 'bash --noprofile --norc -lx script.sh'
block 'env -u BASH_ENV bash --noprofile --norc -lc "bash -x script.sh"'
allow 'env -u BASH_ENV bash --noprofile --norc -x script.sh'
allow 'bash -l script.sh'
allow 'bash -lc "make test"'
allow 'bash -ic "echo hi"'
allow 'bash -lc "set -x; make"'
allow 'bash --login script.sh -x'
allow 'env -u BASH_ENV bash -x script.sh -l'
allow 'exec -l bash script.sh'

# --- ordinary commands -------------------------------------------------------
allow 'git clean -x'
allow 'git clean -fdxn'
allow 'chmod -x file'
allow 'chmod +x script.sh && ./script.sh'
allow 'tar -xzf a.tgz'
allow 'grep -x foo file'
allow 'grep -rn "bash -x" docs'
allow 'echo bash -x'
allow 'echo "try: bash -x script.sh"'
allow "git commit -m 'fix: stop running bash -x in CI'"
allow 'git commit -m "docs: bash -o xtrace; SHELLOPTS=xtrace"'
allow $'git commit -m "$(cat <<\'EOF\'\nfix: a guard\n\nbash -x script.sh is refused (it\'s traced).\nEOF\n)"'
allow $'cat > notes.md <<\'EOF\'\nbash -x script.sh\nEOF'
allow 'ls # bash -x script.sh'
allow 'bash script.sh -x'
allow 'bash script.sh -v'
allow 'bash -- script.sh -x'
allow 'bash -c "grep -x foo file"'
allow 'bash -c "echo hi" -x'
allow 'bash -e -o pipefail script.sh'
allow 'bash +x script.sh'
allow 'bash +o xtrace script.sh'
allow 'bash -n script.sh'
allow 'bash --version'
allow 'command -v bash'
allow 'set -x; make'
allow 'ssh host "bash -x script.sh"'
allow 'grep SHELLOPTS=xtrace file'

# --- not this hook's call ----------------------------------------------------
out="$(printf '{"tool_name":"Read","tool_input":{"file_path":"/x"}}' | "$GUARD" 2>&1)" || { echo "FAIL: Read payload: $out"; fail=1; }
printf 'not json' | "$GUARD" >/dev/null 2>&1 || { echo "FAIL: garbage input did not fail open"; fail=1; }
allow 'echo "unterminated'

[ "$fail" = 0 ] && echo "xtrace-guard: all cases passed"
exit "$fail"
