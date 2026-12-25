#!/usr/bin/env bash
# A/A smoke suite runner: preflight, HeliumAASmokeUITests, event-log pull, case 20 reconciliation, report.
# See scripts/aa-smoke/README.md.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT/HeliumExample/HeliumExample.xcodeproj"
SCHEME="CI HeliumExample"
BUNDLE_ID="com.helium.example.ios"
TOOLS="$ROOT/scripts/aa-smoke"

usage() {
  cat <<USAGE
Usage:
  $0 --device <udid|name> [--lane live] [options]     signed iPhone (developer Mac)
  $0 --simulator <udid|booted> [--lane fixture|live]  iOS Simulator

Options:
  --lane live|fixture   live = Testing Org via HELIUM_API_KEY; fixture = local on-launch fixture (simulator only)
  --iterations N        repeat cases 1-3 N times each (default 1)
  --out DIR             run directory (default build/aa-smoke/<run-id>)
  --only TEST           run a single test method, e.g. testCase02WarmTrigger
  --skip-reconcile      skip case 20
  --team ID             DEVELOPMENT_TEAM override for device builds
  --allow-dirty         allow uncommitted changes (recorded in the report)

Environment:
  HELIUM_API_KEY                                    live lane API key (Testing Org)
  CLICKHOUSE_URL, CLICKHOUSE_USER, CLICKHOUSE_PASSWORD  live lane case 20 (read-only user)
  AA_TRIGGER_NP_CONTROL, AA_TRIGGER_NP_TREATMENT, AA_TRIGGER_SHOW_ONLY, AA_TRIGGER_FLAG_OFF,
  AA_TRIGGER_LEGACY_HOLDOUT, AA_TRIGGER_SECOND_TRY, AA_FLAG_OFF_API_KEY, AA_SECOND_TRY_BUTTON
                                                    trigger / paywall overrides
USAGE
}

MODE=""; TARGET=""; LANE=""; ITERATIONS=1; OUT=""; ONLY=""; RECONCILE=1; TEAM=""; ALLOW_DIRTY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) MODE=device; TARGET="$2"; shift 2 ;;
    --simulator) MODE=simulator; TARGET="$2"; shift 2 ;;
    --lane) LANE="$2"; shift 2 ;;
    --iterations) ITERATIONS="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --skip-reconcile) RECONCILE=0; shift ;;
    --team) TEAM="$2"; shift 2 ;;
    --allow-dirty) ALLOW_DIRTY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 2 ;;
  esac
done
[[ -n "$MODE" ]] || { usage; exit 2; }
if [[ -z "$LANE" ]]; then [[ "$MODE" == device ]] && LANE=live || LANE=fixture; fi
[[ "$LANE" == live || "$LANE" == fixture ]] || { echo "--lane must be live or fixture" >&2; exit 2; }
if [[ "$MODE" == device && "$LANE" == fixture ]]; then
  echo "the fixture lane serves 127.0.0.1 from this Mac and only runs on the simulator" >&2; exit 2
fi

RUN_ID="${AA_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 3)}"
OUT="${OUT:-$ROOT/build/aa-smoke/$RUN_ID}"
DIRTY="$(git -C "$ROOT" status --porcelain | wc -l | tr -d ' ')"
if [[ "$DIRTY" != 0 && "$ALLOW_DIRTY" != 1 ]]; then
  echo "preflight: working tree has $DIRTY uncommitted changes (use --allow-dirty)" >&2; exit 3
fi
if [[ -e "$OUT" && -n "$(ls -A "$OUT" 2>/dev/null)" ]]; then
  echo "preflight: $OUT already has results; pass a new --out" >&2; exit 3
fi
mkdir -p "$OUT"
RUN_ENV="$OUT/run.env"
: > "$RUN_ENV"
record() { printf '%s=%s\n' "$1" "$2" >> "$RUN_ENV"; }
fail() { echo "preflight: $*" >&2; record preflight_error "$*"; exit 3; }

record run_id "$RUN_ID"
record mode "$MODE"
record lane "$LANE"
record iterations "$ITERATIONS"
record started_at "$(date -u +%FT%TZ)"

# --- preflight -------------------------------------------------------------
record xcode "$(xcodebuild -version | tr '\n' ' ')"
record git_sha "$(git -C "$ROOT" rev-parse HEAD)"
record git_dirty "$DIRTY"
record sdk_version "$(sed -n 's/.*version *= *"\(.*\)".*/\1/p' "$ROOT/Sources/Helium/HeliumCore/BuildConstants.swift" | head -1)"

if [[ "$LANE" == live && -z "${HELIUM_API_KEY:-}" ]]; then fail "HELIUM_API_KEY (Testing Org) is required for the live lane"; fi

SIGNING_ARGS=()
if [[ "$MODE" == device ]]; then
  DEVICES_JSON="$OUT/devices.json"
  xcrun devicectl list devices --json-output "$DEVICES_JSON" >/dev/null
  DEVICE_INFO="$(python3 - "$DEVICES_JSON" "$TARGET" <<'PY'
import json, sys
devices = json.load(open(sys.argv[1]))["result"]["devices"]
target = sys.argv[2]
for d in devices:
    hw, props, conn = d.get("hardwareProperties", {}), d.get("deviceProperties", {}), d.get("connectionProperties", {})
    ids = {d.get("identifier"), hw.get("udid"), hw.get("serialNumber"), props.get("name")}
    if target in ids and hw.get("platform") == "iOS":
        print("\t".join([hw.get("udid", ""), props.get("name", ""), hw.get("marketingName", ""),
                         props.get("osVersionNumber", ""), conn.get("tunnelState", ""), conn.get("pairingState", "")]))
        break
PY
)"
  [[ -n "$DEVICE_INFO" ]] || fail "device '$TARGET' not found (xcrun devicectl list devices)"
  IFS=$'\t' read -r UDID NAME MODEL IOS TUNNEL PAIRING <<< "$DEVICE_INFO"
  [[ "$PAIRING" == paired ]] || fail "device $NAME is not paired ($PAIRING)"
  [[ "$TUNNEL" != unavailable ]] || fail "device $NAME is not connected (tunnel $TUNNEL)"
  LOCK_JSON="$OUT/lock-state.json"
  xcrun devicectl device info lockState --device "$UDID" --json-output "$LOCK_JSON" >/dev/null
  LOCKED="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["result"]; print(r.get("passcodeRequired", False))' "$LOCK_JSON")"
  [[ "$LOCKED" == False ]] || fail "device $NAME is locked; unlock it and keep it awake (Auto-Lock: Never)"
  IDENTITIES="$(security find-identity -v -p codesigning | grep -cE 'Apple Development|iPhone Developer' || true)"
  [[ "$IDENTITIES" -gt 0 ]] || fail "no Apple Development signing identity in the keychain"
  SIGNING_ARGS=(-allowProvisioningUpdates)
  [[ -n "$TEAM" ]] && SIGNING_ARGS+=("DEVELOPMENT_TEAM=$TEAM")
  DESTINATION="platform=iOS,id=$UDID"
else
  if [[ "$TARGET" == booted ]]; then
    UDID="$(xcrun simctl list devices booted -j | python3 -c 'import json,sys; d=[x for r in json.load(sys.stdin)["devices"].values() for x in r if x["state"]=="Booted"]; print(d[0]["udid"] if d else "")')"
    [[ -n "$UDID" ]] || fail "no booted simulator"
  else
    UDID="$TARGET"
    xcrun simctl bootstatus "$UDID" -b >/dev/null
  fi
  read -r NAME IOS <<< "$(xcrun simctl list devices -j | python3 -c '
import json, sys
udid = sys.argv[1]
for runtime, devices in json.load(sys.stdin)["devices"].items():
    for d in devices:
        if d["udid"] == udid:
            print(d["name"].replace(" ", "_"), runtime.rsplit(".", 1)[-1])
' "$UDID")"
  [[ -n "$NAME" ]] || fail "simulator $UDID not found"
  MODEL="simulator"; IOS="${IOS:-unknown}"
  SIGNING_ARGS=(CODE_SIGN_IDENTITY= CODE_SIGNING_REQUIRED=NO)
  DESTINATION="platform=iOS Simulator,id=$UDID"
fi
record udid "$UDID"
record device_name "$NAME"
record device_model "$MODEL"
record ios_version "$IOS"

# --- fixture lane ----------------------------------------------------------
FIXTURE_PID=""
RECORD_PID=""
cleanup() {
  [[ -n "$RECORD_PID" ]] && kill -INT "$RECORD_PID" 2>/dev/null && wait "$RECORD_PID" 2>/dev/null || true
  [[ -n "$FIXTURE_PID" ]] && kill "$FIXTURE_PID" 2>/dev/null || true
}
trap cleanup EXIT

API_ENDPOINT=""
API_KEY="${HELIUM_API_KEY:-}"
if [[ "$LANE" == fixture ]]; then
  FIXTURE="$OUT/fixture"
  mkdir -p "$FIXTURE"
  PORT="${AA_FIXTURE_PORT:-8743}"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=Helium AA Smoke Fixture CA" \
    -keyout "$FIXTURE/ca.key" -out "$FIXTURE/ca.pem" \
    -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -subj "/CN=127.0.0.1" -keyout "$FIXTURE/server.key" -out "$FIXTURE/server.csr" 2>/dev/null
  printf 'subjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n' > "$FIXTURE/ext.cnf"
  openssl x509 -req -in "$FIXTURE/server.csr" -CA "$FIXTURE/ca.pem" -CAkey "$FIXTURE/ca.key" -CAcreateserial \
    -days 2 -out "$FIXTURE/server.pem" -extfile "$FIXTURE/ext.cnf" 2>/dev/null
  xcrun simctl keychain "$UDID" add-root-cert "$FIXTURE/ca.pem"
  python3 "$TOOLS/fixture_server.py" --port "$PORT" --cert "$FIXTURE/server.pem" --key "$FIXTURE/server.key" \
    --capture "$FIXTURE/capture.jsonl" > "$FIXTURE/server.log" 2>&1 &
  FIXTURE_PID=$!
  for _ in $(seq 1 50); do
    curl -sf --cacert "$FIXTURE/ca.pem" "https://127.0.0.1:$PORT/health" >/dev/null && break
    sleep 0.2
  done
  curl -sf --cacert "$FIXTURE/ca.pem" "https://127.0.0.1:$PORT/health" >/dev/null || fail "fixture server did not start (see $FIXTURE/server.log)"
  API_ENDPOINT="https://127.0.0.1:$PORT/on-launch"
  API_KEY="aa-fixture-key"
fi
record api_endpoint "${API_ENDPOINT:-default (live)}"

# --- clean install ---------------------------------------------------------
if [[ "$MODE" == device ]]; then
  xcrun devicectl device uninstall app --device "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
else
  xcrun simctl uninstall "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
fi

# --- recording -------------------------------------------------------------
if [[ "$MODE" == simulator ]]; then
  xcrun simctl io "$UDID" recordVideo --codec h264 --force "$OUT/screen-recording.mp4" > "$OUT/recording.log" 2>&1 &
  RECORD_PID=$!
  record recording "screen-recording.mp4"
else
  record recording "start Control Center > Screen Recording on the device before the run; AirDrop it into $OUT"
fi

# --- tests -----------------------------------------------------------------
export TEST_RUNNER_AA_LANE="$LANE"
export TEST_RUNNER_AA_RUN_ID="$RUN_ID"
export TEST_RUNNER_AA_ITERATIONS="$ITERATIONS"
export TEST_RUNNER_AA_API_ENDPOINT="$API_ENDPOINT"
export TEST_RUNNER_HELIUM_API_KEY="$API_KEY"
for name in AA_TRIGGER_NP_CONTROL AA_TRIGGER_NP_TREATMENT AA_TRIGGER_SHOW_ONLY AA_TRIGGER_FLAG_OFF \
            AA_TRIGGER_LEGACY_HOLDOUT AA_TRIGGER_SECOND_TRY AA_FLAG_OFF_API_KEY AA_SECOND_TRY_BUTTON; do
  [[ -n "${!name:-}" ]] && export "TEST_RUNNER_$name=${!name}"
done

ONLY_TESTING="HeliumExampleUITests/HeliumAASmokeUITests"
[[ -n "$ONLY" ]] && ONLY_TESTING="$ONLY_TESTING/$ONLY"
set +e
xcodebuild test \
  -project "$PROJECT" -scheme "$SCHEME" \
  -destination "$DESTINATION" \
  -only-testing:"$ONLY_TESTING" \
  -parallel-testing-enabled NO \
  -resultBundlePath "$OUT/AASmoke.xcresult" \
  "${SIGNING_ARGS[@]}" > "$OUT/xcodebuild.log" 2>&1
XCODEBUILD_EXIT=$?
set -e
record xcodebuild_exit "$XCODEBUILD_EXIT"
grep -E "^Test Case .*(passed|failed|skipped)" "$OUT/xcodebuild.log" || tail -20 "$OUT/xcodebuild.log"

if [[ -n "$RECORD_PID" ]]; then
  kill -INT "$RECORD_PID" 2>/dev/null || true
  wait "$RECORD_PID" 2>/dev/null || true
  RECORD_PID=""
fi

# --- artifacts -------------------------------------------------------------
xcrun xcresulttool get test-results tests --path "$OUT/AASmoke.xcresult" > "$OUT/test-results.json" 2>/dev/null || true
xcrun xcresulttool export attachments --path "$OUT/AASmoke.xcresult" --output-path "$OUT/attachments" >/dev/null 2>&1 || true

mkdir -p "$OUT/events"
if [[ "$MODE" == device ]]; then
  xcrun devicectl device copy from --device "$UDID" --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
    --source "Documents/aa-smoke/$RUN_ID" --destination "$OUT/events" >/dev/null || echo "warning: could not pull event logs" >&2
else
  CONTAINER="$(xcrun simctl get_app_container "$UDID" "$BUNDLE_ID" data 2>/dev/null || true)"
  [[ -n "$CONTAINER" && -d "$CONTAINER/Documents/aa-smoke/$RUN_ID" ]] && cp -R "$CONTAINER/Documents/aa-smoke/$RUN_ID/." "$OUT/events/"
fi
python3 - "$OUT/events" "$OUT/event-timeline.json" <<'PY'
import glob, json, os, sys
timeline = []
for path in glob.glob(os.path.join(sys.argv[1], "**", "*.json"), recursive=True):
    log = json.load(open(path))
    for event in log.get("events", []):
        timeline.append(dict(event, case=log.get("case"), userId=log.get("userId")))
timeline.sort(key=lambda e: e.get("ts", 0))
json.dump(timeline, open(sys.argv[2], "w"), indent=1)
PY

RECONCILE_EXIT=0
if [[ "$RECONCILE" == 1 ]]; then
  set +e
  if [[ "$LANE" == fixture ]]; then
    python3 "$TOOLS/reconcile.py" --lane fixture --events "$OUT/events" --capture "$OUT/fixture/capture.jsonl" \
      --out "$OUT/reconciliation" --wait-seconds 30 --poll-seconds 5
  else
    python3 "$TOOLS/reconcile.py" --lane live --events "$OUT/events" --out "$OUT/reconciliation"
  fi
  RECONCILE_EXIT=$?
  set -e
fi
record reconcile_exit "$RECONCILE_EXIT"
record finished_at "$(date -u +%FT%TZ)"

python3 "$TOOLS/report.py" --run-dir "$OUT"
[[ "$XCODEBUILD_EXIT" == 0 && "$RECONCILE_EXIT" == 0 ]]
