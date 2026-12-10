#!/usr/bin/env bash
# upload-post-headers.sh — the `headersHelper` of the upload-post MCP: prints the
# Authorization header as JSON for Claude Code to read at connect time.
#
# A `${UPLOAD_POST_API_KEY}` header expands from the environment Claude was
# launched with, and a headless launch has no shell profile, so it sends an empty
# key. This reads the key from the environment, else from the env files that
# hold it. The output IS the secret: redirect it when checking by hand
# (`upload-post-headers.sh >/dev/null && echo found`).
set -uo pipefail

key="${UPLOAD_POST_API_KEY:-}"
for f in "$HOME"/.config/secrets/*.env "$HOME"/.musclebuddy/ops.env; do
  [ -z "$key" ] || break
  [ -f "$f" ] || continue
  key="$(sed -n 's/^\(export \)\{0,1\}UPLOAD_POST_API_KEY=//p' "$f" | tail -1)"
  key="${key#[\"\']}"
  key="${key%[\"\']}"
done

case "$key" in
  '' | *[!A-Za-z0-9._~+/=_-]*)
    echo "upload-post-headers: no usable UPLOAD_POST_API_KEY in the environment, ~/.config/secrets/*.env or ~/.musclebuddy/ops.env" >&2
    exit 1
    ;;
esac
printf '{"Authorization":"ApiKey %s"}\n' "$key"
