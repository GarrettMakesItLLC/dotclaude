#!/usr/bin/env bash
# Self-test for bin/lib/railway.sh's GraphQL route against a stub endpoint:
# a project token is accepted only on `Project-Access-Token`, an account token
# only on `Authorization: Bearer`; when both are refused the caller gets no
# output, rc 1 and a one-line stderr reason that never carries the token.
#   bash bin/railway.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
SRV=""
trap '[ -n "$SRV" ] && kill "$SRV" 2>/dev/null; rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

command -v python3 >/dev/null || { echo "skip: python3 missing"; exit 0; }

cat >"$TMP/stub.py" <<'PY'
import http.server, json, sys

PROJECT_TOKEN, ACCOUNT_TOKEN = "proj-tok", "acct-tok"

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        ok = (self.headers.get("Project-Access-Token") == PROJECT_TOKEN
              or self.headers.get("Authorization") == f"Bearer {ACCOUNT_TOKEN}")
        if not ok:
            out = {"errors": [{"message": "Project Token not found"}], "data": None}
        elif "project(id" in body["query"]:
            out = {"data": {"project": {
                "environments": {"edges": [{"node": {"id": "e1", "name": "production"}}]},
                "services": {"edges": [{"node": {"id": "s1", "name": "server"}}]}}}}
        else:
            out = {"data": {"variables": {"DIRECT_URL": "postgres://x"}}}
        raw = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = http.server.HTTPServer(("127.0.0.1", 0), H)
print(srv.server_address[1], flush=True)
srv.serve_forever()
PY
python3 "$TMP/stub.py" >"$TMP/port" 2>/dev/null &
SRV=$!
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
[ -s "$TMP/port" ] || { echo "FAIL: stub endpoint did not start"; exit 1; }

# No `railway` CLI fallback: an empty PATH dir for it, python3 resolved first.
PY3="$(command -v python3)"
mkdir -p "$TMP/bin"; ln -s "$PY3" "$TMP/bin/python3"
PORT="$(cat "$TMP/port")"
export RAILWAY_API_URL="http://127.0.0.1:$PORT/graphql" RAILWAY_TIMEOUT=5
unset BASH_ENV RAILWAY_API_TOKEN

# shellcheck source=lib/railway.sh
. "$HERE/lib/railway.sh"
run() { # <token> -> OUT, ERR, RC
  OUT="$(PATH="$TMP/bin:$(dirname "$(command -v timeout)")" RAILWAY_TOKEN="$1" railway_kv server production proj-id 2>"$TMP/err")"; RC=$?
  ERR="$(cat "$TMP/err")"
}

run proj-tok
[ "$RC" = 0 ] && [ "$OUT" = "DIRECT_URL=postgres://x" ] && ok "project token works on Project-Access-Token" || bad "project: rc=$RC out=$OUT err=$ERR"

run acct-tok
[ "$RC" = 0 ] && [ "$OUT" = "DIRECT_URL=postgres://x" ] && ok "account token falls back to Bearer" || bad "account: rc=$RC out=$OUT err=$ERR"

run wrong-tok
if [ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(wc -l <<<"$ERR")" = 1 ] \
   && grep -q 'Project Token not found' <<<"$ERR" && ! grep -q 'wrong-tok' <<<"$ERR"; then
  ok "both rejected: rc 1, one-line stderr reason, no token"
else
  bad "rejected: rc=$RC out=$OUT err=$ERR"
fi

exit "$fail"
