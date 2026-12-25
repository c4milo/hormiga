#!/usr/bin/env bash
# Starts a new PostgreSQL server that only this script uses, runs `zig build test-postgres` against it, and removes it.
# Each argument goes to `zig build`.
#
# It takes the newest server under /usr/lib/postgresql, or the one whose programs are in the directory
# HORMIGA_POSTGRES_BIN. PostgreSQL does not run as root, so root starts it as the user postgres.
set -euo pipefail
cd "$(dirname "$0")/.."

find_programs() {
  local newest
  newest=$(find /usr/lib/postgresql -mindepth 2 -maxdepth 2 -name bin 2>/dev/null | sort -V | tail -n 1)
  echo "${HORMIGA_POSTGRES_BIN:-$newest}"
}

as_server() {
  if [ "$(id -u)" = 0 ]; then runuser -u postgres -- "$@"; else "$@"; fi
}

programs=$(find_programs)
if [ ! -x "$programs/initdb" ]; then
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
if ! zig build test-postgres "-Dpostgres-socket=$home" "$@"; then
  as_server tail -n 30 "$home/log" >&2
  exit 1
fi
