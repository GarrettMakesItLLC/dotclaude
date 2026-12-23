#!/usr/bin/env bash
# dotclaude bootstrap — set up Claude Code with my global config on a machine.
#
# Usage:
#   git clone git@github.com:<user>/dotclaude.git ~/dotclaude
#   bash ~/dotclaude/bootstrap.sh            # install (symlink into ~/.claude/)
#   bash ~/dotclaude/bootstrap.sh --check    # doctor: verify links, change nothing
#
# Idempotent: safe to re-run. Existing real files are backed up to
# ~/.claude.bak.<timestamp>/ before being replaced with symlinks.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLAUDE_DIR="$HOME/.claude"

# ~/.claude must always point at the main checkout. A linked worktree is
# temporary — linking into one leaves the whole config dangling the moment it is
# removed, and the doctor would report every link broken while it is alive. Both
# modes redirect to the main worktree rather than acting on this one.
if git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  main_tree="$(git -C "$REPO_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
  main_tree="${main_tree%/.git}"
  if [ -n "$main_tree" ] && [ "$main_tree" != "$REPO_DIR" ] && [ -f "$main_tree/bootstrap.sh" ]; then
    echo "→ running from a linked worktree; targeting the main checkout instead:"
    echo "  $main_tree"
    REPO_DIR="$main_tree"
  fi
fi

# What gets linked into ~/.claude/. Single source of truth for install + doctor.
SHARED_FILES=(
  "CLAUDE.md"
  "settings.json"
  "keybindings.json"
)
# Whole-dir symlinks: the repo dir BECOMES ~/.claude/<dir>, so nothing
# machine-local can live alongside these. If you ever need a non-repo hook or
# command on one machine, move that entry to a per-name scheme like
# SHARED_SKILLS below.
SHARED_DIRS=(
  "rules"      # path-scoped stack conventions, loaded only when matching files open
  "hooks"      # PreToolUse git-guard etc. — enforce CLAUDE.md rules deterministically
  "commands"   # personal slash commands (e.g. /dotclaude-sync)
  "agents"     # subagent definitions for dispatched roles (e.g. domain-auditor)
  "bin"        # fleet tooling callable from any repo (lease, reconcile, CI replica)
)
# Skills are linked individually into ~/.claude/skills/<name> (NOT a whole-dir
# link) so they coexist with skills sourced elsewhere (e.g. ~/.agents).
SHARED_SKILLS=(
  "finishing-work"              # my personal finish-line procedure (definition of done, PR body, cleanup)
  "managing-work-with-issues"   # cross-machine claim protocol, label taxonomy, issue lifecycle
  "closing-tool-gaps"           # self-healing: unblock, file, and close a tool gap in any MCP, hook, or skill
  "operating-production"        # incident/rollback posture, health checks, alerting for deployed services
  "aligning-repo-config"        # re-tier a repo's CLAUDE.md / .claude config against this global config
  "running-an-audit"            # audit/investigation method + per-realm checklists in references/
  "bootstrapping-a-product-repo" # stand up a new repo: branches, rulesets, labels, CI, scaffold
  "content-drafting"            # brief -> validated MDX draft for the four product repos' content pillars
  "avoiding-ai-slop"            # strip AI writing tells from prose (docs, PRs, comments, drafted content)
  "task-observer"               # meta-skill: watches sessions for skill-improvement opportunities, logs them
  "operating-a-fleet"           # multi-machine roles, the integrator lease, batching, degraded-mode CI replica
  "agent-credentials"           # what an agent shell holds in a product repo, how Railway/Vercel values are fetched
  "dispatching-agents"          # subagent/fork/team briefs, wait levels, worktree isolation, shared-box symptoms
)
# Third-party skills that ship as a plain repo with no plugin marketplace, so
# they can't go in settings.json's enabledPlugins. `<dir-name>=<owner/repo>`.
EXTERNAL_SKILLS=(
  "email-marketing-bible=CosmoBlk/email-marketing-bible"  # MIT; deliverability triage, lifecycle flows, send-safety gates
)

# A library that is sourced, not run, is CORRECTLY non-executable — the missing
# bit is the signal. `bin/gateway-common.sh` is the case. Recognised by its own
# header rather than by a filename pattern, so a second library declares itself
# the same way instead of needing an edit here.
is_sourced_library() {
  head -5 "$1" 2>/dev/null | grep -qi 'sourced, never run'
}

MODE="install"
case "${1:-}" in
  --check|-c)  MODE="check" ;;
  --help|-h)   sed -n '2,11p' "$0"; exit 0 ;;
  "")          ;;
  *)           echo "unknown arg: $1 (try --help)" >&2; exit 2 ;;
esac

# --------------------------------------------------------------------------
# Doctor: verify every expected symlink exists and points back into the repo.
# Catches the documented footgun where a re-run (or a stray editor) replaced
# ~/.claude/CLAUDE.md with a real file, silently detaching it from the repo.
# Changes nothing; exits non-zero if anything is off.
# --------------------------------------------------------------------------
doctor() {
  echo "→ dotclaude doctor — verifying symlinks in $CLAUDE_DIR"
  echo "  repo: $REPO_DIR"
  local problems=0 name src dst tgt
  for name in "${SHARED_FILES[@]}" "${SHARED_DIRS[@]}"; do
    src="$REPO_DIR/$name"
    dst="$CLAUDE_DIR/$name"
    [ -e "$src" ] || continue
    if [ -L "$dst" ]; then
      tgt="$(readlink "$dst")"
      if [ "$tgt" = "$src" ]; then
        echo "  ✓ $name"
      else
        echo "  ✗ $name — points to '$tgt', expected '$src'"
        problems=$((problems + 1))
      fi
    elif [ -e "$dst" ]; then
      echo "  ✗ $name — real file/dir shadowing the repo (not a symlink). Re-run bootstrap to fix."
      problems=$((problems + 1))
    else
      echo "  ✗ $name — missing. Run bootstrap to link it."
      problems=$((problems + 1))
    fi
  done
  for name in "${SHARED_SKILLS[@]}"; do
    src="$REPO_DIR/skills/$name"
    dst="$CLAUDE_DIR/skills/$name"
    [ -e "$src" ] || continue
    if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
      echo "  ✓ skills/$name"
    else
      echo "  ✗ skills/$name — not linked to repo. Run bootstrap to fix."
      problems=$((problems + 1))
    fi
  done
  # A skill dropped from SHARED_SKILLS leaves a dangling link behind, which
  # Claude Code surfaces as a broken skill rather than as an absent one.
  for dst in "$CLAUDE_DIR"/skills/*; do
    [ -L "$dst" ] || continue
    tgt="$(readlink "$dst")"
    case "$tgt" in
      "$REPO_DIR"/skills/*) [ -e "$tgt" ] || {
        echo "  ✗ skills/$(basename "$dst") — dangling link to a removed skill. Run bootstrap to prune."
        problems=$((problems + 1))
      } ;;
    esac
  done
  # The github MCP runs from a gitignored dist/, so a `git pull` that updates
  # its sources leaves the thing actually executed untouched (#325) — a stale
  # build is a working build, so nothing else notices. Checked here too (not
  # only in the SessionStart hook's post-pull rebuild) because a machine can
  # arrive at a stale dist by any path: a manual `git pull`, a rebase, a
  # checkout of an old commit. `bash bootstrap.sh` (no args) already rebuilds
  # unconditionally, so the existing fix line below covers this too.
  local mcp_dir="$REPO_DIR/mcp/github"
  # Gated on node_modules existing, same as the hook's own rebuild_artifacts:
  # a machine that has simply never run bootstrap.sh yet (a fresh checkout —
  # CI's, in particular) has no node_modules and no dist, which is "never
  # installed", not "drifted". Flagging that as a problem would make --check
  # fail on every fresh clone, indistinguishable from the real case (a
  # machine that WAS set up and has since gone stale).
  if [ -f "$mcp_dir/package.json" ] && [ -d "$mcp_dir/node_modules" ]; then
    if [ ! -f "$mcp_dir/dist/index.js" ]; then
      echo "  ✗ mcp/github/dist — not built. Fix: (cd $mcp_dir && npm run build)"
      problems=$((problems + 1))
    elif [ -n "$(find "$mcp_dir/src" -newer "$mcp_dir/dist/index.js" -type f 2>/dev/null)" ]; then
      echo "  ✗ mcp/github/dist — stale (src changed since last build). Fix: (cd $mcp_dir && npm run build)"
      problems=$((problems + 1))
    else
      echo "  ✓ mcp/github/dist"
    fi
  fi
  # The executable bit is the gap that made this doctor able to report a
  # machine healthy while nothing ran. Git records the bit, but a clone across
  # a filesystem that drops it (a DrvFs mount, a zip download, a restore from
  # a backup that flattened modes) leaves every hook present, linked, readable
  # — and inert. Claude Code does not complain about a hook it cannot execute,
  # so the only symptom is that the guards stop guarding.
  local script inert=0
  for script in "$REPO_DIR"/hooks/*.sh "$REPO_DIR"/bin/*.sh; do
    [ -e "$script" ] || continue
    [ -x "$script" ] && continue
    is_sourced_library "$script" && continue
    echo "  ✗ ${script#"$REPO_DIR"/} — not executable. It will silently never run."
    inert=$((inert + 1))
    problems=$((problems + 1))
  done
  [ "$inert" -eq 0 ] && echo "  ✓ hooks/ and bin/ are executable"

  # The agent gateway reads its class manifest from the repo (resolved through
  # readlink, so it works via the ~/.claude symlink farm) rather than from a
  # linked directory — which means nothing above would notice it missing.
  if [ -d "$REPO_DIR/bin" ] && [ -e "$REPO_DIR/bin/gateway-common.sh" ]; then
    if [ -r "$REPO_DIR/gateway/classes.manifest" ]; then
      echo "  ✓ gateway/classes.manifest"
    else
      echo "  ✗ gateway/classes.manifest — missing; bin/gateway-*.sh cannot resolve any class"
      problems=$((problems + 1))
    fi
  fi

  # Machine prerequisites. Every SessionStart hook renders its payload with
  # python3 (the command guards also perl) and exits 0 without it — by design, since a session must never be
  # blocked — so a machine with no python3 has a complete, healthy-looking
  # symlink farm and not one working hook. That is exactly the drift this
  # doctor exists to catch, and it is invisible in a link check.
  echo "  machine prerequisites:"
  local cmd
  for cmd in git python3 perl; do
    if command -v "$cmd" >/dev/null 2>&1; then
      echo "    ✓ $cmd"
    else
      echo "    ✗ $cmd — required; the hooks that need it stand down without it"
      problems=$((problems + 1))
    fi
  done
  # Soft: these gate one tool each, not the whole config, so they are reported
  # rather than failed — a machine can be legitimately set up without them.
  for cmd in gh jq node npm rsync; do
    command -v "$cmd" >/dev/null 2>&1 \
      && echo "    ✓ $cmd" \
      || echo "    · $cmd — absent (gh: fleet tools; jq: bin/fleet-merge.sh, apt install jq; node/npm: github MCP build; rsync: bin/kb-sync.sh)"
  done
  if command -v gh >/dev/null 2>&1 && ! gh auth status >/dev/null 2>&1; then
    echo "    · gh is installed but not authenticated — \`gh auth login\`"
  fi

  # The one per-machine secret this repo's own registry declares. The helper's
  # output is the key itself.
  if "$REPO_DIR/bin/upload-post-headers.sh" >/dev/null 2>&1; then
    echo "    ✓ UPLOAD_POST_API_KEY"
  else
    echo "    · UPLOAD_POST_API_KEY not found — the upload-post MCP will 401 (integrations.md#per-machine-secrets)"
  fi

  if [ "$problems" -eq 0 ]; then
    echo "✓ Config healthy: links, executability, gateway config and prerequisites."
    return 0
  fi
  echo
  echo "✗ $problems issue(s) found. Fix with: bash $REPO_DIR/bootstrap.sh (rebuilds mcp/github too)"
  return 1
}

if [ "$MODE" = "check" ]; then
  if doctor; then exit 0; else exit 1; fi
fi

# --------------------------------------------------------------------------
# Install
# --------------------------------------------------------------------------
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$HOME/.claude.bak.$TIMESTAMP"

echo "→ dotclaude bootstrap"
echo "  repo:    $REPO_DIR"
echo "  target:  $CLAUDE_DIR"
echo

mkdir -p "$CLAUDE_DIR"

backup_if_real() {
  local target="$1"
  if [ -e "$target" ] && [ ! -L "$target" ]; then
    mkdir -p "$BACKUP_DIR"
    echo "  backing up existing $target → $BACKUP_DIR/"
    mv "$target" "$BACKUP_DIR/"
  elif [ -L "$target" ]; then
    rm "$target"
  fi
}

echo "→ Linking files into $CLAUDE_DIR"
for f in "${SHARED_FILES[@]}"; do
  src="$REPO_DIR/$f"
  dst="$CLAUDE_DIR/$f"
  if [ ! -e "$src" ]; then
    echo "  skip: $f (not in repo)"
    continue
  fi
  backup_if_real "$dst"
  ln -s "$src" "$dst"
  echo "  linked: $f"
done

# Whole-dir links so anything added to them in the repo syncs automatically.
echo "→ Linking directories into $CLAUDE_DIR"
for d in "${SHARED_DIRS[@]}"; do
  src="$REPO_DIR/$d"
  dst="$CLAUDE_DIR/$d"
  if [ ! -d "$src" ]; then
    echo "  skip: $d/ (not in repo)"
    continue
  fi
  backup_if_real "$dst"
  ln -s "$src" "$dst"
  echo "  linked: $d/"
done

# Hook scripts must be executable (git preserves the bit, but some clones drop
# it). A non-executable hook silently no-ops, so warn loudly if we can't fix it.
# Hook scripts AND the bin/ tooling must be executable. Git records the bit, but
# a clone across a filesystem that drops it leaves everything present, linked,
# readable and inert — and nothing complains about a hook it cannot execute.
for script in "$REPO_DIR"/hooks/*.sh "$REPO_DIR"/bin/*.sh; do
  [ -e "$script" ] || continue
  is_sourced_library "$script" && continue
  chmod +x "$script" 2>/dev/null || true
  [ -x "$script" ] || echo "  WARNING: $script is not executable — it will silently never run" >&2
done

# Per-skill links into ~/.claude/skills/ (coexist with other skill sources).
if [ "${#SHARED_SKILLS[@]}" -gt 0 ]; then
  echo "→ Linking skills into $CLAUDE_DIR/skills"
  mkdir -p "$CLAUDE_DIR/skills"
  for s in "${SHARED_SKILLS[@]}"; do
    src="$REPO_DIR/skills/$s"
    dst="$CLAUDE_DIR/skills/$s"
    if [ ! -d "$src" ]; then
      echo "  skip: skills/$s (not in repo)"
      continue
    fi
    backup_if_real "$dst"
    ln -s "$src" "$dst"
    echo "  linked: skills/$s"
  done
  for dst in "$CLAUDE_DIR"/skills/*; do
    [ -L "$dst" ] || continue
    tgt="$(readlink "$dst")"
    case "$tgt" in
      "$REPO_DIR"/skills/*) [ -e "$tgt" ] || { rm "$dst"; echo "  pruned: skills/$(basename "$dst") (removed from repo)"; } ;;
    esac
  done
fi

# Third-party skills published as a plain repo rather than as a plugin. Cloned
# rather than vendored so upstream stays the owner of its content; pinned to a
# branch, refreshed on every bootstrap. Anything with a plugin marketplace goes
# in settings.json's enabledPlugins instead.
if [ "${#EXTERNAL_SKILLS[@]}" -gt 0 ]; then
  echo "→ Syncing external skills into $CLAUDE_DIR/skills"
  mkdir -p "$CLAUDE_DIR/skills"
  for entry in "${EXTERNAL_SKILLS[@]}"; do
    name="${entry%%=*}"
    repo="${entry#*=}"
    dst="$CLAUDE_DIR/skills/$name"
    if [ -d "$dst/.git" ]; then
      git -C "$dst" pull --quiet --ff-only 2>/dev/null \
        && echo "  updated: skills/$name" \
        || echo "  WARNING: skills/$name — pull failed, leaving as is" >&2
    elif [ -e "$dst" ]; then
      echo "  skip: skills/$name (exists and is not a clone)"
    else
      git clone --quiet --depth 1 "https://github.com/$repo.git" "$dst" \
        && echo "  cloned: skills/$name" \
        || echo "  WARNING: skills/$name — clone failed" >&2
    fi
  done
fi

# --------------------------------------------------------------------------
# Custom MCP servers vendored in this repo. Unlike marketplace plugins, their
# source lives here, so a fresh machine must install deps, build, and register
# the server with Claude Code. node_modules/ and dist/ are gitignored, so this
# step is what makes the server runnable after a clone or pull.
# --------------------------------------------------------------------------
GITHUB_MCP_DIR="$REPO_DIR/mcp/github"
if [ -f "$GITHUB_MCP_DIR/package.json" ]; then
  echo
  echo "→ Building custom github-rest MCP ($GITHUB_MCP_DIR)"
  if command -v npm >/dev/null 2>&1; then
    if [ -f "$GITHUB_MCP_DIR/package-lock.json" ]; then
      ( cd "$GITHUB_MCP_DIR" && npm ci )
    else
      ( cd "$GITHUB_MCP_DIR" && npm install )
    fi
    ( cd "$GITHUB_MCP_DIR" && npm run build )
    echo "  built: mcp/github/dist"

    if command -v claude >/dev/null 2>&1; then
      if claude mcp get github-rest >/dev/null 2>&1; then
        echo "  already registered: github-rest (run \`claude mcp remove github-rest\` to re-add)"
      else
        claude mcp add --scope user github-rest -- node "$GITHUB_MCP_DIR/dist/index.js"
        echo "  registered: github-rest (user scope)"
      fi
    else
      echo "  NOTE: \`claude\` CLI not found — register manually:"
      echo "        claude mcp add --scope user github-rest -- node $GITHUB_MCP_DIR/dist/index.js"
    fi
  else
    echo "  WARNING: npm not found — install Node.js, then re-run bootstrap to build the github-rest MCP" >&2
  fi
fi

# --------------------------------------------------------------------------
# Remote HTTP MCP servers that authenticate with a static API key (not OAuth,
# not a marketplace plugin). The server URL is reproducible and lives here; the
# key is a per-machine secret that bin/upload-post-headers.sh reads at connect
# time, from the environment or a local env file, so a headless session
# authenticates too and no key is written to a config file.
# --------------------------------------------------------------------------
if command -v claude >/dev/null 2>&1; then
  echo
  echo "→ Registering upload-post MCP (Upload-Post social publishing, user scope)"
  if python3 -c 'import json,os,sys; sys.exit(0 if "headersHelper" in json.load(open(os.path.expanduser("~/.claude.json")))["mcpServers"]["upload-post"] else 1)' 2>/dev/null; then
    echo "  already registered: upload-post"
  else
    claude mcp remove --scope user upload-post >/dev/null 2>&1 || true
    if claude mcp add-json --scope user upload-post \
      "{\"type\":\"http\",\"url\":\"https://mcp.upload-post.com/mcp\",\"headersHelper\":\"$REPO_DIR/bin/upload-post-headers.sh\"}"; then
      echo "  registered: upload-post (user scope)"
    else
      # Never leave the machine without the server the remove above took away.
      claude mcp add --scope user --transport http upload-post https://mcp.upload-post.com/mcp \
        --header 'Authorization: ApiKey ${UPLOAD_POST_API_KEY}' || true
      echo "  WARNING: could not register the headers helper; registered the static header instead" >&2
    fi
  fi
  if ! "$REPO_DIR/bin/upload-post-headers.sh" >/dev/null 2>&1; then
    echo "  NOTE: no UPLOAD_POST_API_KEY found — see integrations.md" >&2
  fi
fi

# --------------------------------------------------------------------------
# Retired tools: Serena and Graphify showed no measured advantage over rg/Read
# and are no longer installed. Every bootstrap removes what an earlier one put
# on this machine. Idempotent, and silent when nothing is left to remove.
# --------------------------------------------------------------------------
if command -v pip >/dev/null 2>&1; then
  for pkg in serena-agent graphifyy; do
    if pip show "$pkg" >/dev/null 2>&1; then
      echo "→ Removing retired pip package: $pkg"
      pip uninstall -y "$pkg" >/dev/null || echo "  WARNING: could not uninstall $pkg — run \`pip uninstall $pkg\`" >&2
    fi
  done
fi
if command -v claude >/dev/null 2>&1 && claude plugin list 2>/dev/null | grep -q "serena@"; then
  echo "→ Removing retired plugin: serena"
  claude plugin uninstall serena@claude-plugins-official || echo "  WARNING: could not remove the serena plugin — run \`claude plugin uninstall serena@claude-plugins-official\`" >&2
fi
if command -v uv >/dev/null 2>&1; then
  retired_installed="$(uv tool list 2>/dev/null || true)"
  for pkg in serena-agent graphifyy; do
    if grep -q "^$pkg " <<<"$retired_installed"; then
      echo "→ Removing retired tool: $pkg"
      uv tool uninstall "$pkg" || echo "  WARNING: could not uninstall $pkg — run \`uv tool uninstall $pkg\`" >&2
    fi
  done
fi
if command -v claude >/dev/null 2>&1 && claude mcp get serena >/dev/null 2>&1; then
  echo "→ Removing retired MCP: serena"
  claude mcp remove serena || echo "  WARNING: could not remove the serena MCP — run \`claude mcp remove serena\`" >&2
fi
if [ -e "$CLAUDE_DIR/skills/graphify" ] || [ -L "$CLAUDE_DIR/skills/graphify" ]; then
  echo "→ Removing retired skill: graphify"
  rm -rf "$CLAUDE_DIR/skills/graphify"
fi

# --------------------------------------------------------------------------
# Railway has one MCP server: the `railway` plugin's. A hand-registered
# user-scope `railway` (`railway mcp`) duplicates it. It is removed only once the
# plugin's server is connected, so a machine is never left with neither.
# --------------------------------------------------------------------------
if command -v claude >/dev/null 2>&1; then
  hand_railway="$(claude mcp get railway 2>/dev/null || true)"
  if grep -q 'Scope: User config' <<<"$hand_railway" && grep -Eq 'Args: mcp$' <<<"$hand_railway"; then
    plugin_railway="$(claude mcp get plugin:railway:railway 2>/dev/null || true)"
    if grep -Eq 'Status:.*Connected' <<<"$plugin_railway"; then
      echo "→ Removing duplicate MCP: railway (the railway plugin serves it)"
      claude mcp remove --scope user railway || echo "  WARNING: could not remove it — run \`claude mcp remove --scope user railway\`" >&2
    else
      echo "  NOTE: authenticate the railway plugin's MCP (\`/mcp\`), then re-run bootstrap to drop the duplicate \`railway\` server"
    fi
  fi
fi

# --------------------------------------------------------------------------
# Plugins are declared in settings.json (enabledPlugins + extraKnownMarketplaces).
# Claude Code auto-installs them on first launch from the official marketplace.
# --------------------------------------------------------------------------
echo
echo "→ Plugins declared in settings.json (auto-install on next \`claude\` launch):"
grep -E '@claude-plugins-official": true' "$REPO_DIR/settings.json" | sed -E 's/[[:space:]]*"([^"]+)".*/    \1/'

# --------------------------------------------------------------------------
# Browser MCPs, registered directly instead of through their marketplace
# plugins.
#
# Both plugins default to the Chrome 'stable' channel, which means a system
# install at /opt/google/chrome/chrome. That is root-only, and `npx playwright
# install chrome` escalates to a `sudo` password prompt no agent shell can
# answer — so on WSL2 and any other sandbox, every browser tool failed at the
# first call with `Chromium distribution 'chrome' is not found`, and there was
# no way to override it: the channel is fixed in the plugins' own `.mcp.json`,
# which lives in the marketplace package and is overwritten on refresh
# (#191, #216, #222, #241).
#
# The bundled Chromium needs no root, runs headless here, and speaks CDP — so
# it satisfies both servers. The plugins are disabled in settings.json and the
# same upstream packages are registered by hand with the browser spelled out:
# `--browser chromium` finds Playwright's own build, and chrome-devtools-mcp
# takes the resolved path because it has no equivalent channel for it.
#
# The build comes from bin/playwright-mcp-browser.sh, which installs the exact
# revision the registered MCP release launches; the stable `playwright` package
# installs a different one. So the MCP is registered first. The path is
# re-resolved on every bootstrap rather than pinned, since the build directory
# carries that revision; bin/doctor.sh reports a release that has moved on.
# --------------------------------------------------------------------------
if command -v claude >/dev/null 2>&1; then
  echo
  echo "→ Registering the Playwright MCP against its bundled Chromium (user scope)"
  # Removed first, not skipped-if-present, so an older registration is replaced.
  claude mcp remove --scope user playwright >/dev/null 2>&1 || true
  claude mcp add --scope user playwright -- npx -y @playwright/mcp@latest --browser chromium
  echo "  registered: playwright (--browser chromium)"
fi

if command -v npx >/dev/null 2>&1; then
  echo
  echo "→ Installing the Chromium build the Playwright MCP launches (no root needed)"
  "$REPO_DIR/bin/playwright-mcp-browser.sh" --install \
    || echo "  WARNING: chromium install failed — run '~/.claude/bin/playwright-mcp-browser.sh --install' manually" >&2
fi

CHROMIUM_BIN="$(ls -d "$HOME"/.cache/ms-playwright/chromium-*/chrome-linux64/chrome 2>/dev/null | tail -1)"
[ -n "$CHROMIUM_BIN" ] || CHROMIUM_BIN="$(ls -d "$HOME"/.cache/ms-playwright/chromium-*/chrome-linux/chrome 2>/dev/null | tail -1)"

if command -v claude >/dev/null 2>&1; then
  if [ -z "$CHROMIUM_BIN" ]; then
    echo "  WARNING: no bundled Chromium found under ~/.cache/ms-playwright — chrome-devtools MCP not registered." >&2
    echo "           Run '~/.claude/bin/playwright-mcp-browser.sh --install', then re-run bootstrap." >&2
  else
    echo "  chromium: $CHROMIUM_BIN"
    claude mcp remove --scope user chrome-devtools >/dev/null 2>&1 || true
    claude mcp add --scope user chrome-devtools -- \
      npx -y chrome-devtools-mcp@latest --executablePath "$CHROMIUM_BIN"
    echo "  registered: chrome-devtools (--executablePath)"
  fi
fi

# --------------------------------------------------------------------------
# GitHub issue label taxonomy (status:*/type:*/source:*, see
# skills/managing-work-with-issues). This is per-repo, not per-machine — it
# needs a repo checkout and network access, so it doesn't belong in this
# script's symlink/build work. Provision it once per project repo instead,
# via the github-rest MCP's `labels_ensure` tool (idempotent, safe to re-run).
# --------------------------------------------------------------------------
echo
echo "→ Issue label taxonomy: run the 'labels_ensure' MCP tool (github-rest) once in each project repo to provision status:/type:/source: labels."

echo
echo "✓ Bootstrap complete."
echo
echo "Next steps:"
echo "  1. Launch Claude Code: \`claude\`"
echo "  2. Trust the marketplace when prompted (anthropics/claude-plugins-official)"
echo "  3. Plugins will install automatically; verify with \`/plugin\`"
echo "  4. Sanity-check anytime with: bash $REPO_DIR/bootstrap.sh --check"
echo "  5. In each project repo, run the 'labels_ensure' MCP tool once to provision issue labels"
echo
if [ -d "$BACKUP_DIR" ]; then
  echo "Existing files backed up to: $BACKUP_DIR"
fi
