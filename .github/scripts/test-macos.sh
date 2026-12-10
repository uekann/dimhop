#!/bin/bash
set -euo pipefail

# Give the network tests a real SFTP endpoint with an empty share and disposable credentials.
fixture="$(mktemp -d "${TMPDIR:-/tmp}/dimhop-ci-sftp.XXXXXX")"
server_pid=""
cleanup() {
    if [[ -n "$server_pid" ]]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$fixture"
}
trap cleanup EXIT
mkdir "$fixture/files"
ssh-keygen -q -t ed25519 -N '' -f "$fixture/host"
ssh-keygen -q -t ed25519 -N '' -f "$fixture/client"
port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
awk -v host="[127.0.0.1]:$port" '{print host, $1, $2}' "$fixture/host.pub" > "$fixture/known_hosts"
dist/dimhop.app/Contents/MacOS/rclone serve sftp "$fixture/files" \
    --config /dev/null --cache-dir "$fixture/cache" --dir-cache-time 0s --addr "127.0.0.1:$port" \
    --key "$fixture/host" --authorized-keys "$fixture/client.pub" > "$fixture/server.log" 2>&1 &
server_pid=$!
for _ in {1..50}; do
    if nc -z 127.0.0.1 "$port"; then break; fi
    if ! kill -0 "$server_pid" 2>/dev/null; then cat "$fixture/server.log" >&2; exit 1; fi
    sleep 0.1
done
nc -z 127.0.0.1 "$port"
export DIMHOP_TEST_SFTP_ROOT="$fixture/files" DIMHOP_TEST_SFTP_PORT="$port" DIMHOP_TEST_SFTP_USER=fixture
export DIMHOP_TEST_SFTP_KEY="$fixture/client" DIMHOP_TEST_SFTP_HOSTS="$fixture/known_hosts" DIMHOP_TEST_SFTP_AUTH=key
./Scripts/test.sh --no-parallel "$@"
