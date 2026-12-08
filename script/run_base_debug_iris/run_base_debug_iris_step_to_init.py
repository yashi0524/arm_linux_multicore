#!/usr/bin/env python3
"""run_base_debug_iris_step_to_init.py — step a `make run-base-debug` FVP (halted, Iris
on port 7100) from wherever it is to Linux userspace (`Run /init`), with
both cores interleaved so SMP bring-up works, printing each boot milestone
as it appears on the UART. Then disconnects, leaving the model halted.

Layer 3 (top) of the run-base-debug Iris scripts.
Layers (each calls the one below):
    script/2_run_base_debug_iris.sh     launcher: start/reuse the DUT, wait for its port, run a client
    run_base_debug_iris_<task>.py       one-shot CLI wrappers (step_to_init, break_tfa, find_efi_stub)
    run_base_debug_iris_targets.py      "get the model to X" functions
    run_base_debug_iris_connect.py      Iris connection, cpu0/cpu1, stepping helpers
    (the .py layers live in script/run_base_debug_iris/)

    script/2_run_base_debug_iris.sh step_to_init [chunk] [slice]      # launches/reuses the model, waits
    python3 script/run_base_debug_iris/run_base_debug_iris_step_to_init.py build/run_base_debug.log [chunk] [slice]   # model already up

chunk: instructions per core between UART checks (default 20M)
slice: round-robin slice for step_interleaved() (default 1M)
Only UART output produced after the script starts counts.
Exit status: 0 = reached /init, 1 = wall-time limit, 2 = a step got no answer.

Command-line wrapper around run_base_debug_iris_targets.step_to_init(); for interactive
use, `ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py` then `from run_base_debug_iris_targets import *`.
Verified 2026-11-23: reset -> /init with 2 CPUs in ~104 s wall time.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_base_debug_iris_targets as it  # noqa: E402

if len(sys.argv) < 2:
    sys.exit(__doc__)
it.set_uart_log(sys.argv[1])
chunk = int(sys.argv[2]) if len(sys.argv) > 2 else 20_000_000
slice_ = int(sys.argv[3]) if len(sys.argv) > 3 else 1_000_000
try:
    ok = it.step_to_init(chunk=chunk, slice_=slice_)
except it.StepTimeout as e:
    print(f"STEP TIMEOUT: {e}", flush=True)
    os._exit(2)                     # don't touch the busy connection again
it.model.release()
print("released; model left halted", flush=True)
sys.exit(0 if ok else 1)
