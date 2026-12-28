#!/usr/bin/env bash
# Starts a new MinIO server that only this script uses, runs `zig build test-s3` against it, and removes it.
# Each argument goes to `zig build`.
#
# It takes the program HORMIGA_MINIO, and else the `minio` in PATH. It needs curl 7.75 or later to make the bucket.
set -euo pipefail
cd "$(dirname "$0")/.."

minio=${HORMIGA_MINIO:-$(command -v minio || true)}
if [ ! -x "$minio" ]; then
  echo "s3.sh: no minio. Install MinIO, or set HORMIGA_MINIO." >&2
  exit 1
fi

# The same key as in test/s3_program.zig. The server listens on this machine alone.
export MINIO_ROOT_USER=hormiga-test MINIO_ROOT_PASSWORD=hormiga-test-secret
# The bucket is the first name of the host, as in S3.
export MINIO_DOMAIN=localhost MINIO_BROWSER=off MINIO_UPDATE=off

home=$(mktemp -d /tmp/hormiga-s3.XXXXXX)
server=
stop() {
  if [ -n "$server" ]; then kill "$server" 2>/dev/null && wait "$server" 2>/dev/null || true; fi
  rm -rf "$home"
}
trap stop EXIT
fail() {
  tail -n 30 "$home/log" >&2
  exit 1
}

port=$((20000 + RANDOM % 10000))
"$minio" server --quiet --address "127.0.0.1:$port" "$home/data" >"$home/log" 2>&1 &
server=$!
ask() { curl --silent --show-error --fail --noproxy 127.0.0.1 --output /dev/null "$@"; }
for _ in $(seq 100); do
  # Another program can have the port.
  kill -0 "$server" 2>/dev/null || fail
  ask "http://127.0.0.1:$port/minio/health/live" 2>/dev/null && break
  sleep 0.1
done
ask --aws-sigv4 "aws:amz:us-east-1:s3" --user "$MINIO_ROOT_USER:$MINIO_ROOT_PASSWORD" --request PUT "http://127.0.0.1:$port/hormiga" || fail

zig build test-s3 "-Ds3-port=$port" "$@" || fail
