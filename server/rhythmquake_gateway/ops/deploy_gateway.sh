#!/usr/bin/env bash
set -Eeuo pipefail
export PATH="$HOME/.cargo/bin:$PATH"
expected_sha="${1:?expected commit SHA required}"
[[ "$expected_sha" =~ ^[a-f0-9]{40}$ ]]
repo=/opt/rhythmquake/repo
deploy=/opt/rhythmquake/rhythmquake-gateway
unit=rhythmquake-gateway.service
bin="$deploy/rhythmquake_gateway"
base=http://127.0.0.1:8765

probe() {
    for route in health sasmex/health jma/health; do
        printf '%s ' "$route"
        curl -fsS --max-time 10 "$base/$route" | python3 -c 'import sys,json; x=json.load(sys.stdin); print(json.dumps({k:x[k] for k in ("source","status","healthy","connected","enabled","latencyMs","lastFrameAgeSeconds") if k in x},ensure_ascii=False))'
    done
}
ws_auth() {
    for route in jma-eew jma-information jma-tsunami jma-advisory; do
        code=$(curl -sS --max-time 8 -o /dev/null -w '%{http_code}' -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "$base/$route")
        echo "$route unauthenticated HTTP $code"
        [[ "$code" = 401 || "$code" = 403 ]]
    done
}
cd "$repo"
test -z "$(git status --porcelain --untracked-files=no)"
echo "PRE_DEPLOY_COMMIT=$(git rev-parse HEAD)"
echo "PRE_DEPLOY_SERVICE=$(systemctl is-active "$unit" || true)"
probe || echo 'Pre-deploy health probe not fully available'
git fetch origin main
test "$(git rev-parse origin/main)" = "$expected_sha"
git merge --ff-only origin/main
test "$(git rev-parse HEAD)" = "$expected_sha"
echo "TARGET_COMMIT=$expected_sha"
python3 server/rhythmquake_gateway/ops/fetch_jma_eew_official_fixtures.py
cd "$repo/server/rhythmquake_gateway"
cargo test --locked --release -- --include-ignored --nocapture
cargo build --locked --release

# Keep existing configuration, ownership and the previous executable.
test -x "$bin"
backup="$deploy/.rhythmquake_gateway.backup.$(date +%Y%m%d%H%M%S)"
cp -p "$bin" "$backup"
candidate="$deploy/.rhythmquake_gateway.candidate.$$"
install -o rhythmquake -g rhythmquake -m 0755 target/release/rhythmquake_gateway "$candidate"
expected_binary=$(sha256sum "$candidate" | cut -d' ' -f1)
rollback() {
    rc=$?
    trap - ERR
    echo "Post-install verification failed (exit $rc); restoring previous executable"
    cp -p "$backup" "$candidate"
    mv -f "$candidate" "$bin"
    systemctl restart "$unit"
    systemctl is-active "$unit"
    exit "$rc"
}
trap rollback ERR
mv -f "$candidate" "$bin"
systemctl restart "$unit"
ready=false
for attempt in $(seq 1 20); do
    if systemctl is-active --quiet "$unit" && curl -fsS --max-time 3 "$base/health" >/dev/null && curl -fsS --max-time 3 "$base/jma/health" >/dev/null; then
        ready=true; break
    fi
    sleep 2
done
test "$ready" = true
probe
ws_auth
pid=$(systemctl show -p MainPID --value "$unit")
test "$pid" -gt 0
test "$(sha256sum "/proc/$pid/exe" | cut -d' ' -f1)" = "$expected_binary"
trap - ERR
echo "DEPLOYED_COMMIT=$expected_sha"
echo "RUNNING_BINARY_SHA256=$expected_binary"
echo "BACKUP=$backup"
