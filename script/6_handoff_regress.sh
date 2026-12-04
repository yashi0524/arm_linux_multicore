#!/bin/bash
# Hand a published bundle to Codex: start `codex exec` in a detached tmux
# session, where it runs the regression and triages any failure.
#
# Usage (from anywhere):
#   script/6_handoff_regress.sh [sha]         start Codex (default: HEAD's bundle)
#   script/6_handoff_regress.sh --run <sha>   only run the regression (what Codex
#                                             runs; works without Codex too)
# Publish the bundle first with script/5_publish_artifacts.sh.
#
# Everything lands in regress/results/<sha>/:
#   summary.json            result of both boots, written by --run
#   uefi.log bwa.log        full model output;  *.txt: the short report of each
#   triage.md               written by Codex, only if something failed
#   codex.log               Codex's own output
# --run exit code: 0 = both PASS, 1 = a FAIL, 2 = no result / bad bundle.
#
# Codex is sandboxed: it can write only in that directory, has no network, and
# can't ask for more. The model runs fine there (checked 2026-12-03).

PROJ=$(cd "$(dirname "$0")/.." && pwd)
SELF=$PROJ/script/6_handoff_regress.sh
BOOT_TIMEOUT=300   # seconds per boot; a normal one takes about 1 minute
die() { echo "$*" >&2; exit 2; }

MODE=start
case "$1" in
    --run|--codex) MODE=${1#--}; shift; [ -n "$1" ] || die "--$MODE needs a bundle sha" ;;
    -*)            die "unknown option $1 (see the header of $SELF)" ;;
esac
SHA=${1:-$(git -C "$PROJ" rev-parse --short HEAD)}
BUNDLE=$PROJ/artifacts/$SHA
OUT=$PROJ/regress/results/$SHA
[ -f "$BUNDLE/MANIFEST" ] || die "no bundle artifacts/$SHA; publish it with script/5_publish_artifacts.sh"

run_regression() {
    local B=$BUNDLE/bin boot rc res t0 worst=0 runs=""
    mkdir -p "$OUT" && cd "$OUT" || exit 2
    [ -e summary.json ] && die "$OUT/summary.json already exists; not running again"
    (cd "$BUNDLE" && sha256sum -c --status MANIFEST) || die "artifacts/$SHA doesn't match its MANIFEST"

    export NOBUILD=1 ROOTFS_SQFS=$B/rootfs.squashfs BL1=$B/bl1.bin FIP=$B/fip.bin \
           UEFI_DIR=$B/uefi BASE_AXF=$B/linux-system.axf
    for boot in uefi bwa; do
        echo "=== $boot"
        t0=$SECONDS
        # Output to a file, not a pipe: the script leaves a `sleep` behind that
        # would hold a pipe open until its timeout.
        BOOT=$boot "$PROJ/script/1_run_base_ftrace.sh" "$OUT/$boot.log" $BOOT_TIMEOUT > $boot.txt 2>&1
        rc=$?
        cat $boot.txt
        case $rc in 0) res=PASS ;; 1) res=FAIL ;; *) res=NONE; rc=2 ;; esac
        [ $rc -gt $worst ] && worst=$rc
        runs+="${runs:+,}
    {\"boot\": \"$boot\", \"result\": \"$res\", \"seconds\": $((SECONDS - t0)), \"log\": \"$boot.log\"}"
    done
    case $worst in 0) res=PASS ;; 1) res=FAIL ;; *) res=NONE ;; esac
    # "scripts": the bundle has binaries only; the run scripts come from the
    # working tree, so record which version was used.
    cat > summary.json <<END
{
  "bundle": "$SHA",
  "scripts": "$(git -C "$PROJ" describe --always --dirty)",
  "result": "$res",
  "runs": [$runs
  ]
}
END
    echo "=== summary.json"
    cat summary.json
    exit $worst
}

run_codex() {
    cd "$OUT" || exit 2
    codex exec -C "$OUT" -s workspace-write \
        -c approval_policy=never \
        -c sandbox_workspace_write.network_access=false \
        -c sandbox_workspace_write.exclude_slash_tmp=true \
        -c sandbox_workspace_write.exclude_tmpdir_env_var=true \
        - <<END 2>&1 | tee codex.log
Run the regression for the published bundle $SHA and triage any failure.

1. Run this command once and wait until it exits:
     $SELF --run $SHA
   It boots an Arm FVP model twice. That normally takes 2 to 3 minutes, and up
   to $((2 * BOOT_TIMEOUT / 60)) minutes if a boot hangs. Little is printed meanwhile; keep waiting.
2. Its exit code and summary.json decide pass or fail, not your reading of the
   logs. Don't edit summary.json or the logs, and don't rerun to get a pass.
3. Exit code 0: reply with one line saying it passed. Don't write triage.md.
4. Any other exit code: read the logs here (uefi.log, bwa.log) and write
   triage.md with the boot that failed, the last boot stage it reached, the log
   lines that show it, and the likely cause. Mark what is a guess. You may read
   the source in $PROJ, but don't try to fix anything.
5. Write only in the current directory. Everything else is read-only.
END
    echo "codex exit=${PIPESTATUS[0]}" | tee -a codex.log
}

start() {
    local session=regress-$SHA tool
    for tool in codex tmux; do
        command -v $tool > /dev/null || die "$tool is not on PATH"
    done
    tmux has-session -t "=$session" 2>/dev/null && die "already running: tmux attach -t $session"
    [ -e "$OUT" ] && die "regress/results/$SHA already exists; delete it to run again"
    mkdir -p "$OUT"
    # -e PATH: a running tmux server would otherwise use its own, older PATH.
    tmux new-session -d -s "$session" -c "$OUT" -e "PATH=$PATH" "$SELF" --codex "$SHA" || exit 2
    cat <<END
Codex started on artifacts/$SHA.
  watch:   tmux attach -t $session     (detach: Ctrl-b d)
  stop:    tmux kill-session -t $session
  results: regress/results/$SHA/summary.json; the session closes when Codex is done
END
}

case $MODE in
    run)   run_regression ;;
    codex) run_codex ;;
    start) start ;;
esac
