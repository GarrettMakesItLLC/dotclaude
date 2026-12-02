#!/usr/bin/env bash
# Self-test for migration-guard.sh on a fixture migrations directory: the name,
# ordering, collision, round-hour and future-date rules on a NEW migration, the
# checksum lock on EXISTING SQL, and the future-dated-base escape.
#   bash hooks/migration-guard.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD="$HERE/migration-guard.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
M="$TMP/repo/prisma/migrations"
mkdir -p "$M/20260101093722_init"
echo 'CREATE TABLE a();' >"$M/20260101093722_init/migration.sql"
echo 'provider = "postgresql"' >"$M/migration_lock.toml"
# The init migration is on the shared branch; a later one exists only locally.
git init -q -b main "$TMP/repo"
git -C "$TMP/repo" add . && git -C "$TMP/repo" commit -q -m init
git -C "$TMP/repo" update-ref refs/remotes/origin/main HEAD
mkdir -p "$M/20260102093722_branch_only"
echo 'CREATE TABLE b();' >"$M/20260102093722_branch_only/migration.sql"

check() {
  local want="$1" path="$2" tool="${3:-Write}" got
  python3 -c 'import json,sys; print(json.dumps({"tool_name":sys.argv[2],"tool_input":{"file_path":sys.argv[1],"content":"x"}}))' "$path" "$tool" \
    | "$GUARD" >/dev/null 2>&1
  got=$?
  [ "$got" = "$want" ] || { echo "FAIL: want $want got $got for $tool $path"; fail=1; }
}

past="$(date -u -d '-1 day' +%Y%m%d%H)4411"
check 0 "$M/${past}_add_widget/migration.sql"
check 2 "$M/20251231093722_too_early/migration.sql"
check 2 "$M/20260102093722_collides/migration.sql"
check 2 "$M/$(date -u -d '-1 day' +%Y%m%d%H)0000_round/migration.sql"
check 2 "$M/$(date -u -d '+2 days' +%Y%m%d%H)4411_future/migration.sql"
check 2 "$M/add_widget/migration.sql"
check 2 "$M/20260101093722_init/migration.sql" Edit
check 0 "$M/20260102093722_branch_only/migration.sql" Edit
check 0 "$M/20260101093722_init/new-notes.sql"
check 0 "$M/migration_lock.toml" Edit
check 0 "$TMP/repo/prisma/schema.prisma" Edit
check 0 "$TMP/repo/src/index.ts"

# Lock rules on a NEW migration.sql written whole (#471).
check_sql() {
  local want="$1" path="$2" sql="$3" got
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Write","tool_input":{"file_path":sys.argv[1],"content":sys.argv[2]}}))' "$path" "$sql" \
    | "$GUARD" >/dev/null 2>&1
  got=$?
  [ "$got" = "$want" ] || { echo "FAIL: want $want got $got for SQL in $path: $sql"; fail=1; }
}
new="$M/${past}_lock_rules/migration.sql"
check_sql 2 "$new" 'ALTER TABLE "User" ADD COLUMN "x" TEXT;'
check_sql 2 "$new" "SET LOCAL lock_timeout = '5s';
ALTER TABLE \"User\" ADD COLUMN \"x\" TEXT;"
check_sql 0 "$new" "BEGIN;
SET LOCAL lock_timeout = '5s';
ALTER TABLE \"User\" ADD COLUMN \"x\" TEXT;
COMMIT;"
check_sql 0 "$new" 'CREATE TABLE "W" ("id" TEXT); CREATE INDEX "W_a_idx" ON "W"("a");'
check_sql 0 "$new" 'CREATE INDEX CONCURRENTLY "U_a_idx" ON "User"("a");'
check_sql 2 "$new" "SET LOCAL lock_timeout = '5s'; CREATE INDEX CONCURRENTLY \"U_a_idx\" ON \"User\"(\"a\");"
# NOT NULL rules: ADD COLUMN needs a DEFAULT, SET NOT NULL on an existing table is refused.
check_sql 2 "$new" "SET LOCAL lock_timeout = '5s'; ALTER TABLE \"User\" ADD COLUMN \"x\" TEXT NOT NULL;"
check_sql 0 "$new" "BEGIN; SET LOCAL lock_timeout = '5s'; ALTER TABLE \"User\" ADD COLUMN \"x\" TEXT NOT NULL DEFAULT 'a'; COMMIT;"
check_sql 2 "$new" "SET LOCAL lock_timeout = '5s'; ALTER TABLE \"User\" ALTER COLUMN \"x\" SET NOT NULL;"
# ...but SET NOT NULL after a validated CHECK (col IS NOT NULL) in an earlier migration is the sanctioned path.
mkdir -p "$M/20260103093722_ck_added" "$M/20260104093722_ck_validated"
echo 'ALTER TABLE "User" ADD CONSTRAINT "c" CHECK ("x" IS NOT NULL) NOT VALID;' >"$M/20260103093722_ck_added/migration.sql"
echo 'ALTER TABLE "User" VALIDATE CONSTRAINT "c";' >"$M/20260104093722_ck_validated/migration.sql"
snn="BEGIN; SET LOCAL lock_timeout = '5s'; ALTER TABLE \"User\" ALTER COLUMN \"x\" SET NOT NULL; COMMIT;"
check_sql 0 "$M/${past}_ck_set/migration.sql" "$snn"
check_sql 2 "$new" "ALTER TYPE \"Role\" ADD VALUE 'ADMIN'; UPDATE \"User\" SET \"role\" = 'ADMIN';"
# A plain foreign key is Prisma's own output; the hook does not apply CI's opt-in strict rule.
check_sql 0 "$new" "BEGIN; SET LOCAL lock_timeout = '5s'; ALTER TABLE \"Post\" ADD CONSTRAINT \"f\" FOREIGN KEY (\"u\") REFERENCES \"User\"(\"id\"); COMMIT;"
# A new .sql inside a directory that already exists is judged the same way.
check_sql 2 "$M/20260102093722_branch_only/extra.sql" 'DROP INDEX "User_a_idx";'
# An Edit carries a fragment, not the file, so it is not judged.
python3 -c 'import json,sys; print(json.dumps({"tool_name":"Edit","tool_input":{"file_path":sys.argv[1],"old_string":"a","new_string":"ALTER TABLE x ADD y int;"}}))' "$new" \
  | "$GUARD" >/dev/null 2>&1 || { echo "FAIL: an Edit fragment was judged against the lock rules"; fail=1; }

# The base already holds a future-dated migration: just after it is legal,
# far past it is not.
fut="$(date -u -d '+3 days' +%Y%m%d%H)3722"
mkdir -p "$M/${fut}_ahead"
check 0 "$M/${fut%3722}4411_after_ahead/migration.sql"
check 2 "$M/$(date -u -d '+9 days' +%Y%m%d%H)4411_way_ahead/migration.sql"

printf 'not json' | "$GUARD" >/dev/null 2>&1 || { echo "FAIL: garbage input did not fail open"; fail=1; }
[ "$fail" = 0 ] && echo "migration-guard: all cases passed"
exit "$fail"
