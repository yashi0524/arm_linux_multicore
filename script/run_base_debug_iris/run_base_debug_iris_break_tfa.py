#!/usr/bin/env python3
"""run_base_debug_iris_break_tfa.py — run a `make run-base-debug` model (Iris on port
7100) to a TF-A symbol or address and leave cpu0 halted there, then print
the EL3/EL2 state and the last TF-A console lines, and disconnect.

Layer 3 (top) of the run-base-debug Iris scripts.
Layers (each calls the one below):
    script/2_run_base_debug_iris.sh     launcher: start/reuse the DUT, wait for its port, run a client
    run_base_debug_iris_<task>.py       one-shot CLI wrappers (step_to_init, break_tfa, find_efi_stub)
    run_base_debug_iris_targets.py      "get the model to X" functions
    run_base_debug_iris_connect.py      Iris connection, cpu0/cpu1, stepping helpers
    (the .py layers live in script/run_base_debug_iris/)

    script/2_run_base_debug_iris.sh break_tfa [symbol] [image] [--space NAME] [--step N]      # launches/reuses the model, waits
    python3 script/run_base_debug_iris/run_base_debug_iris_break_tfa.py build/run_base_debug.log [symbol] [image] [--space NAME] [--step N]   # model already up

symbol: default bl31_entrypoint; or a raw address like 0x40059f0 (for
        code with no symbol of its own, e.g. inlined functions — find the
        address with `aarch64-linux-gnu-objdump -d <image>.elf`)
image:  bl1 | bl2 | bl31 (default bl31) — the ELF under
        build/tf-a/build/fvp/release/<image>/<image>.elf to resolve it in
--space: Iris memory space for the breakpoint. Default: the core's CURRENT
        space, which only works if the target runs in the same world/EL as
        where you are now. To stop across an exception return, name the
        target's space. Spaces are per exception level (space IDs, verified
        2026-11-23): `Secure Monitor` = `S` (EL3), `Hyp` (EL2), `Guest` = `N`
        (EL1/EL0; also for secure EL1 code). `Hyp` for BL33/EDK2/EFI stub.
        Physical spaces (`NP`, `SP`, ...) are rejected for code breakpoints.
        Example, BL31 -> BL33 hand-off:
            run_base_debug_iris_break_tfa.py <log> 0x88000000 --space Hyp
--step: instructions per step() call (default 1000000). The breakpoint
        ends a step early, so this only matters for how far past the target
        a missed breakpoint runs, and for the eret quirk: a step across
        BL31's secure -> non-secure eret uses up 2 extra counts, so --step 1
        or 2 there never completes, and --step 3 lands exactly on BL33 entry.

Only cpu0 is stepped: cpu1 stays powered off through TF-A and EDK2.
Exit status: 0 = stopped at the target, 1 = not reached, 2 = a step() call
got no answer (Iris client E_timeout, 10 s; the model is then free-running,
so restart it).

Command-line wrapper around run_base_debug_iris_targets.run_to() / show_regs(); for
interactive use, `ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py` then
`from run_base_debug_iris_targets import *`.
Verified 2026-11-23: bl31_entrypoint (0x04003000) hit after 16,927,003
instructions, right after "BL1: Booting BL31".
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run_base_debug_iris_targets as it  # noqa: E402


def take_opt(args, flag):
    if flag not in args:
        return None
    i = args.index(flag)
    if i + 1 >= len(args):
        sys.exit(f"{flag} needs a value")
    val = args[i + 1]
    del args[i:i + 2]
    return val


args = sys.argv[1:]
space = take_opt(args, "--space")
step = take_opt(args, "--step")
if step is not None and (not step.isdigit() or int(step) < 1):
    sys.exit("--step needs a positive instruction count")
step = int(step) if step else 1_000_000
if not args:
    sys.exit(__doc__)
it.set_uart_log(args[0])
target = args[1] if len(args) > 1 else "bl31_entrypoint"
image = args[2] if len(args) > 2 else "bl31"

try:
    addr = it.resolve(target, image)
except ValueError as e:
    it.model.release()
    sys.exit(str(e))
print(f"start: cpu0 PC={it.cpu0.get_pc():#x} ic={it.cpu0.get_instruction_count()}", flush=True)
print(f"target: {target} = {addr:#x} "
      f"({'raw address' if target.lower().startswith('0x') else image + '.elf'}), "
      f"breakpoint space: {space or 'current'}, step: {step}", flush=True)
try:
    hit = it.run_to(addr, space=space, step=step)
except it.StepTimeout as e:
    print(f"STEP TIMEOUT: {e}", flush=True)
    os._exit(2)                     # don't touch the busy connection again
except ValueError as e:             # e.g. breakpoint rejected in that memory space
    it.model.release()
    sys.exit(str(e))

it.show_regs()
print(f"cpu1 PC={it.cpu1.get_pc():#x}", flush=True)
it.uart_tail(4, prefixes=("NOTICE", "INFO", "WARNING", "ERROR"))
it.model.release()
print("released; cpu0 left halted", flush=True)
sys.exit(0 if hit else 1)
