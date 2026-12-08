#!/usr/bin/env python3
"""run_base_debug_iris_find_efi_stub.py — find where EDK2 loads the kernel Image (a PE/COFF
UEFI application) on a `make run-base-debug` model, and so the runtime
address of the Linux EFI stub's entry point. Then disconnects.

Layer 3 (top) of the run-base-debug Iris scripts.
Layers (each calls the one below):
    script/2_run_base_debug_iris.sh     launcher: start/reuse the DUT, wait for its port, run a client
    run_base_debug_iris_<task>.py       one-shot CLI wrappers (step_to_init, break_tfa, find_efi_stub)
    run_base_debug_iris_targets.py      "get the model to X" functions
    run_base_debug_iris_connect.py      Iris connection, cpu0/cpu1, stepping helpers
    (the .py layers live in script/run_base_debug_iris/)

    script/2_run_base_debug_iris.sh find_efi_stub      # launches/reuses the model, waits
    python3 script/run_base_debug_iris/run_base_debug_iris_find_efi_stub.py build/run_base_debug.log   # model already up

Steps cpu0 until the stub prints "EFI stub: Booting Linux", then scans DRAM
at 64 KB steps for the arm64 Image header and checks the entry bytes against
the Image file. It prints the command to stop at the entry on a FRESH model
(the model is deterministic, so the address repeats as long as firmware,
Image and startup.nsh are unchanged). This model ends up past the entry.
Exit status: 0 = exactly one matching image found, 1 = not found,
2 = a step got no answer.

Command-line wrapper around run_base_debug_iris_targets.find_efi_stub(); for interactive
use, `ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py` then `from run_base_debug_iris_targets import *`.
Verified 2026-11-23: base 0xf4950000, entry 0xf6441578; the scan takes ~10 s.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_base_debug_iris_targets as it  # noqa: E402

if len(sys.argv) != 2:
    sys.exit(__doc__)
it.set_uart_log(sys.argv[1])
try:
    base, entry, name = it.find_efi_stub()
except it.StepTimeout as e:
    print(f"STEP TIMEOUT: {e}", flush=True)
    os._exit(2)
except RuntimeError as e:
    it.model.release()
    sys.exit(str(e))
it.model.release()
print(f"to stop there, restart the model and run:\n"
      f"  python3 script/run_base_debug_iris/run_base_debug_iris_break_tfa.py <log> {entry:#x} --space Hyp", flush=True)
