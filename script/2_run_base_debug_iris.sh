#!/bin/bash
# 2_run_base_debug_iris.sh — layer 4 (top) of the run-base-debug Iris scripts:
# make sure a DUT is waiting for an Iris connection, then run a client on it.
#
#   1. check: is something already accepting connections on IRIS_HOST:IRIS_PORT?
#      yes -> reuse it (it continues from wherever it is; nothing restarts it)
#      no  -> launch one with DUT_LAUNCH (default: make run-base-debug), detached,
#             its output in DUT_LOG
#   2. wait until the port accepts connections (up to DUT_WAIT_S seconds;
#      fails early if the launched process exits first)
#   3. run the client: ipython3 -i on layer 1 (default), or a layer-3 script
#
# Layers (each calls the one below; the .py ones are in script/run_base_debug_iris/):
#   2_run_base_debug_iris.sh          this launcher: start/reuse the DUT, wait, call a client
#   run_base_debug_iris_<task>.py     one-shot CLI wrappers (step_to_init, break_tfa, find_efi_stub)
#   run_base_debug_iris_targets.py    "get the model to X" functions
#   run_base_debug_iris_connect.py    Iris connection, cpu0/cpu1, stepping helpers
#
# Usage (from anywhere):
#   script/2_run_base_debug_iris.sh                          # interactive: ipython3 -i ..._connect.py <log>
#   script/2_run_base_debug_iris.sh break_tfa [args...]      # python3 ..._break_tfa.py <log> [args...]
#   script/2_run_base_debug_iris.sh step_to_init [args...]
#   script/2_run_base_debug_iris.sh find_efi_stub
#   script/2_run_base_debug_iris.sh --status                 # is the DUT up? (nothing launched)
#   script/2_run_base_debug_iris.sh --stop                   # stop the local model listening on IRIS_PORT
#
# Environment:
#   IRIS_HOST    localhost   where the DUT's Iris server is (also read by ..._connect.py)
#   IRIS_PORT    7100        its port (also passed to make, and read by ..._connect.py)
#   DUT_LAUNCH   make run-base-debug
#                            command that starts a DUT; run from the project root with
#                            IRIS_PORT set. "none": launch nothing, just wait (e.g. a
#                            platform that comes up on its own)
#   DUT_LOG      build/run_base_debug.log
#                            the launched DUT's stdout (UART); passed to the client for
#                            its UART helpers. When reusing a DUT this script didn't
#                            start, it is whatever that DUT writes, if anything.
#   DUT_WAIT_S   120         how long step 2 waits (a rebuild in make counts against it)
#
# A launched model keeps running after the client exits (left halted by the
# client), so the next call reuses it. Stop it with --stop.
# Exit status: the client's, or 3 = DUT not reachable in time, 4 = launch failed.

PROJ=$(cd "$(dirname "$0")/.." && pwd)
cd "$PROJ" || exit 4
source "$PROJ/script/0_env_var_setup.sh"

export IRIS_HOST=${IRIS_HOST:-localhost}
export IRIS_PORT=${IRIS_PORT:-7100}
DUT_LAUNCH=${DUT_LAUNCH:-make run-base-debug}
DUT_LOG=${DUT_LOG:-build/run_base_debug.log}
DUT_WAIT_S=${DUT_WAIT_S:-120}

is_local() { [[ $IRIS_HOST == localhost || $IRIS_HOST == 127.* ]]; }

# Is the port accepting connections? Locally, look at the listening sockets
# (no connection is opened, so the Iris server never sees a probe client).
# Remote DUT: open and close a TCP connection.
dut_up() {
    if is_local; then
        ss -ltn "sport = :$IRIS_PORT" | grep -q LISTEN
    else
        timeout 2 bash -c "exec 3<>/dev/tcp/$IRIS_HOST/$IRIS_PORT" 2>/dev/null
    fi
}

local_listener_pid() {
    ss -ltnpH "sport = :$IRIS_PORT" | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2
}

case "$1" in
    --status)
        if dut_up; then
            pid=$(is_local && local_listener_pid)
            echo "DUT up on $IRIS_HOST:$IRIS_PORT${pid:+ (pid $pid, $(ps -o comm= -p "$pid"))}"
            exit 0
        fi
        echo "nothing listening on $IRIS_HOST:$IRIS_PORT"; exit 3 ;;
    --stop)
        is_local || { echo "--stop only works for a local DUT (IRIS_HOST=$IRIS_HOST)" >&2; exit 2; }
        pid=$(local_listener_pid)
        [ -n "$pid" ] || { echo "nothing listening on port $IRIS_PORT"; exit 0; }
        echo "stopping pid $pid ($(ps -o comm= -p "$pid")) on port $IRIS_PORT"
        kill -INT "$pid"
        for _ in $(seq 1 10); do kill -0 "$pid" 2>/dev/null || exit 0; sleep 1; done
        kill "$pid"; exit 0 ;;
    -h|--help)
        sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
esac

# Pick the client before touching the DUT, so a typo launches nothing.
task=${1:-}
[ $# -gt 0 ] && shift
client=""
if [ -n "$task" ] && [ "$task" != ipython ]; then
    client=script/run_base_debug_iris/run_base_debug_iris_${task%.py}.py
    [ -f "$client" ] || client=$task                   # also accept a path
    [ -f "$client" ] || { echo "no such client: $task (try break_tfa, step_to_init, find_efi_stub)" >&2; exit 2; }
fi

# --- 1. reuse or launch -------------------------------------------------------
launched_pid=""
if dut_up; then
    echo "[1/3] DUT already up on $IRIS_HOST:$IRIS_PORT: reusing it (state is wherever it was left)"
elif [ "$DUT_LAUNCH" = none ]; then
    echo "[1/3] nothing on $IRIS_HOST:$IRIS_PORT; DUT_LAUNCH=none, so waiting for the DUT to come up"
else
    mkdir -p "$(dirname "$DUT_LOG")"
    echo "[1/3] nothing on $IRIS_HOST:$IRIS_PORT: launching '$DUT_LAUNCH' (output: $DUT_LOG)"
    # setsid: own session, no controlling terminal, so it outlives this
    # script and Ctrl-C in this terminal goes to the client only.
    # IRIS_PORT reaches make through the environment (Makefile: IRIS_PORT ?= 7100).
    setsid $DUT_LAUNCH > "$DUT_LOG" 2>&1 < /dev/null &
    launched_pid=$!
fi

# --- 2. wait ------------------------------------------------------------------
t0=$SECONDS
until dut_up; do
    if [ -n "$launched_pid" ] && ! kill -0 "$launched_pid" 2>/dev/null; then
        echo "launch failed: '$DUT_LAUNCH' exited before $IRIS_HOST:$IRIS_PORT came up. Last lines of $DUT_LOG:" >&2
        tail -5 "$DUT_LOG" >&2
        exit 4
    fi
    if (( SECONDS - t0 >= DUT_WAIT_S )); then
        echo "DUT not reachable on $IRIS_HOST:$IRIS_PORT after ${DUT_WAIT_S}s (DUT_WAIT_S)" >&2
        exit 3
    fi
    sleep 1
done
echo "[2/3] $IRIS_HOST:$IRIS_PORT up after $((SECONDS - t0))s"

# --- 3. client ----------------------------------------------------------------
if [ -z "$client" ]; then
    echo "[3/3] ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py $DUT_LOG"
    exec ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py "$DUT_LOG" "$@"
fi
echo "[3/3] python3 $client $DUT_LOG $*"
exec python3 "$client" "$DUT_LOG" "$@"
