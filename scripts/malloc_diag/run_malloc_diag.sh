#!/bin/bash
# Malloc-diagnostics run on a dedicated Simulator (FEAT-261030-03).
#
# Looks for the heap misuse behind the BoringSSL teardown abort
# ("pointer being freed was not allocated" under boringssl_session_destroy)
# by running the app under one malloc variant and one workload:
#
#   variant   base      no malloc diagnostics (the control)
#             scribble  MallocScribble + MallocPreScribble + MallocGuardEdges +
#                       MallocErrorAbort: freed memory is filled with 0x55, so a
#                       use-after-free reads garbage instead of the old value
#             gmalloc   Guard Malloc (libgmalloc): every allocation on its own
#                       page, freed pages unmapped - a use-after-free or a
#                       double free faults at the access, in the guilty frame
#   scenario  llm           LLM streaming only, against mock_tls_llm.py, which
#                           breaks connections on a schedule (reset, truncate,
#                           idle close, stall, TLS abort); no node
#             node-hybrid   the same, plus a node workload in iSH (node's
#                           default mode)
#             node-jitless  the same with ISH_NODE_MODE=jitless
#
# Usage: run_malloc_diag.sh <variant> <scenario> [prompts] [out-dir]
# Env:   MINIS_APP   the Simulator build (default build/DerivedData-sim-fix08/...)
#        SIM_NAME    the dedicated Simulator's name (default "Minis MallocDiag";
#                    created on first use, never another Simulator)
#
# Install only (in place), never uninstall or erase. The Simulator's own app
# data is the only data this touches.
set -u
VARIANT=${1:?variant: base|scribble|gmalloc}
SCENARIO=${2:?scenario: llm|node-hybrid|node-jitless}
PROMPTS=${3:-24}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${4:-$ROOT/build/malloc-diag/$(date +%Y%m%d-%H%M%S)-$VARIANT-$SCENARIO}
APP=${MINIS_APP:-$ROOT/build/DerivedData-sim-fix08/Build/Products/Debug-iphonesimulator/Minis.app}
SIM_NAME=${SIM_NAME:-Minis MallocDiag}
BUNDLE=com.openminis.app
# Free ports, picked now: a Simulator shares the Mac's loopback, where the
# usual ones are often taken by an iproxy / tunnel to a real device - an RPC
# sent there would reach that device instead.
free_port() { python3 -c "import socket;s=socket.socket();s.bind(('127.0.0.1',0));print(s.getsockname()[1])"; }
port_free() { ! lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1; }
DEBUG_PORT=${DEBUG_PORT:-$(free_port)}
RPC_PY="$ROOT/.claude/skills/debug-server/examples/minis_rpc.py"
mkdir -p "$OUT"
LOG="$OUT/run.log"
say() { echo "$(date +%H:%M:%S) $*" | tee -a "$LOG"; }
rpc() { HOME="$OUT/rpchome" timeout "${RPC_TIMEOUT:-90}" python3 "$RPC_PY" --host "localhost:$DEBUG_PORT" "$@"; }
mkdir -p "$OUT/rpchome"

# --- the Simulator ---------------------------------------------------------
UDID=$(xcrun simctl list devices -j | python3 -c "
import json,sys
for rt, devs in json.load(sys.stdin)['devices'].items():
    for d in devs:
        if d['name'] == sys.argv[1] and d.get('isAvailable'): print(d['udid']); sys.exit()" "$SIM_NAME")
if [ -z "$UDID" ]; then
    # The newest iOS runtime, and the last iPhone it supports.
    read -r RUNTIME DEVTYPE < <(xcrun simctl list runtimes -j | python3 -c "
import json,sys; rs=[r for r in json.load(sys.stdin)['runtimes'] if r['platform']=='iOS' and r['isAvailable']]
r=sorted(rs, key=lambda r: r['version'])[-1]
phones=[d['identifier'] for d in r.get('supportedDeviceTypes',[]) if d.get('productFamily')=='iPhone']
print(r['identifier'], phones[-1] if phones else '')")
    UDID=$(xcrun simctl create "$SIM_NAME" "$DEVTYPE" "$RUNTIME" 2>>"$LOG") || { say "cannot create a Simulator ($DEVTYPE, $RUNTIME)"; exit 1; }
    say "created Simulator $SIM_NAME $UDID ($DEVTYPE)"
fi
xcrun simctl boot "$UDID" 2>/dev/null
xcrun simctl bootstatus "$UDID" -b >/dev/null 2>&1
say "simulator $SIM_NAME $UDID booted; variant=$VARIANT scenario=$SCENARIO prompts=$PROMPTS"

# --- the mock and its CA ---------------------------------------------------
# One mock port per Simulator, kept across runs: the app's provider keeps the
# URL it was given, and a running app may not pick up a changed one (seen
# under Guard Malloc: the update landed, requests still went to the old port).
PORT_FILE="$ROOT/build/malloc-diag/mock-port-$UDID"
MOCK_PORT=${MOCK_PORT:-$(cat "$PORT_FILE" 2>/dev/null)}
if [ -z "$MOCK_PORT" ] || ! port_free "$MOCK_PORT"; then
    [ -n "$MOCK_PORT" ] && say "mock port $MOCK_PORT is taken; picking another (the provider is re-pointed below)"
    MOCK_PORT=$(free_port)
fi
mkdir -p "$(dirname "$PORT_FILE")"; echo "$MOCK_PORT" > "$PORT_FILE"
CA_DIR="$ROOT/build/malloc-diag/ca"
python3 "$ROOT/scripts/malloc_diag/mock_tls_llm.py" --port $MOCK_PORT --ca-dir "$CA_DIR" > "$OUT/mock.log" 2>&1 &
MOCK_PID=$!
trap 'kill $MOCK_PID 2>/dev/null' EXIT
for _ in $(seq 1 30); do grep -q listening "$OUT/mock.log" && break; sleep 0.5; done
xcrun simctl keychain "$UDID" add-root-cert "$CA_DIR/ca.pem" 2>>"$LOG"

# --- install and launch under the variant ----------------------------------
xcrun simctl install "$UDID" "$APP" || { say "install failed"; exit 1; }
ENVS=(SIMCTL_CHILD_MINIS_DEBUG_PORT=$DEBUG_PORT)
case "$VARIANT" in
    base) ;;
    scribble) ENVS+=(SIMCTL_CHILD_MallocScribble=1 SIMCTL_CHILD_MallocPreScribble=1 SIMCTL_CHILD_MallocGuardEdges=1
                     SIMCTL_CHILD_MallocErrorAbort=1) ;;
    gmalloc) ENVS+=(SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib SIMCTL_CHILD_MALLOC_FILL_SPACE=1) ;;
    *) say "unknown variant $VARIANT"; exit 2 ;;
esac
START_EPOCH=$(date +%s)
alive() { kill -0 "$APP_PID" 2>/dev/null; }
launch_app() {
    env "${ENVS[@]}" xcrun simctl launch --terminate-running-process --stdout="$OUT/app.stdout" --stderr="$OUT/app.stderr" \
        "$UDID" "$BUNDLE" > "$OUT/launch.txt" 2>&1
    APP_PID=$(awk -F': ' '{print $2}' "$OUT/launch.txt" | tr -d ' \n')
    say "launched pid=$APP_PID env=${ENVS[*]}"
    # No RPC until the port's listener is this app process.
    local owner=""
    for _ in $(seq 1 120); do
        owner=$(lsof -nP -iTCP:$DEBUG_PORT -sTCP:LISTEN -t 2>/dev/null | head -1)
        [ -n "$owner" ] && break
        alive || break
        sleep 1
    done
    if [ "$owner" != "$APP_PID" ]; then
        say "port $DEBUG_PORT is held by pid '${owner:-none}', not the app ($APP_PID): stopping before any RPC"
        exit 3
    fi
    for _ in $(seq 1 60); do rpc debug.appInfo >/dev/null 2>&1 && break; alive || break; sleep 2; done
    alive || say "app died during launch"
}
launch_app

# JSON for the RPCs, built by python from argv (no braces for bash to expand).
J="$ROOT/scripts/malloc_diag/rpc_json.py"

# --- the mock provider -------------------------------------------------------
# Looked up by label after every launch: pointed at this run's mock port when
# it is there (the store may keep it across launches, with an older port),
# created when it is not.
provider_entry() {
    rpc chat.models.list 2>/dev/null | python3 -c "
import json,sys
r=json.load(sys.stdin).get('result',{})
for e in r.get('entries',[]):
    if e.get('modelId')=='mock-malloc-diag' or 'mock-malloc-diag' in json.dumps(e):
        print(e.get('id') or e.get('entryId') or ''); break"
}
ENTRY=""
if alive; then
    read -r INST CUR_URL < <(rpc provider.instances.list 2>/dev/null | python3 -c "
import json,sys
r=json.load(sys.stdin).get('result',{})
i=next((i for i in r.get('instances',[]) if i.get('label')=='Malloc diag mock'), {})
print(i.get('id',''), i.get('customBaseURL',''))")
    if [ -n "$INST" ] && [ "$CUR_URL" != "https://localhost:$MOCK_PORT" ]; then
        rpc provider.instances.update "$(python3 "$J" update "$INST" "https://localhost:$MOCK_PORT")" >> "$LOG" 2>&1
        say "mock provider instance=$INST re-pointed $CUR_URL -> port $MOCK_PORT; relaunching so the app uses it"
        launch_app
    fi
    ENTRY=$(provider_entry)
    if [ -z "$ENTRY" ]; then
        INST=$(rpc provider.instances.create "$(python3 "$J" create "https://localhost:$MOCK_PORT")" \
            | python3 -c "import json,sys;d=json.load(sys.stdin);d=d.get('result',d);print(d.get('id') or d.get('instance',{}).get('id',''))")
        rpc provider.models.add "$(python3 "$J" model "$INST")" >> "$LOG" 2>&1
        ENTRY=$(provider_entry)
        say "mock provider instance=$INST entry=$ENTRY"
    fi
    [ -n "$ENTRY" ] || { say "no model entry for the mock: stopping"; rpc chat.models.list > "$OUT/models.json" 2>&1; exit 4; }
fi

# --- the node workload ------------------------------------------------------
NODE_JS='let t=Date.now(),n=0;const z=require("zlib"),c=require("crypto");
while(Date.now()-t<'"${NODE_SECONDS:-5}"'000){const a=[];for(let i=0;i<2000;i++)a.push({i,s:"x".repeat(i%97),b:Buffer.alloc(i%512)});
const j=JSON.stringify(a);z.gunzipSync(z.gzipSync(j));c.createHash("sha256").update(j).digest("hex");/(x+)+y/.test("x".repeat(18));n++}
console.log("node rounds",n,process.version)'
node_round() {
    local prefix=""
    [ "$SCENARIO" = node-jitless ] && prefix="ISH_NODE_MODE=jitless "
    # Short rounds: the debug server drops a shellExecute call that runs much
    # past a minute (RemoteDisconnected), so many 5 s rounds, not one long one.
    RPC_TIMEOUT=75 rpc debug.shellExecute "$(python3 "$J" shell "${prefix}node -e '$NODE_JS'" 60)" >> "$OUT/node.log" 2>&1
}
# iSH boots lazily (Terminal or a chat turn), so this runs after the first prompt.
start_node() {
    say "iSH: make sure node is there, then loop it ($SCENARIO)"
    for _ in 1 2 3 4 5; do
        rpc debug.shellExecute "$(python3 "$J" shell 'command -v node || apk add nodejs >/dev/null 2>&1; node --version' 600)" \
            >> "$OUT/node.log" 2>&1 && grep -qE 'v[0-9]+\.[0-9]+' "$OUT/node.log" && break
        sleep 5
    done
    ( while [ -f "$OUT/.running" ]; do node_round; done ) &
    NODE_LOOP=$!
}

# --- the LLM loop -----------------------------------------------------------
touch "$OUT/.running"
SESSION=""
PAR_PIDS=()
for i in $(seq 1 "$PROMPTS"); do
    alive || { say "app is gone before prompt $i"; break; }
    R=$(rpc chat.prompt "$(python3 "$J" prompt "malloc diag prompt $i, reply briefly" "$ENTRY" "$SESSION")" 2>&1)
    [ -z "$SESSION" ] && SESSION=$(echo "$R" | python3 -c "import json,sys
try: d=json.load(sys.stdin); d=d.get('result',d); print(d.get('sessionId',''))
except Exception: print('')")
    say "prompt $i: $(echo "$R" | tr -d '\n' | grep -oE '"(isRunning|error|message|lastMessage)"[^,]*' | head -3 | tr '\n' ' ')"
    [ "$i" = 1 ] && [ "$SCENARIO" != llm ] && start_node
    # Every 4th: two at once in a new session, sharing the pooled connection.
    if [ $((i % 4)) -eq 0 ]; then
        rpc chat.prompt "$(python3 "$J" prompt "parallel $i" "$ENTRY" "")" >/dev/null 2>&1 &
        PAR_PIDS+=($!)
    fi
    sleep $((RANDOM % 4))
done
for p in "${PAR_PIDS[@]}"; do wait "$p" 2>/dev/null; done
rm -f "$OUT/.running"
[ -n "${NODE_LOOP:-}" ] && { sleep 2; kill "$NODE_LOOP" 2>/dev/null; }

# --- collect ----------------------------------------------------------------
if alive; then
    say "app alive at the end"
    rpc debug.crashDiag.list > "$OUT/crashdiag-list.json" 2>&1
    CUR=$(python3 -c "import json;d=json.load(open('$OUT/crashdiag-list.json'));d=d.get('result',d)
print(next((i['id'] for i in d.get('items',[]) if i.get('kind')=='current'), ''))" 2>/dev/null)
    [ -n "$CUR" ] && rpc debug.crashDiag.read "{\"id\":\"$CUR\"}" > "$OUT/breadcrumbs-current.json" 2>&1
else
    say "APP DIED (pid $APP_PID)"
fi
DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data 2>/dev/null)
cp "$DATA/Library/Logs/diag-probes.log" "$OUT/" 2>/dev/null
cp "$DATA/Library/Application Support/last_crash_context.txt" "$OUT/" 2>/dev/null
find ~/Library/Logs/DiagnosticReports -name 'Minis*' -newermt "@$START_EPOCH" -exec cp {} "$OUT/" \; 2>/dev/null
kill $MOCK_PID 2>/dev/null; sleep 1
{
    echo "variant=$VARIANT scenario=$SCENARIO prompts=$PROMPTS udid=$UDID"
    echo "app_alive_at_end=$(alive && echo yes || echo no)"
    echo "crash_reports=$(ls "$OUT"/Minis*.ips 2>/dev/null | wc -l | tr -d ' ')"
    N=$(grep -c ' mode=' "$OUT/mock.log")
    echo "mock: $N requests $( [ "$N" -eq 0 ] && echo '(INVALID RUN: nothing reached the mock)')"
    echo "mock modes: $(grep -o 'mode=[a-z_]*' "$OUT/mock.log" | sort | uniq -c | tr -s ' ' | tr '\n' ' ')$(grep -c tls_abort "$OUT/mock.log") tls_abort"
    echo "stderr malloc diagnostics: $(grep -cE 'malloc: \*\*\*|GuardMalloc\[|pointer being freed|was not allocated|heap corruption' "$OUT/app.stderr" 2>/dev/null)"
    grep -iE 'malloc: \*\*\*|GuardMalloc\[|pointer being freed|was not allocated|corrupt' "$OUT/app.stderr" 2>/dev/null | sort | uniq -c | sort -rn | head -10
    echo "node: $(grep -c 'node rounds' "$OUT/node.log" 2>/dev/null) rounds finished"
    echo "net.fail breadcrumbs: $(grep -o ' net\.fail ' "$OUT/breadcrumbs-current.json" 2>/dev/null | wc -l | tr -d ' ')  net.pool retire: $(grep -o ' net\.pool retire' "$OUT/breadcrumbs-current.json" 2>/dev/null | wc -l | tr -d ' ')"
} | tee "$OUT/summary.txt"
say "out: $OUT"
