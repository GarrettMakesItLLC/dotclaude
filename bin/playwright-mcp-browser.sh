#!/usr/bin/env bash
# Whether the browser build the registered Playwright MCP launches is installed.
#
#   playwright-mcp-browser.sh             # check only, offline
#   playwright-mcp-browser.sh --install   # install it (downloads; idempotent)
#
# Each @playwright/mcp release launches one exact Chromium revision, the one its
# own playwright-core names in browsers.json. `npx playwright install chromium`
# installs the revision of a DIFFERENT package, the stable `playwright`, so it
# leaves the MCP failing every call with `Browser "chrome-for-testing" is not
# installed`. The install therefore goes through the MCP package itself, under
# the spec it is registered with in ~/.claude.json.
#
# Exit: 0 installed; 1 missing (stdout names the build, the last line is the
# fix); 2 cannot tell: not registered through npx, or npx has not fetched it yet.
# With --install, the installer's own status.
set -uo pipefail

DEFAULT_SPEC='@playwright/mcp@latest'

spec="$(python3 - <<'PY' 2>/dev/null
import json, os
servers = json.load(open(os.path.expanduser("~/.claude.json"))).get("mcpServers", {})
for arg in servers.get("playwright", {}).get("args", []):
    if arg == "@playwright/mcp" or arg.startswith("@playwright/mcp@"):
        print(arg)
        break
PY
)"

case "${1:-}" in
  --install)
    # Away from any project, whose own packages or npm pin npx would prefer.
    cd / || exit 1
    exec npx -y "${spec:-$DEFAULT_SPEC}" install-browser chrome-for-testing
    ;;
  '') ;;
  *) echo "usage: playwright-mcp-browser.sh [--install]" >&2; exit 64 ;;
esac

[ -n "$spec" ] || { echo "the playwright MCP is not registered through npx in ~/.claude.json"; exit 2; }

# npx keeps one directory per spec and records the spec in its package.json.
SPEC="$spec" python3 - <<'PY'
import glob, json, os, sys

spec = os.environ["SPEC"]
npm_cache = os.environ.get("npm_config_cache") or os.path.expanduser("~/.npm")
mac = sys.platform == "darwin"
browsers = os.environ.get("PLAYWRIGHT_BROWSERS_PATH") or os.path.expanduser(
    "~/Library/Caches/ms-playwright" if mac else "~/.cache/ms-playwright")

for manifest in glob.glob(os.path.join(npm_cache, "_npx", "*", "package.json")):
    try:
        if spec not in json.load(open(manifest)).get("_npx", {}).get("packages", []):
            continue
        core = os.path.join(os.path.dirname(manifest), "node_modules", "playwright-core", "browsers.json")
        revision = next(b["revision"] for b in json.load(open(core))["browsers"] if b["name"] == "chromium")
    except Exception:
        continue
    build = os.path.join(browsers, f"chromium-{revision}")
    # Playwright writes the marker last, so a half-unpacked build does not pass.
    if os.path.exists(os.path.join(build, "INSTALLATION_COMPLETE")):
        print(f"{spec} launches chromium-{revision}, which is installed")
        sys.exit(0)
    print(f"{spec} launches chromium-{revision}, which is not installed in {browsers}")
    print("~/.claude/bin/playwright-mcp-browser.sh --install")
    sys.exit(1)

print(f"npx has not fetched {spec} yet, so its browser build is unknown")
sys.exit(2)
PY
