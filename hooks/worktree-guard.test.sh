#!/usr/bin/env bash
# Self-test for worktree-guard.sh. Builds throwaway git repos, feeds a
# PreToolUse payload through the hook, and asserts the exit code
# (2 = blocked, 0 = allowed). Run locally or in CI:
#   bash hooks/worktree-guard.test.sh
set -uo pipefail
unset BASH_ENV # it would override the variables set below

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/worktree-guard.sh"
fail=0

# Failures go to a FILE, not a variable — five `( … )` subshells below set
# `fail=1` where it is discarded on exit, and the `) || fail=1` after each one
# only fires when the subshell's LAST command failed. Same defect as
# git-guard.test.sh carried (#383): a failing case printed FAIL and the suite
# still exited 0 saying "all cases passed".
FAIL_MARKER="$(mktemp)"
trap 'rm -f "$FAIL_MARKER"' EXIT

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# want, tool_name, path-key, path, [WORKTREE_GUARD_OFF value]
check() {
  local want="$1" tool="$2" key="$3" path="$4" off="${5:-}" got
  WORKTREE_GUARD_OFF="$off" python3 -c '
import json,sys
print(json.dumps({"tool_name":sys.argv[1],"tool_input":{sys.argv[2]:sys.argv[3]}}))
' "$tool" "$key" "$path" | WORKTREE_GUARD_OFF="$off" "$GUARD" >/dev/null 2>&1
  got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL: want $want, got $got for $tool $key=$path off='$off'"
    fail=1
    echo x >> "$FAIL_MARKER"
  fi
}

# --- the guard must fail CLOSED when its own extractor is broken (#319).
# A misplaced import once switched the whole guard off: empty output was
# indistinguishable from "this command writes nothing", so every BLOCK case
# silently passed as allowed. Proven by breaking a copy on purpose.
BROKEN="$TMP/guard-broken.sh"
sed 's/^import json, os, re, shlex, sys$/&\nraise RuntimeError("deliberate breakage")/' \
  "$GUARD" > "$BROKEN"
chmod +x "$BROKEN"
broken_got=$(python3 -c '
import json,sys
print(json.dumps({"tool_name":"Bash","tool_input":{"command":"echo hello > /dev/null; echo node_modules"}}))
' | "$BROKEN" >/dev/null 2>&1; echo $?)
if [ "$broken_got" != "2" ]; then
  echo "FAIL: want 2, got $broken_got for a BROKEN extractor (must fail closed, #319)"
  fail=1
  echo x >> "$FAIL_MARKER"
fi
# And the same input through the real guard is allowed, so the case above is
# measuring the breakage rather than the command.
healthy_got=$(python3 -c '
import json,sys
print(json.dumps({"tool_name":"Bash","tool_input":{"command":"echo hello"}}))
' | "$GUARD" >/dev/null 2>&1; echo $?)
if [ "$healthy_got" != "0" ]; then
  echo "FAIL: want 0, got $healthy_got for 'echo hello' through a healthy guard"
  fail=1
  echo x >> "$FAIL_MARKER"
fi

# --- convention repo: .worktrees/ gitignored, one commit, one linked worktree
CONV="$TMP/conv"
mkdir -p "$CONV"
git -C "$CONV" init -q
printf '.worktrees/\n' > "$CONV/.gitignore"
git -C "$CONV" add .gitignore
git -C "$CONV" commit -qm init
git -C "$CONV" worktree add -q "$CONV/.worktrees/wt" -b feat 2>/dev/null
mkdir -p "$CONV/src"

# --- non-convention repo: no .worktrees/ ignore
PLAIN="$TMP/plain"
mkdir -p "$PLAIN/src"
git -C "$PLAIN" init -q
git -C "$PLAIN" commit -qm init --allow-empty

# Should BLOCK (main tree of a convention repo)
check 2 Edit         file_path     "$CONV/src/existing.ts"
check 2 Write        file_path     "$CONV/src/brand-new.ts"      # file need not exist yet
# task-observer appends to skill-observations/log.md (and its .bak) in-session, so
# that directory is not a worktree-collision surface (#591).
check 0 Write        file_path     "$CONV/skill-observations/log.md"
check 0 Write        file_path     "$CONV/skill-observations/log.md.bak"
check 2 Write        file_path     "$CONV/skill-observations-not/log.md"
check 0 Bash         command       "cp $CONV/skill-observations/log.md $CONV/skill-observations/log.md.bak"
check 2 NotebookEdit notebook_path "$CONV/src/nb.ipynb"

# Should BLOCK — quoting/path-resolution edge cases in the main tree.
mkdir -p "$CONV/dir with space"
check 2 Edit file_path "$CONV/dir with space/x.ts"    # space in path must not break quoting
check 2 Write file_path "$CONV/a/b/c/deep.ts"         # many missing ancestor dirs -> climb to root

# Should BLOCK — convention detected via a GLOBAL gitignore, not the repo's own.
GLOBALIGN="$TMP/globalignore"
printf '.worktrees/\n' > "$GLOBALIGN"
GCONV="$TMP/gconv"
mkdir -p "$GCONV/src"
git -C "$GCONV" init -q
git -C "$GCONV" config core.excludesFile "$GLOBALIGN"   # .worktrees/ ignored globally, not in-repo
git -C "$GCONV" commit -qm init --allow-empty
check 2 Edit file_path "$GCONV/src/app.ts"

# Should ALLOW
check 0 Edit  file_path "$CONV/.worktrees/wt/x.ts"   # inside a linked worktree
check 0 Edit  file_path "$CONV/src/existing.ts" 1     # escape hatch set
# The blanket opt-out is the owner's, set in the session's environment: an
# inline prefix is not read, the block advice says so rather than advertising a
# prefix that cannot work, and an honoured opt-out is never silent (#514, #517).
check 2 Bash command "WORKTREE_GUARD_OFF=1 sed -i 's/a/b/' $CONV/src/existing.ts"
wg_stderr() {  # wg_stderr <off> <tool> <key> <path>
  python3 -c 'import json,sys; print(json.dumps({"tool_name":sys.argv[1],"tool_input":{sys.argv[2]:sys.argv[3]}}))' "$2" "$3" "$4" \
    | WORKTREE_GUARD_OFF="$1" "$GUARD" >/dev/null 2>"$TMP/wg.err"; cat "$TMP/wg.err"
}
msg="$(wg_stderr '' Edit file_path "$CONV/src/existing.ts")"
case "$msg" in *"Re-run with WORKTREE_GUARD_OFF=1 set"*) echo "FAIL: block advice still says to re-run with the var set"; echo x >> "$FAIL_MARKER" ;; esac
case "$msg" in *"inline prefix is not read"*) ;; *) echo "FAIL: block advice does not say how the opt-out is really set: $msg"; echo x >> "$FAIL_MARKER" ;; esac
msg="$(wg_stderr 1 Edit file_path "$CONV/src/existing.ts")"
case "$msg" in *"worktree-guard: OFF"*) ;; *) echo "FAIL: an honoured WORKTREE_GUARD_OFF is silent"; echo x >> "$FAIL_MARKER" ;; esac
check 0 Edit  file_path "$PLAIN/src/app.ts"           # repo doesn't use the convention
check 0 Write file_path "$TMP/loose.txt"              # not in any git repo
check 0 Edit  file_path "$HERE/../CLAUDE.md"          # the dotclaude config repo itself

# Should ALLOW — a linked worktree placed OUTSIDE the repo's .worktrees/ dir.
# The header claims detection is structural (git-dir != git-common-dir), not
# path-name based; this proves it.
git -C "$CONV" worktree add -q "$TMP/external-wt" -b feat-ext 2>/dev/null
check 0 Edit file_path "$TMP/external-wt/x.ts"

# --- Bash coverage (#92): the same guard, driven by scanning `command` for
# write patterns instead of a single file_path.

# Should BLOCK — the exact workaround #92 was filed for: a python3 heredoc
# using open(path, "w") instead of Edit/Write.
check 2 Bash command "python3 - <<'PYEOF'
open('$CONV/src/via-python.ts', 'w').write('x')
PYEOF"

# Should BLOCK — same, with a leading cd resolving a RELATIVE open() target
# against the segment's own directory, not the hook's cwd (#7995).
check 2 Bash command "cd $CONV/src && python3 <<'PYEOF'
open('via-relative.ts', 'w').write('x')
PYEOF"

# Should ALLOW — a command that merely QUOTES the open(path,"w") pattern
# without ever invoking python writes nothing (#7995). The scan used to match
# `open(...)` text anywhere in the command, including inside an echo/printf
# argument.
check 0 Bash command "echo 'open(\"$CONV/src/x.py\", \"w\")'"
check 0 Bash command "printf '%s\n' 'import os' 'open(\"$CONV/src/x.py\", \"w\")' > /tmp/notes.txt"

# Should BLOCK — plain shell redirection into the main tree.
check 2 Bash command "echo hi > $CONV/src/redirected.ts"
check 2 Bash command "printf x >> $CONV/src/appended.ts"

# Should BLOCK — sed -i and cp/mv/tee destinations.
check 2 Bash command "sed -i 's/a/b/' $CONV/src/existing.ts"
check 2 Bash command "sed -i -e 's/a/b/' $CONV/src/existing.ts"
check 2 Bash command "sed -i.bak 's/a/b/' $CONV/src/existing.ts"
# Several files after one script: every one of them is a real target.
check 2 Bash command "sed -i 's/a/b/' /tmp/ok.ts $CONV/src/existing.ts"
check 2 Bash command "cp /tmp/whatever.ts $CONV/src/copied.ts"
check 2 Bash command "mv /tmp/whatever.ts $CONV/src/moved.ts"
check 2 Bash command "some-generator | tee $CONV/src/teed.ts"
# A redirection is not the destination (#692), and does not hide it.
(
  cd "$CONV" || exit 1
  check 0 Bash command "mv /tmp/a.ts /tmp/b.ts 2>/dev/null"
  check 0 Bash command "mv src/existing.ts /tmp/b.ts 2>/dev/null"
  check 0 Bash command "cp /tmp/a /tmp/b >/dev/null 2>&1"
  check 0 Bash command "cp /tmp/a /tmp/b &>/dev/null"
  check 0 Bash command "sed -i s/a/b/ /tmp/f.ts 2>/dev/null"
  check 0 Bash command "tee /tmp/f.md <<'EOF'
text
EOF"
  check 0 Bash command "cd $CONV/.worktrees/wt && mv a.ts b.ts 2>/dev/null"
  check 2 Bash command "mv a.ts b.ts 2>/dev/null"
  check 2 Bash command "mv /tmp/a.ts src/b.ts 2> /dev/null"
  check 2 Bash command "cp /tmp/a $CONV/src/b.ts > /dev/null 2>&1"
  check 2 Bash command "tee src/f.md > /dev/null <<'EOF'
text
EOF"
  check 2 Bash command "mv /tmp/a /tmp/b 2>src/err.log"
  check 2 Bash command "mv /tmp/a /tmp/b &> src/err.log"
  check 2 Bash command "cp /tmp/a 'src/2>/dev/null'"
  check 2 Bash command "sed -i s/a/b/ src/existing.ts 2>/dev/null"
  exit 0
) || fail=1

# Should ALLOW — an arrow is not a redirect, and a `#` comment is prose (#289,
# #271, #258). Each of these blocked on a bare word taken from an arrow's
# right-hand side.
check 0 Bash command "railway variable set X --stdin  # curl -> stdin -> Railway; done"
check 0 Bash command "psql -w -c \"SELECT 1 WHERE c.relname <> 'x';\""
check 0 Bash command "gh api repos/O/R/issues/3 --jq '\"\\(.n) -> \\(.m)\"'"
check 0 Bash command "node -e 'const f=()=>{console.log(1)};f()'"
check 0 Bash command "echo build  # writes dist/out.js -> nowhere real"

# A `#` only opens a comment at the start of a token, so these keep working.
check 2 Bash command "sed -i 's#a#b#' $CONV/src/existing.ts"
check 2 Bash command "curl -s https://x/y#frag > $CONV/src/frag.ts"
# And a real redirect after a comment on an EARLIER line is still a redirect.
check 2 Bash command "# note
echo hi > $CONV/src/afterco.ts"

# Should ALLOW — a read-only Bash command with no write pattern at all.
check 0 Bash command "cat $CONV/src/existing.ts"
check 0 Bash command "git -C $CONV status"

# Should ALLOW — sed's SCRIPT is a program, not a write target (#295, #313).
# The file is absolute and correctly named; only the script looked relative.
check 0 Bash command "sed -i '1s|^node_modules/\$|node_modules|' $CONV/.worktrees/wt/.gitignore"
check 0 Bash command "sed -i \"s/module: 'a',/module: 'b',/\" $CONV/.worktrees/wt/f.ts"
check 0 Bash command "sed -i -e 's/a/b/' -e 's/c/d/' $CONV/.worktrees/wt/f.ts"
check 0 Bash command "sed -i --expression='s/a/b/' $CONV/.worktrees/wt/f.ts"
# A script supplied by -f is a FILE sed reads, not one it writes.
check 0 Bash command "sed -i -f /tmp/script.sed $CONV/.worktrees/wt/f.ts"

# Should ALLOW — `sed` inside another word is not the sed command (#295). A
# hyphen is a word boundary, so a branch name containing `-sed-i-` used to
# make the guard parse `git`, `worktree` and `add` as sed's files — blocking
# its own prescribed remedy.
check 0 Bash command "git -C $CONV worktree add $CONV/.worktrees/w2 issue-295-blocks-sed-i-by-reading"
check 0 Bash command "git -C $CONV log --oneline --grep=sed-i"
check 0 Bash command "grep -r parsed-input $CONV/src"

# Should ALLOW — redirection is present but targets a linked worktree, not the
# main tree; proves Bash candidates go through the same worktree/config-repo
# logic as Edit/Write, not a blanket "any write is bad".
check 0 Bash command "echo hi > $CONV/.worktrees/wt/x.ts"

# Should ALLOW — `2>&1` and `&>` must not be mistaken for a file redirect.
check 0 Bash command "some-command 2>&1"
check 0 Bash command "some-command &> /dev/null"

# Should ALLOW — the escape hatch works for Bash too.
check 0 Bash command "echo hi > $CONV/src/redirected.ts" 1

# --- #140: heredoc bodies are DATA, not further shell syntax — a markdown
# blockquote line ("> word") inside a quoted heredoc must not read as a
# redirect, and prose words must not be mistaken for cp/mv/tee destinations.
check 0 Bash command "gh pr create --title x --body \"\$(cat <<'EOF'
Some prose mentioning code-graph tools, and grep/Read as bare words.
> A markdown blockquote line that looks like a redirect.
EOF
)\""

# Should still BLOCK — a REAL redirect on the line that OPENS the heredoc
# (outside the body) is unaffected by body-blanking.
check 2 Bash command "cat >> $CONV/src/notes.md <<'EOF'
> this blockquote line must not itself be scanned
EOF"

# --- #143: a leading `cd <dir> &&` changes the effective directory a
# relative write-target resolves against — it must not be judged against the
# hook process's own cwd.

# Should ALLOW — cd into a linked worktree, then write a RELATIVE path; the
# write lands inside the worktree, not the main tree.
check 0 Bash command "cd $CONV/.worktrees/wt && cat >> notes.md <<'EOF'
some content
EOF"

# Should BLOCK — cd into the MAIN tree, then a relative write still lands in
# the main tree.
check 2 Bash command "cd $CONV/src && cat >> notes.md <<'EOF'
some content
EOF"

# Should ALLOW — chained cd's (cd a && cd b) accumulate into the worktree.
check 0 Bash command "cd $CONV && cd .worktrees/wt && echo hi > notes.md"

# An unresolvable `cd` still BLOCKS: the destination is unknowable, and
# unknowable is the risk — `$VAR` can expand into a sibling worktree. This case
# used to assert allow, which would have let exactly that through; what was
# actually wrong was the MESSAGE, which told the operator to use an absolute
# path they do not have. It now says which case it is (#320).
#
# Run from a KNOWN cwd inside the convention worktree. The guard's verdict on a
# relative target depends on whether its cwd is an untrusted worktree, so these
# cases silently measured the developer's shell: green from a plain checkout,
# red from inside a worktree, and CI is a plain checkout (#269). A test whose
# answer depends on where it was run is not a test.
(
  cd "$CONV/.worktrees/wt" || exit 1
  check 2 Bash command "cd \$SOME_VAR && echo hi > notes.md"
  check 2 Bash command "cd - && echo hi > notes.md"

  # An ABSOLUTE write-target after an unresolvable `cd` is unaffected — it never
  # depended on the tracked base to begin with.
  check 2 Bash command "cd \$SOME_VAR && echo hi > $CONV/src/absolute.md"
) || fail=1

# A redirect led by an unexpanded variable after a resolvable cd into the main tree
# lands where the variable points, not under the cd base.
check 0 Bash command "cd $CONV/src && echo hi > \$TMPDIR/p.out"
check 0 Bash command "cd $CONV/src && echo hi > \"\$TMPDIR/p.out\""
check 2 Bash command "cd $CONV/src && echo hi > notes.md"

# --- MuscleBuddy#3962: a write-target whose LEADING segment is an unexpanded
# shell expansion decides nothing about which tree it lands in, so climbing it
# for a real ancestor bottoms out at the hook's own cwd. Run from a convention
# main tree, that reinterpreted a target anywhere on disk (a /tmp scratchpad)
# as a main-tree write. These run with cwd INSIDE the main tree, which is the
# only way the misresolution reproduces.
(
  cd "$CONV" || exit 1
  check 0 Bash command 'D=/tmp/somewhere/scratchpad; echo hi > $D/railway.json'
  check 0 Bash command 'echo hi > $HOME/notes.md'
  check 0 Bash command 'echo hi > `pwd`/notes.md'

  # Should still BLOCK — a plain relative target IS resolvable against cwd, and
  # resolving it is the coverage that keeps a bare `echo x > src/f.ts` guarded.
  check 2 Bash command 'echo hi > src/relative.ts'

  # Should still BLOCK — an expansion PAST the leading segment leaves a real
  # ancestor to climb to, so it is judged normally rather than skipped.
  check 2 Bash command 'echo hi > src/$name.ts'

  # #510: a quoted destination with spaces is ONE argument. Split on whitespace,
  # its last word ("2-00.mp4") read as a relative target inside the main tree.
  check 0 Bash command 'cp /tmp/in.mp4 "/tmp/Videos/Karaoke/Jordan Belfort - check timing 1-00 to 2-00.mp4"'
  check 0 Bash command "mv /tmp/in.mp4 '/tmp/out dir/a b.mp4'"
  # Should still BLOCK — a quoted RELATIVE destination with spaces lands in this tree.
  check 2 Bash command 'cp /tmp/in.mp4 "src/a file.ts"'
  exit "$fail"
) || fail=1

# Should still BLOCK — an ABSOLUTE path carrying a later expansion still climbs
# to its real ancestor; only the leading-segment case is unresolvable.
check 2 Bash command "echo hi > $CONV/src/\$name.ts"

# Should BLOCK — a leading `~` IS resolvable, so it is expanded rather than
# skipped. HOME points at the convention main tree for this one case.
(
  export HOME="$CONV"
  check 2 Bash command 'echo hi > ~/src/tilde.ts'
  exit "$fail"
) || fail=1

# --- #166: an agent's Bash cwd resets between calls and has been observed
# pointing into a SIBLING worktree the agent never entered, so a RELATIVE
# write-target resolved against it lands in another agent's tree — and resolving
# it that way CLEARS the guard, because a linked worktree is exactly what the
# guard wants to see. Standing in a linked worktree, a relative target with no
# tracked `cd` base must be blocked rather than resolved.
(
  cd "$CONV/.worktrees/wt" || exit 1

  # Should BLOCK — the drift shape: relative target, untrustworthy cwd.
  check 2 Bash command 'echo hi > notes.md'
  check 2 Bash command 'sed -i s/a/b/ src/app.ts'
  check 2 Bash command "cat >> packages/engine/src/index.ts <<'EOF'
some content
EOF"

  # Should ALLOW — naming the tree makes the target attributable again, which
  # is the whole point of the block. Both spellings the message recommends.
  check 0 Bash command "echo hi > $CONV/.worktrees/wt/notes.md"
  check 0 Bash command "cd $CONV/.worktrees/wt && echo hi > notes.md"

  # Should ALLOW — the `cd` applies to every later line, not only its own
  # `&&` chain (#402), and a literal assigned earlier in the same command is
  # as static as the path itself (#401).
  check 0 Bash command "cd $CONV/.worktrees/wt && cat >> notes.md <<'EOF'
a > b
EOF
sed -i s/a/b/ other.md"
  check 0 Bash command "cd $CONV/.worktrees/wt
cp notes.md notes.bak"
  check 0 Bash command "W=$CONV/.worktrees/wt
cd \"\$W\"
cp notes.md notes.bak"
  check 0 Bash command "export W=$CONV/.worktrees; cd \${W}/wt && echo hi > notes.md"

  # Should still BLOCK — a non-literal assignment is not static, and it must
  # also forget an earlier literal under the same name.
  check 2 Bash command "W=$CONV/.worktrees/wt; W=\$(pwd); cd \"\$W\" && echo hi > notes.md"

  # The quoted-variable form gets the unresolvable-cd explanation, not the
  # generic "never entered" one: in the JSON payload its quote is escaped.
  msg=$(python3 -c 'import json; print(json.dumps({"tool_name":"Bash","tool_input":{"command":"cd \"$NOPE\" && echo hi > notes.md"}}))' \
    | "$GUARD" 2>&1 >/dev/null)
  case "$msg" in
    *"cannot resolve"*) ;;
    *) echo "FAIL: cd \"\$VAR\" did not get the unresolvable-cd message (#401)"
       echo x >> "$FAIL_MARKER" ;;
  esac

  # Should still BLOCK — an absolute main-tree target is judged on its own path,
  # not on the cwd it was issued from.
  check 2 Bash command "echo hi > $CONV/src/absolute.ts"

  # Should ALLOW — no write pattern at all, and the escape hatch still works.
  check 0 Bash command 'cat notes.md'
  check 0 Bash command 'echo hi > notes.md' 1

  # Should ALLOW — a leading shell expansion is still unresolvable rather than
  # relative-to-cwd, so it keeps passing unjudged (MuscleBuddy#3962).
  check 0 Bash command 'D=/tmp/somewhere; echo hi > $D/railway.json'
  exit "$fail"
) || fail=1

# Should ALLOW — same relative write from a linked worktree of a repo that does
# NOT use the convention. The untrusted-cwd block is scoped to the convention,
# exactly as every other rule here is.
git -C "$PLAIN" worktree add -q "$PLAIN/wt" -b feat-plain 2>/dev/null
(
  cd "$PLAIN/wt" || exit 1
  check 0 Bash command 'echo hi > notes.md'
  exit "$fail"
) || fail=1

# Should ALLOW — the config-repo exemption reached THROUGH a directory symlink,
# exactly as production does (~/.claude/hooks -> dotclaude/hooks). Invokes the
# guard via a symlinked parent dir so readlink -f must resolve the chain to find
# the real repo root. A regression here would silently block edits to ~/dotclaude.
ln -s "$HERE" "$TMP/hooks-link"
if ! printf '{"tool_name":"Edit","tool_input":{"file_path":"%s"}}' "$HERE/../CLAUDE.md" \
     | "$TMP/hooks-link/worktree-guard.sh" >/dev/null 2>&1; then
  echo "FAIL: config-repo exemption did not fire through a symlinked hooks dir"
  fail=1
  echo x >> "$FAIL_MARKER"
fi

# --- a Bash command that merely REFERENCES a credential-shaped env var name
# (e.g. `export DATABASE_URL=$APP_DATABASE_URL`) is not a write pattern: this
# hook has no env-var-name deny-list, only the write-pattern scan above. A block
# on such a command comes from Claude Code's built-in worktree-isolation check,
# not this script. Characterization tests: they must keep passing so a future
# fix does not get misdirected into this hook.
check 0 Bash command 'export DATABASE_URL="$APP_DATABASE_URL"'
check 0 Bash command 'export XYZ="$APP_DATABASE_URL"'
check 0 Bash command 'echo "$APP_DATABASE_URL" | wc -c'
check 0 Bash command 'export FOO=bar'
check 0 Bash command 'export XYZ="$HOME"'

# --- #267: an absolute target ignores a leading `cd` base -------------------
# `cd /repo && cat > /tmp/x` writes to /tmp. Joining base onto an already
# absolute path produced `/repo//tmp/x`, which climbed to /repo and blocked a
# legitimate scratchpad write.
check 0 Bash command "cd $CONV && echo hi > /tmp/guard-abs-probe.txt"
check 0 Bash command "cd $CONV/.worktrees/wt && cat > /tmp/guard-abs-probe.txt"
# The same shape with a RELATIVE target still resolves into the tree and blocks.
check 2 Bash command "cd $CONV && echo hi > src/thing.ts"

# --- a `>` inside a quoted argument is data, not a redirect ------------------
# jq/awk/git filters carry `>` in their program text. The operator is never
# quoted, so `> "file"` must still be seen.
check 0 Bash command "cd $CONV && gh issue list --jq '.[]|select(.updatedAt > \"2026-01-01\")'"
check 0 Bash command "cd $CONV && awk '\$1 > 5 {print}' data.txt"
check 2 Bash command "cd $CONV && echo hi > \"src/quoted target.ts\""

# --- a linked node_modules is refused wherever it is made (#273) -----------
# Pointing one worktree's node_modules at a sibling's does not share the
# install: npm materialises a real directory on the new side and empties the
# original, and the breakage then surfaces as bundler errors about exports that
# are all present. Blocked on the DESTINATION being node_modules; linking a
# single package into one, or anything else anywhere, is untouched.
check 2 Bash command "ln -s $CONV/.worktrees/wt/node_modules node_modules"
check 2 Bash command "ln -sf ../other/node_modules ./node_modules"
check 2 Bash command "ln -s /a/b/node_modules"            # implied destination
check 2 Bash command "cd /tmp && ln -s /a/b/node_modules node_modules/"
check 2 Bash command "cp -as /a/b/node_modules node_modules"
check 2 Bash command "cp -al /a/b/node_modules node_modules"
check 2 Bash command "/bin/ln --symbolic /a/b/node_modules node_modules"
check 0 Bash command "ln -s /a/b/node_modules/.bin/vitest /tmp/vitest"
check 0 Bash command "ln -s ../packages/engine /tmp/node_modules/@x/engine"
check 0 Bash command "ln -s /a/b/dist /tmp/dist"
check 0 Bash command "ls -la node_modules"
check 0 Bash command "echo 'ln -s x node_modules is a bad idea'"
# A real copy is a real install, and stays allowed.
check 0 Bash command "cp -r /a/b/node_modules /tmp/node_modules"

# --- #429: a static `cd` governs compound, heredoc and subshell shapes, and a
# quoted argument is data however deeply its quotes nest. All run from the
# untrusted cwd (a linked worktree), where a lost `cd` base is a block.
(
  cd "$CONV/.worktrees/wt" || exit 1
  WT="$CONV/.worktrees/wt"

  # Should ALLOW — relative targets after a static `cd` in long `&&` chains,
  # with a pipeline and a subshell writing to an absolute log.
  check 0 Bash command "cd $WT && sed -i 's/x/y/' rel/file"
  check 0 Bash command "cd $WT && sed -i 's/^export interface X/interface X/' scripts/a.ts && sed -i 's/b/c/' scripts/b.ts && grep -rn \"X\\|Y\" scripts | grep -v \"^scripts/a.ts\"; (timeout 540 npx knip > /tmp/wg-429.log 2>&1; echo \"KNIP=\$?\" >> /tmp/wg-429.log)"

  # Should ALLOW — a heredoc append, then a python heredoc writing relative
  # paths, all after one static `cd`.
  check 0 Bash command "cd $WT && cat >> rel/f.ts <<'EOF'
export const a = 'it''s';
const b = x > y ? \"q\" : 'z';
EOF
python3 - <<'EOF'
s = open('rel/g.ts').read()
open('rel/g.ts','w').write(s.replace(\"a\", 'b'))
EOF"

  # Should still BLOCK — the same two shapes with NO `cd`: the cwd is a linked
  # worktree this command never entered (#166).
  check 2 Bash command "sed -i 's/^export interface X/interface X/' scripts/a.ts && grep -rn X scripts | grep -v a.ts"
  check 2 Bash command "python3 - <<'EOF'
open('rel/g.ts','w').write('x')
EOF"

  # Should ALLOW — a command that builds a hook payload: every `&&`, `sed`, `|`
  # and heredoc sits inside a quoted argument, and the JSON inside the
  # `\$(python3 -c '…')` nests double quotes inside a double-quoted word.
  c429="W=$WT; for c in \"cd \$W && sed -i 's/^export interface P/interface P/' scripts/a.ts && grep -rn x scripts | head\" \"cd \$W && cat >> scripts/a.ts <<'EOF'
x
EOF
python3 - <<'EOF'
open('scripts/b.ts','w')
EOF\"; do printf '%s' \"\$(python3 -c 'import json,sys;print(json.dumps({\"tool_name\":\"Bash\",\"tool_input\":{\"command\":sys.argv[1]}}))' \"\$c\")\" | bash hooks/worktree-guard.sh >/dev/null 2>/tmp/wg.err; echo \"rc=\$? \$(grep -o \"Reason: '[^']*'\" /tmp/wg.err | tr '\\n' ' ')\"; done"
  check 0 Bash command "$c429"
  # …and nothing inside those quotes is even reported as a candidate.
  msg=$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$c429" \
    | "$GUARD" 2>&1 >/dev/null)
  if [ -n "$msg" ]; then
    echo "FAIL: #429 payload-builder command produced guard output: $msg"
    echo x >> "$FAIL_MARKER"
  fi
  check 0 Bash command "python3 -c 'import json,sys; print(json.dumps({\"command\": sys.argv[1]}))' \"cd /x && sed -i s/a/b/ f.ts && grep a | head > out.txt\""
  check 0 Bash command "c=\"python3 - <<'EOF'
open('rel.ts','w')
EOF\"; echo \"\$c\""

  # Should still BLOCK — a real redirect AFTER a nested-quote substitution, and
  # after a substitution whose heredoc body carries an apostrophe.
  check 2 Bash command "echo \"\$(printf '{\"a\":1}')\" > $CONV/src/nested.ts"
  check 2 Bash command "x=\"\$(cat <<'EOF'
it's > here
EOF
)\"; echo hi > $CONV/src/after-subst.ts"

  # A `cd` inside `( … )` or `\$( … )` is scoped to that subshell.
  check 0 Bash command "(cd $WT && echo hi > rel.md)"
  check 0 Bash command "(cd $WT) && cd $WT && echo hi > rel.md"
  check 2 Bash command "(cd $WT && make); echo hi > rel.md"
  check 2 Bash command "x=\$(cd $WT && pwd); echo hi > rel.md"
  # A python heredoc takes the base of the segment that owns it.
  check 0 Bash command "cd $WT && python3 - <<'EOF'
open('rel.ts','w')
EOF"

  # Should still BLOCK — unresolvable `cd` forms.
  check 2 Bash command "cd \$VAR && echo x > rel"
  check 2 Bash command "cd - && echo x > rel"
  check 2 Bash command "cd && echo x > rel"
  exit 0
) || fail=1

# --- #466/#468: Claude Code deletes a leading `cd <session cwd> &&` before the
# hook runs, so from inside the tree the refusal must not recommend that form —
# it must point at an absolute target under the cwd, and say why.
(
  cd "$CONV/.worktrees/wt" || exit 1
  msg=$(python3 -c 'import json; print(json.dumps({"tool_name":"Bash","tool_input":{"command":"sed -i s/a/b/ f.txt"}}))' \
    | "$GUARD" 2>&1 >/dev/null)
  case "$msg" in
    *"$(pwd -P)/f.txt"*"Claude Code deleted it"*) ;;
    *) echo "FAIL: refusal does not steer to an absolute target / explain the stripped cd (#466)"
       echo x >> "$FAIL_MARKER" ;;
  esac
  case "$msg" in
    *"or lead the command with a cd"*)
       echo "FAIL: refusal still recommends the cd form that cannot work from inside the tree (#468)"
       echo x >> "$FAIL_MARKER" ;;
  esac
  exit 0
) || fail=1

if [ -s "$FAIL_MARKER" ]; then
  echo "worktree-guard: $(wc -l < "$FAIL_MARKER" | tr -d ' ') case(s) FAILED"
  fail=1
fi

if [ "$fail" = 0 ]; then
  echo "worktree-guard: all cases passed"
fi
exit "$fail"
