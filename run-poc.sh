#!/usr/bin/env bash
# =============================================================================
# Kong Gateway upgrade PoC — in-place migration chain
#
#   3.4.2 -> 3.5.0 -> 3.6.1 -> 3.7.1 -> 3.8.0 -> 3.9.2 (patched image)
#
# Kong officially guarantees upgrades only between ADJACENT minor versions, so
# this PoC steps through every minor. At each step it runs the two-phase
# migration (`kong migrations up` + `kong migrations finish`) against ONE
# persistent Postgres, then verifies that:
#   (1) migrations succeed
#   (2) `kong version` reports the expected version
#   (3) seeded entities (service/route/consumer/key-auth) SURVIVE the migration
#   (4) real proxied traffic still returns 200 (with API key) / 401 (without)
#
# All output is tee'd into ./logs/. A machine-readable ./logs/results.json and a
# human-readable ./logs/results.md are written at the end. If python3 + Pillow
# are present, ./render_results.py turns the logs into PNG "screenshots".
#
# Usage:
#   ./run-poc.sh           # run the full PoC
#   ./run-poc.sh clean     # tear everything down (containers + DB volume)
# =============================================================================
set -uo pipefail

# ---- config ----------------------------------------------------------------
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"

ADMIN="http://localhost:8001"
PROXY="http://localhost:8000"
ROUTE_PATH="/poc"
API_KEY="poc-secret-key"
LOGDIR="$HERE/logs"

BOOTSTRAP_IMAGE="kong:3.4.2"
BOOTSTRAP_LABEL="3.4.2"

# Upgrade steps: "label|image|expected_version_prefix"
# Edit the patch levels / final image here if needed.
STEPS=(
  "3.5.0|kong:3.5.0|3.5"
  "3.6.1|kong:3.6.1|3.6"
  "3.7.1|kong:3.7.1|3.7"
  "3.8.0|kong:3.8.0|3.8"
  "3.9.2-patch|suriyaruk/kong-oss-3.9.2-patch:3.9.2-1.31.1.1-rpm|3.9.2"
)

# ---- pretty logging --------------------------------------------------------
c_reset=$'\e[0m'; c_blue=$'\e[1;34m'; c_grn=$'\e[1;32m'; c_red=$'\e[1;31m'; c_yel=$'\e[1;33m'
MASTER="$LOGDIR/run.log"
mkdir -p "$LOGDIR"
: > "$MASTER"
log()  { echo "${c_blue}[$(date +%H:%M:%S)]${c_reset} $*" | tee -a "$MASTER"; }
ok()   { echo "${c_grn}  ✓ $*${c_reset}" | tee -a "$MASTER"; }
warn() { echo "${c_yel}  ! $*${c_reset}" | tee -a "$MASTER"; }
die()  { echo "${c_red}  ✗ $*${c_reset}" | tee -a "$MASTER"; finalize_fail "$*"; exit 1; }

# docker compose wrapper (Compose v2)
dc() { docker compose "$@"; }

# ---- results accumulation --------------------------------------------------
RESULTS_JSON="$LOGDIR/results.json"
RESULTS_MD="$LOGDIR/results.md"
declare -a ROWS=()   # each: label|image|version|migrations|entities|traffic|status

add_row() { ROWS+=("$1|$2|$3|$4|$5|$6|$7"); }

finalize_fail() {
  # Best-effort dump of whatever we have so far.
  write_results "FAILED: ${1:-unknown}"
}

# ---- helpers ---------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

count_ids() {  # reads JSON on stdin -> number of objects in .data
  if have python3; then
    python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(len(d.get("data",[])))
except Exception:
  print(-1)'
  else
    grep -o '"id"' | wc -l | tr -d ' '
  fi
}

entity_count() { curl -s "$ADMIN/$1" | count_ids; }

http_code() {  # http_code URL [headerKey] [headerVal]
  local url="$1"; shift
  if [ "$#" -ge 2 ]; then
    curl -s -o /dev/null -w '%{http_code}' -H "$1: $2" "$url"
  else
    curl -s -o /dev/null -w '%{http_code}' "$url"
  fi
}

wait_admin() {  # poll admin /status until 200 (timeout ~90s)
  local i
  for i in $(seq 1 45); do
    if [ "$(http_code "$ADMIN/status")" = "200" ]; then return 0; fi
    sleep 2
  done
  return 1
}

wait_proxy() {  # poll proxy until the seeded route is live (Kong rebuilds its
                # router from the DB on a timer, so a freshly-seeded route needs
                # a few seconds before the proxy serves it). 404 = not live yet.
  local i code
  for i in $(seq 1 20); do
    code=$(http_code "$PROXY$ROUTE_PATH/get")
    if [ "$code" != "404" ] && [ "$code" != "000" ]; then return 0; fi
    sleep 2
  done
  return 1
}

kong_version() {  # print running kong version string
  dc exec -T kong kong version 2>/dev/null | tr -d '\r' | head -1
}

start_kong() {  # start kong with current KONG_IMAGE, wait until ready
  dc up -d kong >>"$MASTER" 2>&1
  wait_admin || die "Kong admin API did not become ready at $ADMIN"
}

# ---- seed sample configuration (run once on 3.4.2) -------------------------
seed_config() {
  log "Seeding sample configuration (service / route / consumer / key-auth)"
  curl -s -X POST "$ADMIN/services" \
    -d name=poc-service -d url=http://mock:8080 >/dev/null
  curl -s -X POST "$ADMIN/services/poc-service/routes" \
    -d name=poc-route -d "paths[]=$ROUTE_PATH" >/dev/null
  curl -s -X POST "$ADMIN/routes/poc-route/plugins" \
    -d name=key-auth >/dev/null
  curl -s -X POST "$ADMIN/consumers" \
    -d username=poc-user >/dev/null
  curl -s -X POST "$ADMIN/consumers/poc-user/key-auth" \
    -d key="$API_KEY" >/dev/null
  ok "Seeded: 1 service, 1 route, 1 consumer, 1 key-auth plugin + credential"
}

# ---- validation: entities survived + traffic works -------------------------
# echoes "<entities-summary>|<traffic-summary>|<PASS|FAIL>"
validate() {
  local exp_s="$1" exp_r="$2" exp_c="$3"
  local s r c; s=$(entity_count services); r=$(entity_count routes); c=$(entity_count consumers)
  local ent_ok="PASS" ent="svc=$s route=$r cons=$c"
  if [ "$s" != "$exp_s" ] || [ "$r" != "$exp_r" ] || [ "$c" != "$exp_c" ]; then
    ent_ok="FAIL"; ent="$ent (expected svc=$exp_s route=$exp_r cons=$exp_c)"
  fi

  wait_proxy || true   # let the router pick up the route before measuring
  local code_ok code_noauth
  code_ok=$(http_code "$PROXY$ROUTE_PATH/get" apikey "$API_KEY")
  code_noauth=$(http_code "$PROXY$ROUTE_PATH/get")
  local traf_ok="PASS" traf="200(key)=$code_ok 401(no-key)=$code_noauth"
  if [ "$code_ok" != "200" ] || [ "$code_noauth" != "401" ]; then traf_ok="FAIL"; fi

  local overall="PASS"
  [ "$ent_ok" = "FAIL" ] && overall="FAIL"
  [ "$traf_ok" = "FAIL" ] && overall="FAIL"
  echo "$ent|$traf|$overall"
}

# ---- results writers -------------------------------------------------------
write_results() {
  local note="${1:-}"
  # JSON
  {
    echo "{"
    echo "  \"generated\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
    echo "  \"note\": \"${note}\","
    echo "  \"steps\": ["
    local n=${#ROWS[@]} idx=0
    for row in "${ROWS[@]}"; do
      IFS='|' read -r label image version mig ent traf status <<<"$row"
      idx=$((idx+1)); local comma=","; [ "$idx" -eq "$n" ] && comma=""
      printf '    {"label":"%s","image":"%s","version":"%s","migrations":"%s","entities":"%s","traffic":"%s","status":"%s"}%s\n' \
        "$label" "$image" "$version" "$mig" "$ent" "$traf" "$status" "$comma"
    done
    echo "  ]"
    echo "}"
  } > "$RESULTS_JSON"

  # Markdown
  {
    echo "# Kong Upgrade PoC — Results"
    echo
    echo "_Generated: $(date -u +%Y-%m-%dT%H:%M:%SZ)_"
    [ -n "$note" ] && echo && echo "> $note"
    echo
    echo "| Step | Image | kong version | Migrations | Entities survived | Traffic | Result |"
    echo "|------|-------|--------------|-----------|-------------------|---------|--------|"
    for row in "${ROWS[@]}"; do
      IFS='|' read -r label image version mig ent traf status <<<"$row"
      echo "| $label | \`$image\` | $version | $mig | $ent | $traf | $status |"
    done
  } > "$RESULTS_MD"

  log "Wrote $RESULTS_JSON and $RESULTS_MD"
}

# ---- teardown --------------------------------------------------------------
if [ "${1:-}" = "clean" ]; then
  log "Tearing down PoC (containers + DB volume)"
  dc down -v
  ok "Done."
  exit 0
fi

# ===========================================================================
# MAIN
# ===========================================================================
log "Kong upgrade PoC starting"
have docker || { echo "docker not found"; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose (v2) not found"; exit 1; }
have curl || { echo "curl not found on host"; exit 1; }

log "Clean slate: docker compose down -v"
dc down -v >>"$MASTER" 2>&1

log "Starting Postgres + mock upstream"
export KONG_IMAGE="$BOOTSTRAP_IMAGE"
dc up -d db mock >>"$MASTER" 2>&1
# wait for postgres
for i in $(seq 1 30); do
  if dc exec -T db pg_isready -U kong -d kong >/dev/null 2>&1; then break; fi
  sleep 2
done
ok "Postgres + mock are up"

# ---- bootstrap on 3.4.2 ----------------------------------------------------
log "=== BOOTSTRAP: $BOOTSTRAP_LABEL ($BOOTSTRAP_IMAGE) ==="
export KONG_IMAGE="$BOOTSTRAP_IMAGE"
log "Running: kong migrations bootstrap"
dc run --rm kong kong migrations bootstrap 2>&1 | tee "$LOGDIR/00-bootstrap-migrations.log" >>"$MASTER"
[ "${PIPESTATUS[0]}" -eq 0 ] || die "bootstrap migrations failed on $BOOTSTRAP_LABEL"
start_kong
BVER="$(kong_version)"; ok "Kong $BOOTSTRAP_LABEL running — kong version: $BVER"
echo "$BVER" > "$LOGDIR/00-version.txt"

seed_config
BASE_S=$(entity_count services); BASE_R=$(entity_count routes); BASE_C=$(entity_count consumers)
log "Baseline entities: svc=$BASE_S route=$BASE_R cons=$BASE_C"

IFS='|' read -r b_ent b_traf b_ok <<<"$(validate "$BASE_S" "$BASE_R" "$BASE_C")"
{ echo "=== $BOOTSTRAP_LABEL ==="; echo "kong version: $BVER"; echo "entities: $b_ent"; echo "traffic: $b_traf"; echo "result: $b_ok"; } | tee "$LOGDIR/00-validate.log" >>"$MASTER"
add_row "$BOOTSTRAP_LABEL" "$BOOTSTRAP_IMAGE" "$BVER" "bootstrap OK" "$b_ent" "$b_traf" "$b_ok"
[ "$b_ok" = "PASS" ] && ok "Bootstrap validation PASS" || warn "Bootstrap validation FAIL"

# ---- upgrade chain ---------------------------------------------------------
n=0
for spec in "${STEPS[@]}"; do
  n=$((n+1)); nn=$(printf '%02d' "$n")
  IFS='|' read -r label image exppref <<<"$spec"
  log "=== STEP $n: upgrade to $label ($image) ==="

  export KONG_IMAGE="$image"
  # No `stop` needed: `migrations up` is non-destructive and runs while the
  # current Kong keeps serving; `docker compose up -d kong` then recreates the
  # container with the new image in place.
  log "Running: kong migrations up   (image: $image)   — current Kong stays up"
  dc run --rm kong kong migrations up 2>&1 | tee "$LOGDIR/${nn}-${label}-up.log" >>"$MASTER"
  [ "${PIPESTATUS[0]}" -eq 0 ] || die "migrations up failed on $label"

  log "Recreating Kong with new image ($image)"
  start_kong

  log "Running: kong migrations finish"
  dc run --rm kong kong migrations finish 2>&1 | tee "$LOGDIR/${nn}-${label}-finish.log" >>"$MASTER"
  [ "${PIPESTATUS[0]}" -eq 0 ] || die "migrations finish failed on $label"
  VER="$(kong_version)"; echo "$VER" > "$LOGDIR/${nn}-${label}-version.txt"
  if echo "$VER" | grep -q "$exppref"; then
    ok "Running — kong version: $VER (matches $exppref)"
    migstat="up+finish OK"
  else
    warn "kong version '$VER' does not contain expected '$exppref'"
    migstat="up+finish OK (ver?)"
  fi

  IFS='|' read -r ent traf res <<<"$(validate "$BASE_S" "$BASE_R" "$BASE_C")"
  { echo "=== $label ==="; echo "image: $image"; echo "kong version: $VER";
    echo "entities: $ent"; echo "traffic: $traf"; echo "result: $res"; } \
    | tee "$LOGDIR/${nn}-${label}-validate.log" >>"$MASTER"
  add_row "$label" "$image" "$VER" "$migstat" "$ent" "$traf" "$res"
  if [ "$res" = "PASS" ]; then ok "Step $n ($label) validation PASS"; else warn "Step $n ($label) validation FAIL"; fi
done

write_results "completed"

# ---- summary ---------------------------------------------------------------
echo | tee -a "$MASTER"
log "================= PoC SUMMARY ================="
printf '%-12s %-12s %-8s %-22s %-8s\n' "STEP" "VERSION" "MIGR" "ENTITIES" "RESULT" | tee -a "$MASTER"
allpass="yes"
for row in "${ROWS[@]}"; do
  IFS='|' read -r label image version mig ent traf status <<<"$row"
  printf '%-12s %-12s %-8s %-22s %-8s\n' "$label" "$version" "OK" "$ent" "$status" | tee -a "$MASTER"
  [ "$status" != "PASS" ] && allpass="no"
done
echo | tee -a "$MASTER"
if [ "$allpass" = "yes" ]; then
  ok "ALL STEPS PASSED — full upgrade chain 3.4.2 -> 3.9.2-patch validated"
else
  warn "Some steps did not fully pass — see $RESULTS_MD"
fi

# ---- optional: render PNG screenshots from real logs -----------------------
if have python3 && python3 -c 'import PIL' >/dev/null 2>&1; then
  log "Rendering PNG screenshots from logs (python3 + Pillow detected)"
  python3 "$HERE/render_results.py" "$LOGDIR" && ok "PNGs written to $LOGDIR/img/"
else
  warn "python3 + Pillow not found — skipping PNG rendering."
  warn "Install with: pip3 install pillow   (or just screenshot your terminal / send the logs/ folder)"
fi

log "Done. Logs in: $LOGDIR"
echo "Send the whole 'logs/' folder back to finalize the PoC results document."
