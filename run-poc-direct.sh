#!/usr/bin/env bash
# =============================================================================
# Kong Gateway upgrade PoC — DIRECT single-jump
#
#   3.4.2  ───────────────────────────────►  3.9.2-patch
#           (one hop: kong migrations up + finish with the 3.9.2 image)
#
# This is the companion to run-poc.sh (which steps through every minor). Here we
# bootstrap on 3.4.2, seed the same sample config, then jump STRAIGHT to the
# patched 3.9.2 image in a single migration. Kong migrations are cumulative, so
# a 3.9.2 image will replay all intermediate migrations against a 3.4.2 DB.
#
#   NOTE: a direct multi-minor jump is NOT in Kong's "guaranteed" upgrade paths
#   (only adjacent minors are). Use run-poc.sh for the supported path; this
#   script demonstrates the direct jump as an additional data point.
#
# Validates the same things: migrations succeed, kong version, entity survival,
# and live traffic (200 with key / 401 without). Logs to ./logs-direct/.
#
# Usage:
#   ./run-poc-direct.sh         # run the direct-jump PoC
#   ./run-poc-direct.sh clean   # tear down (containers + DB volume)
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; cd "$HERE"

ADMIN="http://localhost:8001"; PROXY="http://localhost:8000"
ROUTE_PATH="/poc"; API_KEY="poc-secret-key"
LOGDIR="$HERE/logs-direct"

BOOTSTRAP_IMAGE="kong:3.4.2"; BOOTSTRAP_LABEL="3.4.2"
TARGET_IMAGE="suriyaruk/kong-oss-3.9.2-patch:3.9.2-1.31.1.1-rpm"
TARGET_LABEL="3.9.2-patch"; TARGET_EXPECT="3.9.2"

c_reset=$'\e[0m'; c_blue=$'\e[1;34m'; c_grn=$'\e[1;32m'; c_red=$'\e[1;31m'; c_yel=$'\e[1;33m'
mkdir -p "$LOGDIR"; MASTER="$LOGDIR/run.log"; : > "$MASTER"
log()  { echo "${c_blue}[$(date +%H:%M:%S)]${c_reset} $*" | tee -a "$MASTER"; }
ok()   { echo "${c_grn}  ✓ $*${c_reset}" | tee -a "$MASTER"; }
warn() { echo "${c_yel}  ! $*${c_reset}" | tee -a "$MASTER"; }
die()  { echo "${c_red}  ✗ $*${c_reset}" | tee -a "$MASTER"; write_results "FAILED: $*"; exit 1; }
dc(){ docker compose "$@"; }
have(){ command -v "$1" >/dev/null 2>&1; }

RESULTS_JSON="$LOGDIR/results.json"; RESULTS_MD="$LOGDIR/results.md"
declare -a ROWS=()
add_row(){ ROWS+=("$1|$2|$3|$4|$5|$6|$7"); }

count_ids(){ if have python3; then python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(len(d.get("data",[])))
except Exception:
  print(-1)'; else grep -o '"id"' | wc -l | tr -d ' '; fi; }
entity_count(){ curl -s "$ADMIN/$1" | count_ids; }
http_code(){ local url="$1"; shift; if [ "$#" -ge 2 ]; then curl -s -o /dev/null -w '%{http_code}' -H "$1: $2" "$url"; else curl -s -o /dev/null -w '%{http_code}' "$url"; fi; }
wait_admin(){ local i; for i in $(seq 1 45); do [ "$(http_code "$ADMIN/status")" = "200" ] && return 0; sleep 2; done; return 1; }
wait_proxy(){ local i code; for i in $(seq 1 20); do code=$(http_code "$PROXY$ROUTE_PATH/get"); { [ "$code" != "404" ] && [ "$code" != "000" ]; } && return 0; sleep 2; done; return 1; }
kong_version(){ dc exec -T kong kong version 2>/dev/null | tr -d '\r' | head -1; }
start_kong(){ dc up -d kong >>"$MASTER" 2>&1; wait_admin || die "Kong admin API not ready at $ADMIN"; }

seed_config(){
  log "Seeding sample configuration (service / route / consumer / key-auth)"
  curl -s -X POST "$ADMIN/services" -d name=poc-service -d url=http://mock:8080 >/dev/null
  curl -s -X POST "$ADMIN/services/poc-service/routes" -d name=poc-route -d "paths[]=$ROUTE_PATH" >/dev/null
  curl -s -X POST "$ADMIN/routes/poc-route/plugins" -d name=key-auth >/dev/null
  curl -s -X POST "$ADMIN/consumers" -d username=poc-user >/dev/null
  curl -s -X POST "$ADMIN/consumers/poc-user/key-auth" -d key="$API_KEY" >/dev/null
  ok "Seeded: 1 service, 1 route, 1 consumer, 1 key-auth plugin + credential"
}

validate(){
  local exp_s="$1" exp_r="$2" exp_c="$3"
  local s r c; s=$(entity_count services); r=$(entity_count routes); c=$(entity_count consumers)
  local ent_ok="PASS" ent="svc=$s route=$r cons=$c"
  if [ "$s" != "$exp_s" ] || [ "$r" != "$exp_r" ] || [ "$c" != "$exp_c" ]; then
    ent_ok="FAIL"; ent="$ent (expected svc=$exp_s route=$exp_r cons=$exp_c)"; fi
  wait_proxy || true   # let the router pick up the route before measuring
  local code_ok code_noauth
  code_ok=$(http_code "$PROXY$ROUTE_PATH/get" apikey "$API_KEY")
  code_noauth=$(http_code "$PROXY$ROUTE_PATH/get")
  local traf="200(key)=$code_ok 401(no-key)=$code_noauth" traf_ok="PASS"
  { [ "$code_ok" != "200" ] || [ "$code_noauth" != "401" ]; } && traf_ok="FAIL"
  local overall="PASS"; { [ "$ent_ok" = "FAIL" ] || [ "$traf_ok" = "FAIL" ]; } && overall="FAIL"
  echo "$ent|$traf|$overall"
}

write_results(){
  local note="${1:-}"
  { echo "{"; echo "  \"generated\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","; echo "  \"scenario\": \"direct 3.4.2 -> 3.9.2-patch\","; echo "  \"note\": \"${note}\","; echo "  \"steps\": ["
    local n=${#ROWS[@]} idx=0
    for row in "${ROWS[@]}"; do IFS='|' read -r l img v m e t s <<<"$row"; idx=$((idx+1)); local c=","; [ "$idx" -eq "$n" ] && c=""
      printf '    {"label":"%s","image":"%s","version":"%s","migrations":"%s","entities":"%s","traffic":"%s","status":"%s"}%s\n' "$l" "$img" "$v" "$m" "$e" "$t" "$s" "$c"; done
    echo "  ]"; echo "}"; } > "$RESULTS_JSON"
  { echo "# Kong Upgrade PoC — DIRECT jump results"; echo; echo "_Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)_"; [ -n "$note" ] && echo && echo "> $note"; echo
    echo "| Step | Image | kong version | Migrations | Entities survived | Traffic | Result |"
    echo "|------|-------|--------------|-----------|-------------------|---------|--------|"
    for row in "${ROWS[@]}"; do IFS='|' read -r l img v m e t s <<<"$row"; echo "| $l | \`$img\` | $v | $m | $e | $t | $s |"; done; } > "$RESULTS_MD"
  log "Wrote $RESULTS_JSON and $RESULTS_MD"
}

if [ "${1:-}" = "clean" ]; then log "Tearing down"; dc down -v; ok "Done."; exit 0; fi

log "Kong DIRECT-jump PoC starting (3.4.2 -> $TARGET_LABEL)"
have docker || { echo "docker not found"; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose v2 not found"; exit 1; }
have curl || { echo "curl not found"; exit 1; }

log "Clean slate: docker compose down -v"; dc down -v >>"$MASTER" 2>&1
log "Starting Postgres + mock upstream"; export KONG_IMAGE="$BOOTSTRAP_IMAGE"; dc up -d db mock >>"$MASTER" 2>&1
for i in $(seq 1 30); do dc exec -T db pg_isready -U kong -d kong >/dev/null 2>&1 && break; sleep 2; done
ok "Postgres + mock are up"

log "=== BOOTSTRAP: $BOOTSTRAP_LABEL ($BOOTSTRAP_IMAGE) ==="
export KONG_IMAGE="$BOOTSTRAP_IMAGE"
log "Running: kong migrations bootstrap"
dc run --rm kong kong migrations bootstrap 2>&1 | tee "$LOGDIR/00-bootstrap-migrations.log" >>"$MASTER"
[ "${PIPESTATUS[0]}" -eq 0 ] || die "bootstrap migrations failed"
start_kong
BVER="$(kong_version)"; ok "Kong $BOOTSTRAP_LABEL running — kong version: $BVER"; echo "$BVER" > "$LOGDIR/00-version.txt"
seed_config
BASE_S=$(entity_count services); BASE_R=$(entity_count routes); BASE_C=$(entity_count consumers)
log "Baseline entities: svc=$BASE_S route=$BASE_R cons=$BASE_C"
IFS='|' read -r b_ent b_traf b_ok <<<"$(validate "$BASE_S" "$BASE_R" "$BASE_C")"
{ echo "=== $BOOTSTRAP_LABEL ==="; echo "kong version: $BVER"; echo "entities: $b_ent"; echo "traffic: $b_traf"; echo "result: $b_ok"; } | tee "$LOGDIR/00-validate.log" >>"$MASTER"
add_row "$BOOTSTRAP_LABEL" "$BOOTSTRAP_IMAGE" "$BVER" "bootstrap OK" "$b_ent" "$b_traf" "$b_ok"

log "=== DIRECT JUMP: $BOOTSTRAP_LABEL -> $TARGET_LABEL ($TARGET_IMAGE) ==="
export KONG_IMAGE="$TARGET_IMAGE"
# No `stop` needed: `migrations up` is non-destructive (current Kong keeps
# serving); `docker compose up -d kong` recreates the container with the new image.
log "Running: kong migrations up   (image: $TARGET_IMAGE)   — current Kong stays up"
dc run --rm kong kong migrations up 2>&1 | tee "$LOGDIR/01-${TARGET_LABEL}-up.log" >>"$MASTER"
[ "${PIPESTATUS[0]}" -eq 0 ] || die "migrations up failed (direct jump)"
log "Recreating Kong with new image ($TARGET_IMAGE)"
start_kong
log "Running: kong migrations finish"
dc run --rm kong kong migrations finish 2>&1 | tee "$LOGDIR/01-${TARGET_LABEL}-finish.log" >>"$MASTER"
[ "${PIPESTATUS[0]}" -eq 0 ] || die "migrations finish failed (direct jump)"
VER="$(kong_version)"; echo "$VER" > "$LOGDIR/01-${TARGET_LABEL}-version.txt"
if echo "$VER" | grep -q "$TARGET_EXPECT"; then ok "Running — kong version: $VER (matches $TARGET_EXPECT)"; migstat="up+finish OK"; else warn "kong version '$VER' != expected '$TARGET_EXPECT'"; migstat="up+finish OK (ver?)"; fi
IFS='|' read -r ent traf res <<<"$(validate "$BASE_S" "$BASE_R" "$BASE_C")"
{ echo "=== $TARGET_LABEL (direct) ==="; echo "image: $TARGET_IMAGE"; echo "kong version: $VER"; echo "entities: $ent"; echo "traffic: $traf"; echo "result: $res"; } | tee "$LOGDIR/01-${TARGET_LABEL}-validate.log" >>"$MASTER"
add_row "$TARGET_LABEL" "$TARGET_IMAGE" "$VER" "$migstat" "$ent" "$traf" "$res"

write_results "completed (direct jump)"

echo | tee -a "$MASTER"; log "================= DIRECT PoC SUMMARY ================="
printf '%-14s %-12s %-22s %-8s\n' "STEP" "VERSION" "ENTITIES" "RESULT" | tee -a "$MASTER"
allpass="yes"
for row in "${ROWS[@]}"; do IFS='|' read -r l img v m e t s <<<"$row"; printf '%-14s %-12s %-22s %-8s\n' "$l" "$v" "$e" "$s" | tee -a "$MASTER"; [ "$s" != "PASS" ] && allpass="no"; done
echo | tee -a "$MASTER"
if [ "$allpass" = "yes" ]; then ok "DIRECT JUMP PASSED — 3.4.2 migrated straight to $TARGET_LABEL"; else warn "Direct jump had failures — see $RESULTS_MD"; fi

if have python3 && python3 -c 'import PIL' >/dev/null 2>&1; then
  log "Rendering PNG screenshots from logs"; python3 "$HERE/render_results.py" "$LOGDIR" && ok "PNGs in $LOGDIR/img/"
else warn "python3 + Pillow not found — skipping PNG rendering (pip3 install pillow)"; fi
log "Done. Logs in: $LOGDIR"
echo "Send the 'logs-direct/' folder back to finalize the direct-jump results."
