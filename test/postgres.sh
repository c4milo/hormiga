#!/usr/bin/env bash
# Starts a new PostgreSQL server that only this script uses, runs `zig build test-postgres` against it, and removes it.
# Each argument goes to `zig build`. With the argument `example`, it ships the order of examples/order in its place: one
# program ends in the middle, and the next one waits for the lease.
#
# It takes the server whose programs are in the directory HORMIGA_POSTGRES_BIN. If that is not set, it takes the newest
# one under /usr/lib/postgresql or of Homebrew, and then the one in PATH. PostgreSQL does not run as root, so root starts it as the user postgres.
set -euo pipefail
cd "$(dirname "$0")/.."

find_initdb() {
  if [ -n "${HORMIGA_POSTGRES_BIN:-}" ]; then echo "$HORMIGA_POSTGRES_BIN/initdb"; return; fi
  local initdb
  for initdb in /usr/lib/postgresql/*/bin/initdb /opt/homebrew/opt/postgresql@*/bin/initdb; do
    if [ -x "$initdb" ]; then echo "$initdb"; fi
  done | sort -V | tail -n 1 | grep . || command -v initdb || true
}

as_server() {
  if [ "$(id -u)" = 0 ]; then runuser -u postgres -- "$@"; else "$@"; fi
}

initdb=$(find_initdb)
programs=$(dirname "$initdb")
if [ ! -x "$initdb" ]; then
  echo "postgres.sh: no initdb. Install PostgreSQL 15 or later, or set HORMIGA_POSTGRES_BIN." >&2
  exit 1
fi
# The path of a Unix socket has 107 bytes at most, so the directory is in /tmp.
home=$(as_server mktemp -d /tmp/hormiga-postgres.XXXXXX)
stop() {
  as_server "$programs/pg_ctl" --pgdata "$home/data" --mode immediate stop >/dev/null 2>&1 || true
  as_server rm -rf "$home"
}
trap stop EXIT
as_server "$programs/initdb" --pgdata "$home/data" --username postgres --auth trust --encoding UTF8 --no-locale --no-sync >/dev/null
# No test ends the server, so nothing needs the disk.
as_server "$programs/pg_ctl" --pgdata "$home/data" --log "$home/log" --wait \
  --options "-c listen_addresses='' -c unix_socket_directories='$home' -c fsync=off -c synchronous_commit=off" start >/dev/null
# Zig's user may not be the server's.
as_server chmod 755 "$home"
fail() {
  as_server tail -n 30 "$home/log" >&2
  exit 1
}

ship_example() {
  cd examples/order
  zig build -Dpostgres
  export DATABASE_URL="postgres://postgres@/postgres?host=$home"
  zig-out/bin/order_postgres crash
  local output
  output=$(zig-out/bin/order_postgres)
  echo "$output"
  # The second program has the saved price, and asks the bank with the same key.
  ! grep -q "ask for the price" <<<"$output" && grep -q "The order is shipped." <<<"$output"
}

if [ "${1:-}" = example ]; then
  ship_example || fail
else
  zig build test-postgres "-Dpostgres-socket=$home" "$@" || fail
fi
