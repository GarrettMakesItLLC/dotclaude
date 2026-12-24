#!/usr/bin/env bash
# Report whether this machine is set up to work on the product repo you are in.
#
#   ~/.claude/bin/doctor.sh                 # from anywhere in the repo (npm run doctor)
#   ~/.claude/bin/doctor.sh --classify-npm-ls <package-lock.json> < npm-ls.json
#
# Each line is one fact with its fix attached, so "is this box right?" is
# answered in a minute rather than by a confusing failure an hour later: a wrong
# Node fails `npm ci` with an error that names the lockfile, a stale Prisma
# client throws type errors on files the branch never touched.
#
# Exit status is non-zero only for what WILL break a normal session (wrong Node,
# dependencies that do not resolve, no Prisma client, no git hooks). Everything
# else is a warning: plenty of work needs neither staging credentials nor a
# browser.
#
# Generic checks run everywhere. The repo-specific ones come from the `doctor`
# block of `.claude/repo.json` (docs/repo-manifest.md): `resolves` (a module the
# root must resolve), `nestedDeps` (`workspace:module` pairs), `prismaClient`
# (paths, any of which proves a generated client), `envFiles`
# ([{path, fix}]) and `checks` ([{name, run, fix, severity}], each run with sh in
# the repo root; severity "block" or "warn").
#
# Inside a linked worktree the checks ask the resolver, not the filesystem: a
# worktree resolves upward into the main checkout's install, and its root `.env`
# is withheld on purpose.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=bin/lib/repo-manifest.sh
. "$HERE/lib/repo-manifest.sh"

# npm's own install leaves `optional: true` packages for other platforms marked
# `extraneous` on every box. Counting those as a blocker made doctor exit 1 on a
# correct checkout and prescribe an `npm ci` that cannot clear them. So an
# extraneous package recorded optional in the lockfile is a warning; any other
# extraneous and every `invalid` still blocks. One `block|warn <name> <reason>`
# line per problem.
classify_npm_ls() {
  local program
  # Read into a variable rather than `python3 -` on a heredoc: `-` would read the
  # program from stdin, which is the `npm ls --json` being classified.
  program="$(cat <<'PY'
import json, sys
try:
    report = json.load(sys.stdin)
except Exception:
    sys.exit(0)
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        packages = json.load(fh).get("packages", {})
except Exception:
    packages = {}
for name, entry in sorted((report.get("dependencies") or {}).items()):
    if not isinstance(entry, dict):
        continue
    if entry.get("invalid"):
        print(f"block {name} invalid")
        continue
    if not entry.get("extraneous"):
        continue
    record = packages.get(f"node_modules/{name}")
    optional = bool(record.get("optional")) if isinstance(record, dict) else False
    print(f"{'warn' if optional else 'block'} {name} extraneous")
PY
  )"
  python3 -c "$program" "$1"
}

if [ "${1:-}" = --classify-npm-ls ]; then
  classify_npm_ls "${2:?usage: doctor.sh --classify-npm-ls <package-lock.json>}"
  exit 0
fi

ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "doctor: not inside a git repository" >&2; exit 1; }
cd "$ROOT" || exit 1
# shellcheck disable=SC2034 # read by the manifest_get calls below
manifest_find "$ROOT" >/dev/null 2>&1 || MANIFEST=""
main_tree="$(main_tree_of "$ROOT" || echo "$ROOT")"
in_worktree=0
[ "$main_tree" = "$ROOT" ] || in_worktree=1
where="$([ "$in_worktree" = 1 ] && echo 'main checkout' || echo 'this checkout')"

fails=0
warns=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n     → %s\n' "$1" "$2"; fails=$((fails + 1)); }
warn() { printf '  \033[33m!\033[0m %s\n     → %s\n' "$1" "$2"; warns=$((warns + 1)); }
note() { printf '  \033[2m·\033[0m %s\n' "$1"; }
head_() { printf '\n\033[1m%s\033[0m\n' "$1"; }
resolves() { node -e "require.resolve('$1')" >/dev/null 2>&1; }

# ── Toolchain ────────────────────────────────────────────────────────────────
head_ 'Toolchain'

if [ -f package.json ]; then
  want_node="$(tr -d 'v \n' <.nvmrc 2>/dev/null || true)"
  have_node="$(node -v 2>/dev/null | tr -d 'v')"
  if [ -z "$have_node" ]; then
    bad 'node is not on PATH' 'install Node via nvm, then `nvm use`'
  elif [ -z "$want_node" ]; then
    ok "node v$have_node (no .nvmrc pin)"
  elif [ "${have_node%%.*}" = "${want_node%%.*}" ]; then
    ok "node v$have_node (.nvmrc wants $want_node)"
  else
    bad "node v$have_node, but .nvmrc wants $want_node" 'run `nvm use` — an older Node fails `npm ci` with a misleading *lockfile* error'
  fi

  have_npm="$(npm -v 2>/dev/null)"
  npm_path="$(command -v npm 2>/dev/null || true)"
  # Inside `npm run`, every node_modules/.bin on the ancestor chain precedes
  # corepack's shim, so a dependency that hoists an `npm` package answers here.
  case "$npm_path" in
    */node_modules/.bin/npm) bad "npm v$have_npm resolves to $npm_path, shadowing the real npm" 'a dependency hoisted an `npm` package; its bin wins inside every `npm run`' ;;
  esac
  pin="$(node -p "((require('./package.json').packageManager)||'').startsWith('npm@') ? require('./package.json').packageManager.slice(4) : ''" 2>/dev/null)"
  if [ -z "$have_npm" ]; then
    bad 'npm is not on PATH' 'it ships with Node — check the nvm install'
  elif [ -n "$pin" ] && [ "${have_npm%%.*}" != "${pin%%.*}" ]; then
    warn "npm v$have_npm, but packageManager pins npm@$pin" "fine for everything except the lockfile — regenerate it ONLY with \`corepack npm@$pin install\` (\`npx npm@…\` silently runs a different npm)"
  else
    ok "npm v$have_npm${pin:+ (packageManager pins $pin)}"
  fi
fi

# perl too: git-guard, npm-install-guard and worktree-cd-guard parse commands
# with it, and announce themselves DISABLED without it.
for tool in git gh python3 perl; do
  if command -v "$tool" >/dev/null 2>&1; then ok "$tool present"; else bad "$tool is not installed" "install $tool — the workflow assumes it"; fi
done
if command -v gitleaks >/dev/null 2>&1; then
  ok 'gitleaks present (pre-commit secret scan active)'
else
  warn 'gitleaks is not installed — commits are scanned only once they reach CI' 'install gitleaks; the hook is what stops the commit'
fi

# Three states, not two: a Node shim (`@railway/cli`) whose postinstall never
# fetched the real binary is on PATH and exits 127, which is worse than absent
# because presence is what routes an agent to it. So each tool is asked for its
# version. None is required — the MCP or fallback is the preferred route anyway.
for tool in jq psql shellcheck railway vercel corepack; do
  case "$tool" in
    jq) alt='use `node -e` or `python3 -m json.tool`'; repair='install jq' ;;
    psql) alt='use the Supabase MCP, or `node` with the repo'"'"'s `pg`'; repair='install postgresql-client' ;;
    shellcheck) alt='read the script'; repair='install shellcheck' ;;
    railway) alt='use the Railway MCP'; repair='run `npm install -g @railway/cli --foreground-scripts` (then `bin/npm-allow-scripts.sh --apply`) — the postinstall that fetches the binary did not run' ;;
    vercel) alt='use `npx vercel …` or the Vercel MCP'; repair='use `npx vercel …`, which resolves its own copy' ;;
    corepack) alt='it ships with Node'; repair='re-run the nvm install' ;;
  esac
  if ! command -v "$tool" >/dev/null 2>&1; then
    note "$tool absent — $alt"
  elif timeout 30 "$tool" --version >/dev/null 2>&1; then
    note "$tool present"
  else
    warn "$tool present on PATH but NOT RUNNABLE (\`$tool --version\` fails)" "$repair; until then, $alt"
  fi
done

# The CLI updates itself with a global `npm install`; npm 12 blocks its
# postinstall (which fetches the binary) unless allow-scripts covers it (#549).
if [ -x "$HERE/npm-allow-scripts.sh" ] && ! allow_out="$("$HERE/npm-allow-scripts.sh" 2>&1)"; then
  warn "npm allow-scripts policy does not cover @railway/cli / esbuild — the next CLI self-update leaves no binary" "$(printf '%s' "$allow_out" | sed -n 's/^  fix: //p')"
fi

# ── Dependencies ─────────────────────────────────────────────────────────────
head_ 'Dependencies'

probe="$(manifest_get doctor.resolves || true)"
if [ -n "$probe" ]; then
  if resolves "$probe"; then
    ok "dependencies resolvable$([ "$in_worktree" = 1 ] && echo ' (a worktree may resolve through the main checkout)')"
  else
    bad 'dependencies do not resolve' 'in a worktree: `~/.claude/bin/setup-worktree.sh`; in the main checkout: `~/.claude/bin/with-check-lock.sh --writer npm ci`'
  fi
fi

missing_nested=''
while IFS= read -r pair; do
  [ -n "$pair" ] || continue
  ws="${pair%%:*}"; dep="${pair##*:}"
  if [ -d "$ws" ] && ! (cd "$ws" && node -e "require.resolve('$dep')" >/dev/null 2>&1); then
    missing_nested="$missing_nested $ws/$dep"
  fi
done < <(manifest_get doctor.nestedDeps || true)
if [ -n "$missing_nested" ]; then
  bad "missing workspace deps:$missing_nested" 'TS2307 on files the branch never touched — run `~/.claude/bin/setup-worktree.sh` in a worktree, or `npm ci` in the main checkout'
elif manifest_has doctor.nestedDeps; then
  ok 'workspace deps resolvable'
fi

# Both checks read the MAIN checkout even from a worktree: every worktree
# resolves upward through its install, so either fault breaks them all at once
# and is invisible from the one it breaks.
if [ -f "$main_tree/package-lock.json" ]; then
  if git -C "$main_tree" diff --quiet -- package-lock.json 2>/dev/null; then
    ok "$where package-lock.json is clean"
  else
    bad "$where has uncommitted package-lock.json changes" "its install matches no commit — inspect with \`(cd $main_tree && git diff --stat -- package-lock.json)\`"
  fi
fi
if [ -d "$main_tree/node_modules" ] && [ -f "$main_tree/package-lock.json" ] && command -v npm >/dev/null 2>&1; then
  classified="$( (cd "$main_tree" && npm ls --depth=0 --json 2>/dev/null) | classify_npm_ls "$main_tree/package-lock.json")"
  blocking="$(grep -c '^block ' <<<"$classified" || true)"
  residue="$(grep -c '^warn ' <<<"$classified" || true)"
  if [ "${blocking:-0}" -eq 0 ] && [ "${residue:-0}" -eq 0 ]; then
    ok "$where install matches its lockfile"
  elif [ "${blocking:-0}" -eq 0 ]; then
    warn "$where carries $residue extraneous OPTIONAL package(s): $(sed -n 's/^warn \([^ ]*\) .*/\1/p' <<<"$classified" | paste -sd' ' -)" 'nothing to do — npm places other platforms'"'"' optional fallbacks and `npm ci` leaves them'
  else
    bad "$where install has $blocking extraneous/invalid package(s): $(sed -n 's/^block \([^ ]*\) .*/\1/p' <<<"$classified" | paste -sd' ' -)" "run \`(cd $main_tree && ~/.claude/bin/with-check-lock.sh --writer npm ci)\`"
  fi
fi

if [ -f prisma/schema.prisma ] || [ -d prisma/schema ]; then
  client=""
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if [ -e "$c" ]; then client="$c"; break; fi
  done < <(manifest_get doctor.prismaClient || printf 'node_modules/.prisma/client/index.d.ts\n%s\n' "$main_tree/node_modules/.prisma/client/index.d.ts")
  if [ -z "$client" ]; then
    bad 'no generated Prisma client' 'run `npx prisma generate` (also after merging any schema change)'
  elif [ -n "$(find prisma -name '*.prisma' -newer "$client" 2>/dev/null | head -1)" ]; then
    warn 'the generated Prisma client is older than the schema' 'run `npx prisma generate` — a stale client produces type and lint errors that read as code bugs'
  else
    ok 'Prisma client generated and current'
  fi
fi

# ── Environment ──────────────────────────────────────────────────────────────
head_ 'Environment'

while IFS= read -r spec; do
  [ -n "$spec" ] || continue
  f="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["path"])' "$spec" 2>/dev/null)" || continue
  fix="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("fix","see the repo docs"))' "$spec" 2>/dev/null)"
  if [ -f "$f" ]; then
    ok "$f present"
  elif [ "$f" = .env ] && [ "$in_worktree" = 1 ]; then
    note 'no root .env — correct in a worktree, it is withheld on purpose'
  else
    warn "$f missing" "$fix"
  fi
done < <(manifest_get doctor.envFiles || true)

if [ -n "${DATABASE_URL:-}" ]; then
  warn 'DATABASE_URL is exported in this shell' 'a bare DATABASE_URL pins every dotenv-based seed or migration to it — export it namespaced and opt in per command'
else
  ok 'DATABASE_URL not exported (opt in per command)'
fi

# An ambient production URL must connect as a role that cannot read health data
# (`doctor.ambientProd` in the manifest). A shell that holds the owner role's URL
# hands every script and prompt-injected command a path to the whole database.
# Judged by what the server says about the connecting role, never by the URL's
# text; the URL reaches psql only, never this output.
amb_table="$(manifest_get doctor.ambientProd.healthTable || true)"
if [ -n "$amb_table" ]; then
  if ! printf '%s' "$amb_table" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
    bad "doctor.ambientProd.healthTable is not a table name: $amb_table" 'use a bare table name, e.g. vital_readings'
  else
    amb_checked=0
    while IFS= read -r amb_var; do
      [ -n "$amb_var" ] || continue
      amb_url="${!amb_var:-}"
      [ -n "$amb_url" ] || continue
      amb_checked=$((amb_checked + 1))
      if ! command -v psql >/dev/null 2>&1; then
        note "$amb_var is set but psql is missing — role not checked"
        continue
      fi
      amb_row="$(PGCONNECT_TIMEOUT=8 timeout 20 psql "$amb_url" -X -At -F '|' -c \
        "select current_user, coalesce((select rolbypassrls from pg_roles where rolname = current_user), false), has_table_privilege(current_user, '$amb_table', 'SELECT')" 2>/dev/null || true)"
      amb_user="${amb_row%%|*}"; amb_rest="${amb_row#*|}"
      amb_bypass="${amb_rest%%|*}"; amb_select="${amb_rest#*|}"
      if [ -z "$amb_row" ] || [ "$amb_rest" = "$amb_row" ]; then
        note "$amb_var did not answer — role not checked"
      elif [ "$amb_user" = postgres ] || { [ "$amb_bypass" = t ] && [ "$amb_select" = t ]; }; then
        bad "$amb_var connects as $amb_user and can read $amb_table" 'export the read-only URL to agents; fetch the owner URL for one command with `~/.claude/bin/prod-db-url.sh --writer`, and add the name to credentials.retired'
      elif [ "$amb_select" = t ]; then
        bad "$amb_var connects as $amb_user and can read $amb_table" 'ambient production access must not read health data — use a role without SELECT on it'
      else
        ok "$amb_var connects as $amb_user, which cannot read $amb_table"
      fi
    done < <(manifest_get doctor.ambientProd.vars || true)
    [ "$amb_checked" -gt 0 ] || ok 'no ambient production database URL in this shell'
  fi
fi

# NODE_AUTH_TOKEN is judged by what the registry does with it, not by where it
# came from: one GET for a @garrettmakesitllc package. The token travels on
# curl's stdin config, so it never reaches argv or this output.
# DOCTOR_PACKAGES_PROBE_URL points the probe at a local server in the self-test.
if [ -f .npmrc ] && grep -q NODE_AUTH_TOKEN .npmrc; then
  # A token the shell does not hold yet may sit in a file a login shell sources
  # or in the repo's own <stateDir>/agent.env; the same files npm-install-guard.sh
  # reads. Presence is a name-only grep and the value is read into a variable,
  # never printed.
  tok="${NODE_AUTH_TOKEN:-}"; tok_src='NODE_AUTH_TOKEN'
  if [ -z "$tok" ]; then
    tok_state="$(manifest_get stateDir || true)"
    [ -n "$tok_state" ] && tok_state="$(manifest_path_expand "$tok_state")"
    for tok_file in "$HOME/.config/secrets/gmi.env" ${tok_state:+"$tok_state/agent.env"}; do
      [ -f "$tok_file" ] && grep -Eq "^(export )?NODE_AUTH_TOKEN=['\"]?[^'\"[:space:]]" "$tok_file" 2>/dev/null || continue
      tok="$(sed -n 's/^export NODE_AUTH_TOKEN=//p; s/^NODE_AUTH_TOKEN=//p' "$tok_file" | tail -1)"
      tok="${tok%\'}"; tok="${tok#\'}"; tok="${tok%\"}"; tok="${tok#\"}"
      tok_src="NODE_AUTH_TOKEN from ${tok_file/#$HOME/\~}"
      [ -n "$tok" ] && break
    done
  fi
  if [ -z "$tok" ]; then
    warn 'NODE_AUTH_TOKEN is unset and no token file exports one — `npm ci` exits 0 having silently omitted every auth-gated package' 'export a token that can read @garrettmakesitllc packages (e.g. `. ~/.config/secrets/gmi.env`, or the repo'"'"'s `<stateDir>/agent.env`)'
  else
    probe_url="${DOCTOR_PACKAGES_PROBE_URL:-https://npm.pkg.github.com/@garrettmakesitllc%2fpatterns}"
    pkg_status="$(printf 'header = "Authorization: Bearer %s"\n' "$tok" \
      | curl -s -o /dev/null -w '%{http_code}' --max-time 8 -K - "$probe_url" 2>/dev/null)" || pkg_status=''
    case "$pkg_status" in
      200) ok "$tok_src reads @garrettmakesitllc packages (registry answered 200)" ;;
      401|403) warn "$tok_src is rejected by the GitHub Packages registry (HTTP $pkg_status) — \`npm ci\` would exit 0 with every auth-gated package missing" 'export a token with read:packages that has not expired or been revoked; the source does not matter, the registry GET does' ;;
      *) note "$tok_src set, but the registry check was inconclusive (HTTP ${pkg_status:-none})" ;;
    esac
  fi
fi

state_dir="$(manifest_get stateDir || true)"
if [ -n "$state_dir" ]; then
  state_dir="$(manifest_path_expand "$state_dir")"
  if [ -f "$state_dir/agent.env" ]; then
    ok "agent shell credentials built ($state_dir/agent.env)"
  else
    warn 'agent shell credentials not built' '`~/.claude/bin/agent-env-build.sh` (and `~/.claude/bin/ops-pull.sh` first, if the repo uses the OPS channel)'
  fi
fi

# ── Machine ──────────────────────────────────────────────────────────────────
head_ 'Machine'

mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
mem_gb=$((mem_kb / 1024 / 1024))
if [ "$mem_gb" -ge 16 ]; then
  ok "${mem_gb} GB RAM visible"
elif [ "$mem_gb" -gt 0 ]; then
  warn "${mem_gb} GB RAM visible — checks are memory-bound" 'on WSL2 this is half the host RAM unless ~/.wslconfig sets memory='
fi
if command -v flock >/dev/null 2>&1; then
  ok 'flock present (~/.claude/bin/with-check-lock.sh can bound concurrent checks)'
else
  warn 'no flock — with-check-lock.sh runs every check UNBOUNDED' 'install util-linux; concurrent checks OOM-kill each other'
fi

# The upload-post MCP gets its header from bin/upload-post-headers.sh at connect
# time. A registration with a static `${UPLOAD_POST_API_KEY}` header sends an
# empty key from a headless session. The helper's output is the secret.
upload_post_reg="$(python3 -c 'import json,os; s=json.load(open(os.path.expanduser("~/.claude.json"))).get("mcpServers",{}).get("upload-post"); print("" if s is None else "helper" if "headersHelper" in s else "static")' 2>/dev/null)"
if [ "$upload_post_reg" = static ]; then
  warn 'the upload-post MCP is registered with a static header, which a headless session sends empty' 're-run bootstrap.sh to register it with bin/upload-post-headers.sh'
elif [ "$upload_post_reg" = helper ]; then
  if "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/upload-post-headers.sh" >/dev/null 2>&1; then
    ok 'upload-post MCP: its headers helper finds a key'
  else
    warn 'the upload-post MCP is registered but no UPLOAD_POST_API_KEY can be found' 'put it in ~/.config/secrets/upload-post.env (integrations.md, "API-key HTTP MCPs")'
  fi
fi

# The Playwright MCP launches one exact Chromium build per release, so a release
# that moved on leaves every browser tool failing until that build is installed.
# Exit 2 is "cannot tell" (no such MCP, or npx has not fetched it): no line.
pw_out="$("$HERE/playwright-mcp-browser.sh" 2>/dev/null)"
case $? in
  0) ok "Playwright MCP: $pw_out" ;;
  1) warn "Playwright MCP cannot launch a browser: $(sed -n 1p <<<"$pw_out")" "\`$(tail -n 1 <<<"$pw_out")\`" ;;
esac

hooks_path="$(git config core.hooksPath 2>/dev/null || true)"
hooks_rel="$(hooks_path_relative_fix "$ROOT" "$main_tree")"
if [ -n "$hooks_rel" ]; then
  bad "core.hooksPath is absolute ($hooks_path) — every worktree runs the main checkout's hooks, not its own" "git -C $main_tree config core.hooksPath $hooks_rel"
elif [ -n "$hooks_path" ]; then
  if [ -d "$ROOT/$hooks_path" ] || [ -d "$hooks_path" ]; then
    ok "git hooks active ($hooks_path)"
  else
    bad "git hooks are not installed ($hooks_path is missing) — commits skip every hook" 'run `npm run prepare` (in a worktree: `~/.claude/bin/setup-worktree.sh`)'
  fi
fi

# ── Repo checks ──────────────────────────────────────────────────────────────
checks="$(manifest_get doctor.checks || true)"
if [ -n "$checks" ]; then
  head_ 'Repo checks'
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    fields="$(python3 -c '
import json, sys
c = json.loads(sys.argv[1])
print(c.get("name", c.get("run", "")))
print(c.get("run", "false"))
print(c.get("fix", "see the repo docs"))
print(c.get("severity", "block"))' "$spec" 2>/dev/null)" || continue
    cname="$(sed -n 1p <<<"$fields")"; crun="$(sed -n 2p <<<"$fields")"
    cfix="$(sed -n 3p <<<"$fields")"; csev="$(sed -n 4p <<<"$fields")"
    if sh -c "$crun" >/dev/null 2>&1; then
      ok "$cname"
    elif [ "$csev" = warn ]; then
      warn "$cname" "$cfix"
    else
      bad "$cname" "$cfix"
    fi
  done <<<"$checks"
fi

# ── Verdict ──────────────────────────────────────────────────────────────────
printf '\n'
if [ "$fails" -eq 0 ] && [ "$warns" -eq 0 ]; then
  printf '\033[32mThis box is set up.\033[0m\n'
elif [ "$fails" -eq 0 ]; then
  printf '\033[33m%s warning(s), nothing blocking.\033[0m You can work; read the arrows above.\n' "$warns"
else
  printf '\033[31m%s blocking problem(s)\033[0m and %s warning(s). Fix the ✗ lines first.\n' "$fails" "$warns"
fi
[ "$fails" -eq 0 ]
