#!/usr/bin/env bash
# Self-test for credential-output-guard.sh. Feeds PostToolUse Bash results
# through the hook and asserts on the JSON it prints: credential-shaped output
# is redacted and reported, everything else passes through with no output.
#
# Every credential below is FAKE: built from repeated filler at runtime, so no
# string in this file is a usable (or scanner-tripping) secret.
#   bash hooks/credential-output-guard.test.sh
set -uo pipefail
unset BASH_ENV # it would override the variables set below

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/credential-output-guard.sh"
FAIL_MARKER="$(mktemp)"
trap 'rm -f "$FAIL_MARKER"' EXIT
fail() { echo "FAIL: $1"; echo x >>"$FAIL_MARKER"; }

rep() { printf "%${2}s" '' | tr ' ' "$1"; }
FAKE_PW="Fake$(rep Q 16)"
FAKE_GH="ghp_$(rep A 36)"
FAKE_ANT="sk-ant-api03-$(rep B 40)"
FAKE_STRIPE="sk_live_$(rep C 24)"
FAKE_GOOGLE="AIza$(rep D 35)"
FAKE_PAT="github_pat_$(rep E 30)"
FAKE_SBP="sbp_$(rep a 40)"
FAKE_AWS="AKIA$(rep F 16)"
FAKE_VAL="fakevalue$(rep G 20)"

# An isolated HOME with a synthetic secrets file, so the guard's live-value
# lookup never touches the real one. FAKE_LIVE is deliberately fixture-shaped
# (all-lowercase words), so only the live-value match can flag it.
FAKE_HOME="$(mktemp -d)"
trap 'rm -f "$FAIL_MARKER"; rm -rf "$FAKE_HOME"' EXIT
FAKE_LIVE="live-secret-words"
mkdir -p "$FAKE_HOME/.config/secrets"
printf 'NODE_AUTH_TOKEN=%s\nALIAS_DATABASE_URL=DATABASE_URL\n' "$FAKE_LIVE" >"$FAKE_HOME/.config/secrets/fake.env"
# A live secret-named variable whose value is itself a variable NAME (#484, #494).
export ALIAS_DIRECT_URL=DIRECT_URL
export HOME="$FAKE_HOME"

# run <stdout> [stderr] — prints the hook's JSON (empty when it passes).
run() {
  python3 -c '
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": "some-command --flag"},
  "tool_response": {"stdout": sys.argv[1], "stderr": sys.argv[2], "interrupted": False, "isImage": False}}))
' "$1" "${2:-}" | "$GUARD"
}
field() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

# must_redact <label> <stdout> <leaked-substring> <expected-in-report>
must_redact() {
  local out
  out="$(run "$2")"
  if [ -z "$out" ]; then fail "$1: no report"; return; fi
  local stdout ctx sys
  stdout="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["stdout"]' <<<"$out")"
  ctx="$(field 'd["hookSpecificOutput"]["additionalContext"]' <<<"$out")"
  sys="$(field 'd["systemMessage"]' <<<"$out")"
  grep -qF -- "$3" <<<"$stdout" && fail "$1: value survived redaction"
  grep -qF -- "$3" <<<"$ctx$sys" && fail "$1: value repeated in the warning"
  grep -qF -- "<redacted>" <<<"$stdout" || fail "$1: no <redacted> marker"
  grep -qF -- "$4" <<<"$ctx" || fail "$1: report does not name '$4': $ctx"
  grep -q 'CREDENTIAL LEAK' <<<"$sys" || fail "$1: no loud systemMessage"
}
must_pass() {
  local out
  out="$(run "$2")"
  [ -z "$out" ] || fail "$1: flagged clean output: $out"
}

must_redact "postgres URL" "postgresql://postgres.abc:${FAKE_PW}@aws-0-us-east-1.pooler.supabase.com:5432/postgres" "$FAKE_PW" "postgresql password for postgres.abc@aws-0-us-east-1.pooler.supabase.com"
must_redact "postgres scheme" "DATABASE: postgres://u:${FAKE_PW}@db.example.internal/x" "$FAKE_PW" "postgres password"
must_redact "GitHub token" "token: $FAKE_GH" "$FAKE_GH" "a GitHub token"
must_redact "Anthropic key" "$FAKE_ANT" "$FAKE_ANT" "an Anthropic API key"
must_redact "Stripe key" "$FAKE_STRIPE" "$FAKE_STRIPE" "a Stripe live key"
must_redact "Google key" "key=$FAKE_GOOGLE" "$FAKE_GOOGLE" "a Google API key"
must_redact "fine-grained PAT" "$FAKE_PAT" "$FAKE_PAT" "fine-grained"
must_redact "Supabase PAT" "$FAKE_SBP" "$FAKE_SBP" "Supabase access token"
must_redact "AWS key id" "$FAKE_AWS" "$FAKE_AWS" "AWS access key id"
must_redact "KEY=value line" "$(printf 'PORT=3000\nNODE_AUTH_TOKEN=%s\nNEXT_PUBLIC_X=1' "$FAKE_VAL")" "$FAKE_VAL" "the value of NODE_AUTH_TOKEN"
must_redact "export line" "export STRIPE_SECRET_KEY='$FAKE_VAL'" "$FAKE_VAL" "the value of STRIPE_SECRET_KEY"
must_redact "railway --kv" "RESEND_API_KEY=$FAKE_VAL" "$FAKE_VAL" "RESEND_API_KEY"
must_redact "JSON pair" "{\"SUPABASE_SERVICE_ROLE_KEY\": \"$FAKE_VAL\", \"PORT\": \"3000\"}" "$FAKE_VAL" "SUPABASE_SERVICE_ROLE_KEY"

# A value equal to a live credential is reported even when fixture-shaped.
must_redact "live value from a secrets file" "NODE_AUTH_TOKEN=$FAKE_LIVE" "$FAKE_LIVE" "the value of NODE_AUTH_TOKEN"

# Other lines and fields survive, and stderr is scanned too.
out="$(run "$(printf 'line one\nNODE_AUTH_TOKEN=%s\nline three' "$FAKE_VAL")" "err: $FAKE_GH")"
so="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["stdout"]' <<<"$out")"
se="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["stderr"]' <<<"$out")"
im="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["isImage"]' <<<"$out")"
grep -q '^line one$' <<<"$so" && grep -q '^line three$' <<<"$so" || fail "surrounding lines lost: $so"
grep -qF "$FAKE_GH" <<<"$se" && fail "stderr not redacted"
[ "$im" = False ] || fail "the tool's other fields were not carried over: isImage=$im"

# Clean output, name-only listings, redacted forms and placeholders pass untouched.
must_pass "plain output" "added 412 packages in 9s"
must_pass "name-only listing" "$(printf 'export NODE_AUTH_TOKEN=\nexport GITHUB_TOKEN=')"
must_pass "sed-redacted env" "$(printf 'NODE_AUTH_TOKEN=<redacted>\nDATABASE_URL=<redacted>')"
must_pass "redacted URL" "postgresql://postgres.abc:<redacted>@host:5432/postgres"
must_pass "URL without password" "postgresql://localhost:5432/dev"
must_pass "expansion in a script" 'NODE_AUTH_TOKEN=$(gh auth token) npm ci'
must_pass "placeholder" "API_KEY=your-api-key-here"
must_pass "short value" "TOKEN_TTL=3600"
must_pass "code" 'GITHUB_TOKEN=process.env.GITHUB_TOKEN ?? ""'
must_pass "non-secret name" "NEXT_PUBLIC_SITE_URL=https://example.org/some/long/path"
must_pass "prefix only" "ghp_"
# Fixtures and sentinels in source code are not credentials (#505).
must_pass "fixture ghp_good" "export NODE_AUTH_TOKEN=ghp_good"
must_pass "fixture ghp_bad" "NODE_AUTH_TOKEN=ghp_bad"
must_pass "sentinel" "token='inline-expansion'"
must_pass "sentinel unquoted" "token=inline-expansion"
# A name-mapping file (a repo config) holds variable NAMES, not values (#496).
must_pass "name mapping JSON" '{"credentials": {"namespaced": {"RT_DATABASE_URL": "DATABASE_URL", "RT_DIRECT_URL": "DIRECT_URL"}}}'
must_pass "name mapping env" "$(printf 'RT_DATABASE_URL=DATABASE_URL\nSERVICE_TOKEN=GITHUB_TOKEN_VALUE')"

# A JOSE header is shared by every token of one algorithm, so a committed
# placeholder JWT is not a fragment of a stored one (#641). The stored token's
# payload still is.
b64url() { python3 -c 'import base64,sys; print(base64.urlsafe_b64encode(sys.argv[1].encode()).decode().rstrip("="))' "$1"; }
JOSE="$(b64url '{"alg":"HS256","typ":"JWT"}')"
STORED_PAYLOAD="$(b64url '{"role":"stored-fixture-role"}')"
printf 'SERVICE_ROLE_KEY=%s.%s.%s\n' "$JOSE" "$STORED_PAYLOAD" "SigAAAAAAAAAAAAAAAA" >"$FAKE_HOME/.config/secrets/jwt.env"
must_pass "placeholder JWT sharing a header (#641)" "VITE_SUPABASE_ANON_KEY: $JOSE.$(b64url '{"role":"anon-placeholder"}').c2ln"
must_redact "stored JWT payload fragment (#641)" "payload $STORED_PAYLOAD" "$STORED_PAYLOAD" "a fragment of a stored secret"
rm -f "$FAKE_HOME/.config/secrets/jwt.env"

# An event-name constant under a credential-looking name (#638).
must_pass "Java event constant (#638)" 'private static final String EVENT_TOKEN_ERROR = "registrationError";'
must_redact "generated value under an EVENT_ name (#638)" "EVENT_TOKEN_ERROR = \"$FAKE_VAL\"" "$FAKE_VAL" "the value of EVENT_TOKEN_ERROR"
must_redact "camelCase value under a token name (#638)" 'API_TOKEN = "registrationError"' "registrationError" "the value of API_TOKEN"

# A Sentry DSN for org 0 / project 0 is a placeholder; a real org's is not (#638).
DSN_KEY="abcdef0123456789abcdef0123456789"
must_pass "zero-project DSN (#638)" "VITE_SENTRY_DSN=https://${DSN_KEY}@o0.ingest.sentry.io/0"
must_redact "real-org DSN (#638)" "VITE_SENTRY_DSN=https://${DSN_KEY}@o4501.ingest.sentry.io/4502" "$DSN_KEY" "VITE_SENTRY_DSN"

# A dict repr / object literal pairs a quoted value with its key anywhere on a
# line (#478): an App Store Connect attributes dict printed with `print(a)`.
must_redact "Python dict repr" "{'contactEmail': 'r@example.org', 'demoAccountName': 'reviewer', 'demoAccountPassword': '$FAKE_VAL', 'demoAccountRequired': True}" "$FAKE_VAL" "the value of demoAccountPassword"
must_redact "JS object literal" "const login = { user: 'r', password: \"$FAKE_VAL\" };" "$FAKE_VAL" "the value of password"
must_pass "dict repr, non-secret keys" "{'contactEmail': 'r@example.org', 'demoAccountRequired': True}"
must_pass "dict repr, placeholder" "{'demoAccountPassword': 'your-password-here'}"
# #478's false positive: a name mapping in a repo manifest.
must_pass "repo.json name mapping" '{"MB_PROD_DATABASE_URL": "DATABASE_URL", "MB_PROD_DIRECT_URL": "DIRECT_URL"}'
# A JSON response cut mid-value still prints the secret's prefix (#479).
must_redact "truncated jwt_secret" "{\"db_schema\":\"public\",\"jwt_secret\":\"$FAKE_VAL" "$FAKE_VAL" "the value of jwt_secret"
must_redact "smtp_pass" "{\"smtp_pass\":\"$FAKE_VAL\",\"smtp_port\":\"587\"}" "$FAKE_VAL" "the value of smtp_pass"
# A short hex digest fingerprint is not a secret (#479).
must_pass "hex fingerprint" '{"external_apple_secret":"3f9a1c2b7d4e"}'
must_pass "pass-through name" '{"bypass_cache":"enabled-for-all-routes"}'
# The same map when a live variable or a secrets-file entry holds that name as
# its value: a name is never a credential (#481, #483, #484, #487, #494).
must_pass "name mapping vs live names" '{"ADVOS_DATABASE_URL": "DATABASE_URL", "ADVOS_DIRECT_URL": "DIRECT_URL"}'
must_pass "name mapping env vs live names" "$(printf 'X_DATABASE_URL=DATABASE_URL\nX_DIRECT_URL=DIRECT_URL')"

# A URL to a host reserved for testing is a fixture (#481), unless its password
# is a live credential.
must_pass "example.com fixture URL" "postgresql://postgres.sandboxref:${FAKE_PW}@pooler.example.com:6543/postgres"
must_pass ".test fixture URL" "redis://default:${FAKE_PW}@cache.test:6379"
must_pass ".invalid fixture URL" "postgres://u:${FAKE_PW}@db.internal.invalid/x"
must_pass "localhost fixture URL" "postgresql://user:${FAKE_PW}@localhost:5432/test"
must_pass "127.0.0.1 fixture URL" "postgresql://user:${FAKE_PW}@127.0.0.1:5432/test"
must_pass ".localhost fixture URL" "redis://default:${FAKE_PW}@cache.localhost:6379"
must_pass "template-expression host" 'postgresql://user:'"${FAKE_PW}"'@${POOLER}:6543/postgres'
must_pass "bracketed ref and region placeholders" 'postgresql://postgres.[PROJECT_REF]:'"${FAKE_PW}"'@aws-1-[REGION].pooler.supabase.com:5432/postgres'
must_pass "bracketed password placeholder" 'postgresql://postgres:[YOUR-PASSWORD]@db.abcdefghijklmnop.supabase.co:5432/postgres'
must_redact "live password on a template host" "postgresql://u:${FAKE_LIVE}@\${POOLER}/x" "$FAKE_LIVE" "postgresql password"
must_redact "live password on localhost" "postgresql://u:${FAKE_LIVE}@localhost/x" "$FAKE_LIVE" "postgresql password"
must_redact "live password on a fixture host" "postgresql://u:${FAKE_LIVE}@db.example.com/x" "$FAKE_LIVE" "postgresql password"
must_redact "example-ish real host" "postgresql://u:${FAKE_PW}@example.com.attacker.net/x" "$FAKE_PW" "postgresql password"

# Private-key bodies. FAKE_* bodies are a key's fixed DER prefix (structure, not
# key material) followed by filler.
B64LINE="$(rep A 64)"
FAKE_EC_BODY="MIGTAgEAMBMGByqGSM49$(rep B 44)"
FAKE_RSA_BODY="MIIEvQIBADANBgkqhkiG9w0BAQEFAASC$(rep C 32)"
must_redact "PEM block" "$(printf 'APPLE_KEY=-----BEGIN PRIVATE KEY-----\n%s\n%s\nQUJD\n-----END PRIVATE KEY-----\nnext' "$FAKE_RSA_BODY" "$B64LINE")" "$B64LINE" "a private key"
out="$(run "$(printf -- '-----BEGIN EC PRIVATE KEY-----\n%s\nQUJDRA==\n-----END EC PRIVATE KEY-----\nafter the key' "$B64LINE")")"
so="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["stdout"]' <<<"$out")"
grep -q 'QUJDRA==' <<<"$so" && fail "a key's short last line survived"
grep -q '^after the key$' <<<"$so" || fail "the line after the key was lost: $so"
# The header was grep'd away (#478): bare body lines, the first with the prefix.
must_redact "header-less EC body" "$(printf '%s\n%s\n%s' "$FAKE_EC_BODY" "$B64LINE" "$B64LINE")" "$B64LINE" "a private key"
must_redact "header-less RSA body" "$FAKE_RSA_BODY" "$FAKE_RSA_BODY" "a private key"
must_redact "SEC1 P-384 body" "MIGkAgEBBDB$(rep G 53)" "$(rep G 53)" "a private key"
must_redact "openssh body" "b3BlbnNzaC1rZXktdjE$(rep D 50)" "$(rep D 50)" "a private key"
# A sourced `railway variables --kv` dump (#509): bash echoes each line of a
# multi-line PEM value as a command it could not find.
must_redact "sourced PEM value" "$(printf '/tmp/kv.env: line 7: PRIVATE: command not found\n/tmp/kv.env: line 8: %s: command not found\n/tmp/kv.env: line 9: %s: command not found\n/tmp/kv.env: line 10: -----END: command not found' "$FAKE_EC_BODY" "$B64LINE")" "$B64LINE" "a private key"
out="$(run "" "$(printf '/tmp/kv.env: line 8: %s: command not found\n/tmp/kv.env: line 9: %s: No such file or directory' "$FAKE_EC_BODY" "$B64LINE")")"
se="$(field 'd["hookSpecificOutput"]["updatedToolOutput"]["stderr"]' <<<"$out" 2>/dev/null)"
[ -n "$se" ] && ! grep -qF "$B64LINE" <<<"$se" || fail "a sourced PEM value on stderr was not redacted: ${se:-no report}"
# A JSON one-liner with escaped newlines (a service-account file).
must_redact "PEM in JSON" "{\"private_key\": \"-----BEGIN PRIVATE KEY-----\\\\n${B64LINE}\\\\n-----END PRIVATE KEY-----\\\\n\"}" "$B64LINE" "a private key"
# A header alone is prose, not a key; certificates and public keys are public.
must_pass "PEM header in prose" "detect the \`-----BEGIN PRIVATE KEY-----\` header, then the body"
must_pass "certificate body" "$(printf -- '-----BEGIN CERTIFICATE-----\nMIIC+TCCAeGgAwIBAgIU%s\n-----END CERTIFICATE-----' "$(rep E 40)")"
must_pass "public key body" "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIB$(rep F 40)"
must_pass "long hash" "sha256 $(rep 0 64) package.tgz"

# Value shape, not name (#547, #548, #552, #554, #555): source constants that
# NAME a credential but hold a path, a public endpoint or an identifier.
must_pass "TOKEN_PATH url path (#547)" "export const ADVENTUREOS_TOKEN_PATH = '/oauth/token';"
must_pass "TOKEN_PATH in a diff (#547)" "+export const ADVENTUREOS_TOKEN_PATH = '/api/v1/partner/oauth/token'"
must_pass "FCM_TOKEN_URL public endpoint (#548)" "const FCM_TOKEN_URL = 'https://oauth2.googleapis.com/token';"
must_pass "token_uri in a service account shape (#548)" "const TOKEN_URL = 'https://login.microsoftonline.com/common/oauth2/v2.0/token';"
must_pass "tokens option with a short path (#552)" "      tokens: 'design/tokens',"
must_pass "tokens option, relative module (#552)" "tokens: './tokens',"
must_pass "API_KEY_MINT_PERMISSION (#554)" "export const API_KEY_MINT_PERMISSION = 'admin:manage';"
must_pass "ACCESS_TOKEN_AUDIENCE (#555)" "const ACCESS_TOKEN_AUDIENCE = 'authenticated';"
must_pass "FCM_TOKEN test constant (#555)" "const FCM_TOKEN = 'fcm-token-1';"
must_pass "descriptor name, non-word value" "const TOKEN_PATH = 'Ab3dE9fGh2Jk8LmN0pQr'"
must_pass "pooler fixture, short lowercase password (#555)" "postgres://postgres.short:short@x.pooler.supabase.com:5432/postgres"
# ...and the same shapes with a secret in them still redact.
must_redact "token with a webhook-shaped URL" "SLACK_TOKEN_URL=https://hooks.slack.com/services/T0123ABCD/B0456EFGH/${FAKE_VAL}" "$FAKE_VAL" "SLACK_TOKEN_URL"
must_redact "URL value with a secret query" "const TOKEN_URL = 'https://api.partner.io/cb?token=${FAKE_VAL}'" "$FAKE_VAL" "TOKEN_URL"
must_redact "URL value with userinfo" "ACCESS_TOKEN_URL=https://user:${FAKE_VAL}@host.org/x" "$FAKE_VAL" "ACCESS_TOKEN_URL"
must_redact "path-looking base64 secret" "const API_TOKEN = '${FAKE_VAL}/${FAKE_VAL}'" "$FAKE_VAL" "API_TOKEN"
must_redact "tokens key, high-entropy value" "tokens: '$FAKE_VAL'," "$FAKE_VAL" "tokens"
must_redact "descriptor name holding a live value" "export const TOKEN_PATH = '$FAKE_LIVE'" "$FAKE_LIVE" "TOKEN_PATH"
must_redact "mixed-case password on the pooler" "postgres://postgres.abc:${FAKE_PW}@x.pooler.supabase.com:5432/postgres" "$FAKE_PW" "postgres password"

# Supabase Management API config/auth (#557): any *_secret / *_pass, any quoting.
CAPTCHA="0x4AAAAAAA$(rep Z 30)"
must_redact "security_captcha_secret JSON" "{\"security_captcha_secret\":\"$CAPTCHA\",\"site_url\":\"https://x.org\"}" "$CAPTCHA" "security_captcha_secret"
must_redact "security_captcha_secret escaped JSON" '{\"security_captcha_secret\":\"'"$CAPTCHA"'\",\"smtp_port\":\"587\"}' "$CAPTCHA" "security_captcha_secret"
must_redact "security_captcha_secret YAML" "$(printf 'site_url: https://x.org\nsecurity_captcha_secret: %s' "$CAPTCHA")" "$CAPTCHA" "security_captcha_secret"
must_redact "short smtp_pass" '{"smtp_pass":"p4ss!9"}' 'p4ss!9' "smtp_pass"
must_redact "hook secrets" '{"hook_send_sms_secrets":"v1,whsec_'"$(rep h 20)"'"}' "whsec_$(rep h 20)" "hook_send_sms_secrets"
must_redact "external client secret" "{\"external_github_secret\":\"$(rep K 3)$(rep m 20)\"}" "$(rep m 20)" "external_github_secret"
must_pass "null secret" '{"security_captcha_secret":null,"smtp_pass":""}'
must_pass "escaped placeholder" '{\"smtp_pass\":\"<redacted>\"}'
must_pass "yaml, no value" "security_captcha_secret:"

# A PEM body fragment printed by a name-extractor (#550): the guard sees no
# header and no DER prefix, only a run that is part of a stored private key.
FAKE_PEM_PRIVATE_KEY="$(printf -- '-----BEGIN PRIVATE KEY-----\nZQXWVUTSRQPONMLKJIHGFEDCBA9876\nMNBVCXZLKJHGFDSAPOIUYTREWQ0123\n-----END PRIVATE KEY-----')"
export FAKE_PEM_PRIVATE_KEY
must_redact "uppercase PEM fragment" "$(printf 'NAMES\nZQXWVUTSRQPONM\nMNBVCXZLKJHG')" "ZQXWVUTSRQPONM" "a fragment of a stored secret"
must_pass "short run is not a fragment" "ZQXWVUT"
must_pass "unrelated uppercase run" "ABCDEFGHIJKLMNOP"
unset FAKE_PEM_PRIVATE_KEY

# Source code that NAMES a credential holds identifiers, types and expressions,
# not values (#585, #589, #592, #593, #604, #606, #608, #611).
# #585: a field reference, a placeholder and a type in an interface.
must_pass "field reference (#585)" '    password: parsed.data.password,'
must_pass "field reference, no comma (#585)" '    password: parsed.data.password'
must_pass "redacted placeholder field (#585)" '    password: <redacted>'
must_pass "interface on one line (#585)" 'interface SigningKeys { privateKey: crypto.KeyObject; publicKey: crypto.KeyObject }'
must_pass "interface across lines (#585)" "$(printf 'interface SigningKeys {\n  privateKey: crypto.KeyObject;\n  publicKey: crypto.KeyObject;\n}')"
must_pass "ci-replica placeholders (#585)" "$(printf '{\n  "DATABASE_URL": "<redacted>",\n  "DIRECT_URL": "<redacted>",\n  "SHADOW_DATABASE_URL": "<redacted>",\n  "DATABASE_URL_TEST": "<redacted>"\n}')"
# #589: prop and state names in a React component.
must_pass "useState pair (#589)" "  const [currentPassword, setCurrentPassword] = useState('');"
must_pass "prop types (#589)" "$(printf 'type Props = {\n  currentPassword: string;\n  newPassword: string;\n  confirmPassword: string;\n};')"
must_pass "prop passed through (#589)" '        newPassword={newPassword}'
# #592: parameter annotations, a variable and an env reference.
must_pass "secret variable (#592)" '    secret: webhookSecret,'
must_pass "secret parameter annotation (#592)" 'export function verifyWebhookSignature(secret: string, payload: string, header: string): boolean {'
must_pass "client_secret env reference (#592, #611)" '    client_secret: env.GOOGLE_ADS_CLIENT_SECRET,'
must_pass "process.env reference" '  secret: process.env.WEBHOOK_SIGNING_SECRET!,'
must_pass "secret type definition (#592)" "$(printf 'export interface WebhookOptions {\n  secret: string\n  tolerance?: number\n}')"
must_redact "secret literal with a known prefix (#592)" "const opts = { secret: \"whsec_$(rep h 12)$(rep K 12)$(rep 7 12)\" };" "whsec_$(rep h 12)$(rep K 12)$(rep 7 12)" "a Stripe webhook secret"
# #593: schema entries and a committed test fixture.
must_pass "zod schema entries (#593)" "$(printf '  STRIPE_SECRET_KEY: required,\n  STRIPE_WEBHOOK_SECRET: required,\n  DEMO_ACCOUNT_PASSWORD: optional,\n  VAPID_PRIVATE_KEY: optional,\n  WITHINGS_CLIENT_SECRET: optional,\n  DEVICE_OAUTH_STATE_SECRET: optional,\n  RESEND_WEBHOOK_SECRET: optional,')"
must_pass "DATABASE_URL fixture without userinfo (#593)" "  DATABASE_URL: 'file:./test-fixture.db',"
must_pass "DATABASE_URL fixture, env assignment (#593)" "process.env.DATABASE_URL = 'postgresql://localhost/app_test';"
must_pass "DATABASE_URL fixture, test credentials (#593)" "DATABASE_URL: 'postgresql://test:test@db.internal/app_test',"
# #604, #606: type annotations, truncated and generated PEM.
must_pass "ServiceAccount interface (#604)" 'interface ServiceAccount { clientEmail: string; privateKey: string; }'
must_pass "ServiceAccount interface across lines (#604)" "$(printf 'interface ServiceAccount {\n  clientEmail: string;\n  privateKey: string;\n}')"
must_pass "boolean field (#606)" '  hasDemoPassword: boolean;'
must_pass "nullable string field (#606)" '  demoPassword: string | null;'
must_pass "interface-typed field (#606)" '  password: StoreCredentialPassword;'
must_pass "truncated PEM fixture (#606)" "const privateKey = '-----BEGIN PRIVATE KEY-----\\nAAAA';"
must_pass "truncated PEM fixture as an object field (#606)" "{ privateKey: '-----BEGIN PRIVATE KEY-----\\nAAAA' }"
# A PEM body is reported with a note that it may be a throwaway key.
out="$(run "$(printf -- '-----BEGIN PRIVATE KEY-----\n%s\n-----END PRIVATE KEY-----' "$B64LINE")")"
grep -q 'throwaway' <<<"$(field 'd["hookSpecificOutput"]["additionalContext"]' <<<"$out")" || fail "a private-key report does not say the key may be throwaway"
# ...and the same shapes carrying a real value still redact.
must_redact "YAML password line" "$(printf 'db:\n  password: %s' "$FAKE_VAL")" "$FAKE_VAL" "the value of password"
must_redact "YAML secret with a trailing comma" "  secret: ${FAKE_VAL}," "$FAKE_VAL" "the value of secret"
must_redact "DATABASE_URL with a query token" "DATABASE_URL=libsql://x.turso.io?authToken=${FAKE_VAL}" "$FAKE_VAL" "the value of DATABASE_URL"
FAKE_PEM_LONG="-----BEGIN PRIVATE KEY-----\\n$(rep A 120)\\n-----END PRIVATE KEY-----"
must_redact "full PEM in a quoted field" "const privateKey = '$FAKE_PEM_LONG';" "$(rep A 120)" "a private key"
# #608: an identifier that merely contains DSN.
must_pass "dsnKey placeholder (#608)" '    static let dsnKey = "<redacted>"'
must_pass "dsnKey Info.plist key name (#608)" '    static let dsnKey = "SentryDSN"'
must_pass "DSN env name as a value (#608)" "SENTRY_DSN=SENTRY_DSN_VALUE"
SENTRY_USER="$(rep a 16)0123456789abcdef"
must_redact "Sentry DSN with a key (#608)" "SENTRY_DSN=https://${SENTRY_USER}@o123456.ingest.sentry.io/4506" "$SENTRY_USER" "the value of SENTRY_DSN"

# #635: a committed fixture constant built from words and a numeronym. Assembled
# at runtime so reading this file never looks like the leak it describes.
for n in a11y e2e i18n l10n o11y k8s; do
  decl="const SCREEN_TOKEN = '${n}-screen-token';"
  must_pass "fixture constant with $n (#635)" "$decl"
  must_pass "fixture constant with $n, as grep -n prints it (#635)" "e2e/axe.spec.ts:12:$decl"
  must_pass "fixture env line with $n (#635)" "SCREEN_TOKEN=${n}-screen-token"
done
# ...but other digit-bearing runs, and a live value of the same shape, still redact.
MIXED="q7x-screen-token"
must_redact "letters-digits-letters outside the numeronym list" "const SCREEN_TOKEN = '$MIXED';" "$MIXED" "the value of SCREEN_TOKEN"
GENERATED="a11y-$(rep Q 6)9$(rep z 6)"
must_redact "a numeronym does not excuse a generated tail" "const SCREEN_TOKEN = '$GENERATED';" "$GENERATED" "the value of SCREEN_TOKEN"
LIVE_NUM="e2e-live-token"
export E2E_LIVE_TOKEN="$LIVE_NUM"
must_redact "a live value with a numeronym" "const SCREEN_TOKEN = '$LIVE_NUM';" "$LIVE_NUM" "the value of SCREEN_TOKEN"
unset E2E_LIVE_TOKEN

# #662: a model rename map in source. The key only contains the word.
NAMES="const renames = { MemberCredential: 'PersonQualification' };"
must_pass "PascalCase model rename map (#662)" "$NAMES"
must_pass "PascalCase model rename map, quoted JSON (#662)" '{"CredentialType": "LicenseKind"}'
must_pass "one-word model name (#662)" "spec({ schemaRenamed: { MemberCredential: 'Qualification' } }),"
# ...but a generated value under the same key, a bare `Credential` key, a key
# that names another secret, and a live value still redact.
SECRETISH="Qz$(rep k 5)7Vw$(rep m 5)"
must_redact "generated value under a Credential-named key" "{ MemberCredential: '$SECRETISH' }" "$SECRETISH" "the value of MemberCredential"
must_redact "bare Credential key" "{ Credential: 'HorseBatteryStaple' }" "HorseBatteryStaple" "the value of Credential"
must_redact "Credential key naming a password" "{ CredentialPassword: 'HorseBatteryStaple' }" "HorseBatteryStaple" "the value of CredentialPassword"
must_redact "env-style credential name" "SERVICE_CREDENTIAL=HorseBatteryStaple" "HorseBatteryStaple" "the value of SERVICE_CREDENTIAL"
export LIVE_MODEL_SECRET="PersonQualification"
must_redact "a live value in a model map" "$NAMES" "PersonQualification" "a fragment of a stored secret"
unset LIVE_MODEL_SECRET

# Fail open on garbage and on other tools.
printf 'not json' | "$GUARD" >/dev/null 2>&1 || fail "garbage input did not fail open"
out="$(printf '%s' '{"tool_name":"Read","tool_response":"x"}' | "$GUARD")"
[ -z "$out" ] || fail "a non-Bash tool was scanned"

if [ -s "$FAIL_MARKER" ]; then
  echo "credential-output-guard: $(wc -l <"$FAIL_MARKER") case(s) FAILED"
  exit 1
fi
echo "credential-output-guard: all cases passed"
