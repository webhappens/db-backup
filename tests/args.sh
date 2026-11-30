#!/usr/bin/env bash
# Tests for db-backup's argument parsing: every option works written as
# --option value and as --option=value, and bad options fail clearly.
#
# Runs offline. Stub rclone, mysql, mysqldump and curl on PATH record how
# they were called instead of touching a real database or bucket, and
# --dry-run stops anything being uploaded or deleted.
#
# Usage: bash tests/args.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/db-backup"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

STUBS="$TMP/bin"
CALLS="$TMP/calls"
WORK="$TMP/work"   # empty cwd, so no stray .env is read
mkdir -p "$STUBS" "$WORK"

# --- Stubs -------------------------------------------------------------------
cat > "$STUBS/rclone" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == version ]]; then echo "rclone v1.72.0"; exit 0; fi
echo "rclone $*" >> "$CALLS"
EOF

# The database client lists one database, and records its arguments and
# password so the connection options can be checked.
for client in mysql mariadb; do
    cat > "$STUBS/$client" <<EOF
#!/usr/bin/env bash
echo "$client \$* MYSQL_PWD=\${MYSQL_PWD-}" >> "\$CALLS"
echo appdb
EOF
done

for tool in mysqldump mariadb-dump curl; do
    cat > "$STUBS/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >> "\$CALLS"
EOF
done
chmod +x "$STUBS"/*

# --- Helpers -----------------------------------------------------------------
FAILURES=0
OUT=""
RC=0

# Run db-backup with a clean environment, so DB_* or RCLONE_* variables set
# in the shell running the tests can't leak in. OUT is the output, with log
# timestamps and backup folder names normalised so runs can be compared.
run() {
    : > "$CALLS"
    OUT="$(cd "$WORK" && env -i PATH="$STUBS:$PATH" HOME="$TMP" CALLS="$CALLS" \
        "$SCRIPT" "$@" 2>&1)"
    RC=$?
    OUT="$(sed -E 's/^\[[0-9: -]+\] //; s/[0-9]{14}/TIMESTAMP/g' <<< "$OUT")"
}

fail() {
    FAILURES=$((FAILURES + 1))
    printf 'FAIL: %s\n' "$1"
    printf '  args: %s\n' "$ARGS"
    printf '%s\n' "$OUT" | sed 's/^/  | /'
}

# check <description> <args...>: run db-backup and start a group of asserts.
ARGS=""
check() {
    TEST="$1"; shift
    ARGS="$*"
    run "$@"
}

expect_rc() {
    [[ "$RC" -eq "$1" ]] || fail "$TEST: expected exit $1, got $RC"
}

expect_output() {
    grep -qF -- "$1" <<< "$OUT" || fail "$TEST: output should contain: $1"
}

expect_no_output() {
    grep -qF -- "$1" <<< "$OUT" && fail "$TEST: output should not contain: $1"
}

expect_call() {
    grep -qF -- "$1" "$CALLS" || fail "$TEST: expected a call containing: $1 (calls: $(tr '\n' ';' < "$CALLS"))"
}

# --- Both forms give the same run ---------------------------------------------
LOG_SPACE="$TMP/space.log"
LOG_EQUALS="$TMP/equals.log"

check "space-separated options" \
    --driver mariadb --host db.internal --port 3307 --user backup \
    --password 'p=ss=word' --primary r:bucket/db --secondary r2:bucket/db \
    --retention 7 --ping-success 'https://example.com/ping?a=b' \
    --log "$LOG_SPACE" --dry-run
SPACE_OUT="$OUT"
SPACE_CALLS="$(cat "$CALLS")"
expect_rc 0
expect_output "driver=mariadb"
expect_output "Databases: appdb"
expect_output "would prune files older than 7d from r:bucket/db"
expect_output "would sync r:bucket/db -> r2:bucket/db"
expect_output "would send 1 ping(s) (status=0)"
expect_output "Overall: OK"
expect_call "mariadb --host=db.internal --port=3307 --user=backup"
expect_call "MYSQL_PWD=p=ss=word"

check "--option=value options" \
    --driver=mariadb --host=db.internal --port=3307 --user=backup \
    --password='p=ss=word' --primary=r:bucket/db --secondary=r2:bucket/db \
    --retention=7 --ping-success='https://example.com/ping?a=b' \
    --log="$LOG_EQUALS" --dry-run
expect_rc 0
[[ "$OUT" == "$SPACE_OUT" ]] \
    || fail "$TEST: output differs from the space-separated run"
[[ "$(cat "$CALLS")" == "$SPACE_CALLS" ]] \
    || fail "$TEST: database client called differently from the space-separated run"
[[ -s "$LOG_EQUALS" ]] || fail "$TEST: --log=<file> wrote nothing"

# --- Options not covered above ------------------------------------------------
check "--databases=" --primary=r:b --databases="one two" --dry-run
expect_rc 0
expect_output "Databases: one two"

check "--login-path=" --primary=r:b --login-path=prod --dry-run
expect_rc 0
expect_call "mysql --login-path=prod"

echo "DB_NAMES=fromenv" > "$TMP/test.env"
check "--env=" --primary=r:b --env="$TMP/test.env" --dry-run
expect_rc 0
expect_output "Databases: fromenv"

check "--ping=" --primary=r:b --ping=https://example.com/ping --dry-run
expect_rc 0
expect_output "would send 1 ping(s) (status=0)"

check "--ping-failure= on success" --primary=r:b --ping-failure=https://example.com/ping --dry-run
expect_rc 0
expect_no_output "would send"

check "--quiet" --primary=r:b --dry-run --quiet
expect_rc 0
[[ -z "$OUT" ]] || fail "$TEST: expected no output"

check "--verbose" --primary=r:b --dry-run --verbose
expect_rc 0

# A bad value is echoed back in the error, which shows it reached the option.
for opt in retention hourly daily monthly; do
    check "--$opt=" --primary=r:b --"$opt"=x --dry-run
    expect_rc 1
    expect_output "Invalid --$opt: 'x'"
done

check "--service=" --primary=r:b --service=prod --dry-run
expect_rc 1
expect_output "--service is only valid for pgsql"

check "--driver=" --primary=r:b --driver=bogus --dry-run
expect_rc 1
expect_output "Invalid driver: 'bogus'"

# --- Errors ---------------------------------------------------------------------
check "empty value" --primary=
expect_rc 1
expect_output "Option '--primary' requires a value"

check "missing value" --primary
expect_rc 1
expect_output "Option '--primary' requires a value"

for flag in dry-run quiet verbose help version; do
    check "--$flag=1" --primary=r:b --"$flag"=1
    expect_rc 1
    expect_output "Option '--$flag' does not take a value"
done

check "unknown option" --bogus=1
expect_rc 1
expect_output "Unknown option: '--bogus'"

check "--version" --version
expect_rc 0
expect_output "db-backup "

# --- install.sh ---------------------------------------------------------------
# Only the parsing: anything further would download and install.
OUT="$(bash "$ROOT/install.sh" --version= 2>&1)"; RC=$?
TEST="install.sh --version="; ARGS="--version="
expect_rc 1
expect_output "--version requires a value"

# --- Result ---------------------------------------------------------------------
if [[ "$FAILURES" -gt 0 ]]; then
    echo "$FAILURES check(s) failed"
    exit 1
fi
echo "All argument parsing checks passed"
