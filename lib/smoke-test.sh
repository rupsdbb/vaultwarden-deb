#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Functional check of the staged package tree, run by the build before packaging.
#
#   smoke-test.sh <staging-root> <version>
#
# The binary resolves all its libraries on this machine; the server starts (in a network
# namespace with only loopback, as an unprivileged user, with a throw-away data folder and the
# package's own defaults) and answers /alive, reports this version in /api/version, and serves
# the staged web vault.
set -euo pipefail

st=$1 version=$2
fail() { echo "SMOKE TEST FAILED: $*" >&2; exit 1; }
ok() { echo "  ok: $*"; }
BIN=$st/usr/bin/vaultwarden
if ldd "$BIN" 2>/dev/null | grep -q 'not found'; then fail "$(ldd "$BIN" | grep 'not found')"; fi
ok "all libraries resolve: $(ldd "$BIN" | awk '/=>/ {print $1}' | paste -sd' ')"

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/data"
port=18000
# Only loopback: the server cannot reach the internet during the test.
unshare -rn bash -c '
  ip link set lo up
  cd "$1/data"
  env -i PATH=/usr/bin:/bin DATA_FOLDER="$1/data" WEB_VAULT_FOLDER="$3" ROCKET_ADDRESS=127.0.0.1 ROCKET_PORT="$4" \
    SIGNUPS_ALLOWED=false I_REALLY_WANT_VOLATILE_STORAGE=true timeout 120 "$2" > "$1/server.log" 2>&1 &
  pid=$!
  for i in $(seq 1 60); do
    if curl -fsS -m 3 "http://127.0.0.1:$4/alive" > "$1/alive" 2>/dev/null; then
      curl -fsS -m 5 "http://127.0.0.1:$4/api/version" > "$1/version.json" || true
      curl -fsS -m 5 "http://127.0.0.1:$4/" > "$1/index.html" || true
      kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0
    fi
    kill -0 "$pid" 2>/dev/null || { wait "$pid"; echo "server exited with $?" >&2; exit 1; }
    sleep 1
  done
  kill "$pid" 2>/dev/null; exit 1' bash "$tmp" "$BIN" "$st/usr/share/vaultwarden/web-vault" "$port" \
  || { tail -30 "$tmp/server.log" >&2; fail "the server did not answer /alive"; }
ok "server starts and answers /alive"
got=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])))' "$tmp/version.json" 2>/dev/null || true)
[ "$got" = "$version" ] || fail "/api/version reports '$got', expected $version"
ok "/api/version reports $version"
cmp -s "$tmp/index.html" "$st/usr/share/vaultwarden/web-vault/index.html" || fail "/ does not serve the staged web vault"
ok "serves the web vault"
