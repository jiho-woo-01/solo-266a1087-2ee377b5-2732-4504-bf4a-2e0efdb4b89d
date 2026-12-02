#!/usr/bin/env bash
#
# Run an ORDINARY provisioning request and the SCRIPTED late-switch drill at
# the same time against one server. This is the scenario the fix targets:
#
#   * the ordinary drill is submitted through POST /api/v1/drills and follows
#     the global /control/policy (here: create/delete auto-success);
#   * the scripted drill is submitted through POST /control/scenarios/late-switch
#     and owns every create/delete result it needs, so the same global
#     auto-success policy cannot bind its first volume early, and a global
#     auto-delete failure cannot stall its first-zone capacity.
#
# Both requests are issued concurrently (background curl), then both flows are
# followed over the API until they are bound/cleaned. Exits non-zero if either
# flow does not reach its expected terminal state.
#
# Usage:
#   docker compose up --build          # in another terminal
#   bash scripts/parallel.sh
#   BASE_URL=http://127.0.0.1:8000 bash scripts/parallel.sh
set -euo pipefail

BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

GREEN='\033[1;32m'; CYAN='\033[1;36m'; BOLD='\033[1m'; OFF='\033[0m'
say() { printf '\n%b▶ %s%b\n' "$CYAN$BOLD" "$*" "$OFF"; }
ok()  { printf '%b✔ %s%b\n' "$GREEN" "$*" "$OFF"; }

jp() { python3 "$HERE/jsonpath.py" "$1" "$2"; }
api() { # method path [json-body]
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS --max-time 30 -X "$method" "$BASE_URL$path" \
      -H 'Content-Type: application/json' -d "$body"
  else
    curl -sS --max-time 30 -X "$method" "$BASE_URL$path"
  fi
}

for _ in $(seq 1 60); do
  curl -sf --max-time 2 "$BASE_URL/healthz" >/dev/null 2>&1 && break
  sleep 1
done

say "Reset and enable the global auto policy (create/delete success)"
api POST /control/reset >/dev/null
api PUT /control/policy \
  '{"create_mode":"success","create_delay_seconds":0.3,"delete_mode":"success","delete_delay_seconds":0.2}' \
  >/dev/null
ok "policy: create=success/0.3s, delete=success/0.2s (applies to ordinary ops only)"

say "Submit the ordinary drill AND the scripted drill concurrently"
# Ordinary drill: az-b, 10 GiB, 10s timeout -> just follows the auto policy.
api POST /api/v1/drills \
  '{"name":"parallel-ordinary","zones":["az-b"],"size_gib":10,"create_timeout_seconds":10}' \
  > "$TMP_DIR/ordinary.json" &
ORD_PID=$!
# Scripted drill: az-a first (must wait out its own timeout), az-b second.
api POST /control/scenarios/late-switch \
  '{"size_gib":10,"create_timeout_seconds":1.0,"late_success_delay_seconds":2.0,"delete_delay_seconds":0.2}' \
  > "$TMP_DIR/scripted.json" &
SCRIPT_PID=$!
wait "$ORD_PID"; wait "$SCRIPT_PID"

ORD_DID="$(jp "$TMP_DIR/ordinary.json" drill.drill_id)"
ORD_OP="$(jp "$TMP_DIR/ordinary.json" drill.attempts[0].create_op_id)"
SCR_DID="$(jp "$TMP_DIR/scripted.json" drill.drill_id)"
ok "ordinary drill=$ORD_DID (op=$ORD_OP, auto_resolve=$(jp "$TMP_DIR/ordinary.json" drill.auto_resolve_ops))"
ok "scripted drill=$SCR_DID (auto_resolve=$(jp "$TMP_DIR/scripted.json" drill.auto_resolve_ops))"

say "Wait for both flows"
ORD_BOUND=0; SCR_DONE=0
for _ in $(seq 1 240); do
  api GET "/api/v1/drills/$ORD_DID" > "$TMP_DIR/ord.json"
  [ "$(jp "$TMP_DIR/ord.json" drill.status)" = "bound" ] && ORD_BOUND=1
  api GET "/api/v1/drills/$SCR_DID" > "$TMP_DIR/scr.json"
  if [ "$(jp "$TMP_DIR/scr.json" drill.status)" = "bound" ] && \
     [ "$(jp "$TMP_DIR/scr.json" drill.attempts[0].state)" = "cleaned" ]; then SCR_DONE=1; fi
  [ "$ORD_BOUND" = "1" ] && [ "$SCR_DONE" = "1" ] && break
  sleep 0.1
done
[ "$ORD_BOUND" = "1" ] || { echo "ordinary drill did not bind in time" >&2; cat "$TMP_DIR/ord.json" >&2; exit 1; }
[ "$SCR_DONE" = "1" ] || { echo "scripted drill did not finish in time" >&2; cat "$TMP_DIR/scr.json" >&2; exit 1; }

ORD_ZONE="$(jp "$TMP_DIR/ord.json" drill.bound_zone)"
SCR_ZONE="$(jp "$TMP_DIR/scr.json" drill.bound_zone)"
[ "$ORD_ZONE" = "az-b" ] && ok "ordinary drill bound to az-b via the global policy" || { echo "ordinary bound_zone=$ORD_ZONE" >&2; exit 1; }
[ "$SCR_ZONE" = "az-b" ] && ok "scripted drill bound to its second zone az-b (first az-a attempt cleaned)" || { echo "scripted bound_zone=$SCR_ZONE" >&2; exit 1; }
[ "$(jp "$TMP_DIR/scr.json" drill.attempts[0].delete_failures)" = "0" ] \
  && ok "scripted late-volume delete confirmed by the script (no policy interference)" \
  || { echo "scripted delete was disturbed by the policy" >&2; exit 1; }

say "Capacity ledgers"
api GET /api/v1/zones > "$TMP_DIR/zones.json"
python3 - "$TMP_DIR/zones.json" <<'PY'
import json, sys
zones = json.load(open(sys.argv[1]))["zones"]
for z in zones:
    print(f"  {z['zone']}: capacity={z['capacity_gib']} held={z['held_gib']} free={z['free_gib']}")
held = {z["zone"]: z["held_gib"] for z in zones}
if held.get("az-a") != 0 or held.get("az-b") != 20:
    raise SystemExit(f"unexpected ledger after bind: {held}")
PY
ok "az-a=0 GiB (script cleaned its late volume), az-b=20 GiB (two bound volumes: ordinary + scripted)"

say "DELETE the ordinary bound volume: follows the global auto-success policy"
api DELETE "/api/v1/drills/$ORD_DID" >/dev/null
for _ in $(seq 1 60); do
  api GET "/api/v1/drills/$ORD_DID" > "$TMP_DIR/ord.json"
  [ "$(jp "$TMP_DIR/ord.json" drill.status)" = "deleted" ] && break
  sleep 0.1
done
[ "$(jp "$TMP_DIR/ord.json" drill.status)" = "deleted" ] \
  && ok "ordinary drill deleted automatically by the global policy" \
  || { echo "ordinary delete did not complete under auto policy" >&2; exit 1; }
api GET /api/v1/zones > "$TMP_DIR/zones.json"
python3 - "$TMP_DIR/zones.json" <<'PY'
import json, sys
held = {z["zone"]: z["held_gib"] for z in json.load(open(sys.argv[1]))["zones"]}
if held.get("az-a") != 0 or held.get("az-b") != 10:
    raise SystemExit(f"unexpected ledger after ordinary delete: {held}")
print(f"  ledger after ordinary delete: {held}")
PY

api PUT /control/policy '{"create_mode":"manual","delete_mode":"manual"}' >/dev/null
say "Parallel demo complete: ordinary and scripted provisioning coexisted."
