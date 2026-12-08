"""run_base_debug_iris_targets.py — reusable "get the model to X" functions on top of
run_base_debug_iris_connect's connection, for a `make run-base-debug` model (UEFI flow).

Layer 2 of the run-base-debug Iris scripts.
Layers (each calls the one below):
    script/2_run_base_debug_iris.sh     launcher: start/reuse the DUT, wait for its port, run a client
    run_base_debug_iris_<task>.py       one-shot CLI wrappers (step_to_init, break_tfa, find_efi_stub)
    run_base_debug_iris_targets.py      "get the model to X" functions
    run_base_debug_iris_connect.py      Iris connection, cpu0/cpu1, stepping helpers
    (the .py layers live in script/run_base_debug_iris/)

Interactive (mix with manual stepping freely; nothing here disconnects):

    script/2_run_base_debug_iris.sh       # launches/reuses the model, waits, then:
    # = ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py build/run_base_debug.log
    # (run_base_debug_iris_connect.py, run as __main__, does `from run_base_debug_iris_targets import *`
    #  and set_uart_log(<its argument>) for you)
    >>> run_to("bl31_entrypoint"); show_regs()
    >>> cpu0.step(count=1); show_regs()                        # by hand
    >>> run_to(0x88000000, space="Hyp")                        # BL33 entry
    >>> find_efi_stub()                                        # where EDK2 loaded Image
    >>> step_to_init()                                         # on to Linux /init, both cores
    >>> model.release()                                        # when done

Every function continues from wherever the model is now; none restarts it.
The run_base_debug_* scripts (run_base_debug_iris_step_to_init.py, run_base_debug_iris_break_tfa.py,
run_base_debug_iris_find_efi_stub.py) are thin command-line wrappers around these.

Stepping caveats (verified 2026-11-23, see doc/how_to_debug.md):
- each cpu.step() runs only that core; use step_interleaved() once Linux
  brings cpu1 up (step_to_init does);
- a step across BL31's secure -> non-secure eret uses up 2 extra counts:
  count 1 or 2 never completes (client E_timeout after 10 s, cpu0 then
  free-runs) -> StepTimeout here; restart the model if you see it;
- a breakpoint only fires in the memory space it was set in (default: the
  core's current one) -> pass space="Hyp" for BL33/EDK2/EFI-stub targets.
"""
import os
import struct
import subprocess
import time

from run_base_debug_iris_connect import model, cpu0, cpu1, CPUS, halt_all, step_interleaved, dump_mem  # noqa: F401
import iris.error  # on sys.path once run_base_debug_iris_connect is imported

__all__ = ["model", "cpu0", "cpu1", "CPUS", "halt_all", "step_interleaved", "dump_mem",
           "set_uart_log", "uart_tail", "resolve", "run_to", "show_regs",
           "step_to_init", "find_efi_stub", "StepTimeout", "MILESTONES"]

HERE = os.path.dirname(os.path.abspath(__file__))
BUILD = os.path.join(HERE, "..", "..", "build")
TFA_OUT = os.path.join(BUILD, "tf-a", "build", "fvp", "release")
KDIR = os.path.join(BUILD, "linux-6.8.12")

UART_LOG = None   # FVP stdout log (UART + semihosting); set with set_uart_log()


class StepTimeout(RuntimeError):
    """A step() got no answer: the core is probably free-running. Restart the model."""


def set_uart_log(path):
    """Tell the UART-aware functions where the FVP's stdout is being written."""
    global UART_LOG
    UART_LOG = path


def _log_text(log=None):
    path = log or UART_LOG
    if not path:
        raise ValueError("no UART log: call set_uart_log(path) or pass log=...")
    with open(path, errors="replace") as f:
        return f.read()


def uart_tail(n=4, prefixes=None, log=None):
    """Print (and return) the last n non-empty UART lines, optionally only
    those starting with one of `prefixes` (e.g. ("NOTICE", "ERROR"))."""
    lines = [l for l in _log_text(log).splitlines() if l.strip()]
    if prefixes:
        lines = [l for l in lines if l.startswith(tuple(prefixes))]
    lines = lines[-n:]
    print("UART:", *lines, sep="\n  ", flush=True)
    return lines


def _guarded(fn, *args, **kwargs):
    try:
        return fn(*args, **kwargs)
    except iris.error.IrisError as e:
        if "timeout" in str(e).lower():
            raise StepTimeout(f"{getattr(fn, '__name__', fn)} got no answer ({e}). The core is "
                              "probably free-running (e.g. a step of 1 or 2 across BL31's "
                              "secure -> non-secure eret). Restart the model.") from e
        raise


def resolve(target, image="bl31"):
    """Address for `target`: an int, a hex string like "0x88000000", or a
    symbol name looked up with nm in a TF-A image (bl1 | bl2 | bl31)."""
    if isinstance(target, int):
        return target
    if target.lower().startswith("0x"):
        return int(target, 16)
    elf = os.path.join(TFA_OUT, image, f"{image}.elf")
    out = subprocess.run(["aarch64-linux-gnu-nm", elf], check=True,
                         capture_output=True, text=True).stdout
    for line in out.splitlines():
        f = line.split()
        if len(f) == 3 and f[2] == target:
            return int(f[0], 16)
    raise ValueError(f"{target} not found in {elf} (inlined? pass its address instead)")


def run_to(target, space=None, step=1_000_000, image="bl31",
           max_instructions=3_000_000_000, cpu=None, progress=10):
    """Step `cpu` (default cpu0) until its PC == target, using a breakpoint
    in memory space `space` (default: the core's current space). Continues
    from the current state. Returns True if reached; the breakpoint is
    removed either way and the core is left halted.

    Prints a progress line (wall time, instructions stepped, PC) every
    `progress` seconds; progress=0 turns it off. Long targets are quiet
    otherwise: e.g. BL33 entry -> EFI stub entry is ~1.85G instructions,
    ~62 s.

    Only one core is stepped: fine through TF-A and EDK2 (cpu1 is powered
    off until Linux's PSCI CPU_ON), not for Linux SMP code."""
    cpu = cpu or cpu0
    addr = resolve(target, image)
    halt_all()
    if cpu.get_pc() == addr:
        print(f"already at {addr:#x}", flush=True)
        return True
    try:
        bpt = cpu.add_bpt_prog(addr, memory_space=space)
    except ValueError as e:
        raise ValueError(f"{e}; memory spaces: {sorted(cpu.memory_spaces_by_name)}") from e
    hit = False
    ic0 = cpu.get_instruction_count()
    t0 = t_last = time.time()
    try:
        for _ in range(max(1, max_instructions // step)):
            _guarded(cpu.step, count=step)       # a hit breakpoint ends the step early
            if cpu.get_pc() == addr:
                hit = True
                break
            if progress and time.time() - t_last >= progress:
                t_last = time.time()
                print(f"  ... {t_last - t0:5.0f}s  +{(cpu.get_instruction_count() - ic0) / 1e6:6.0f}M insn"
                      f"  PC={cpu.get_pc():#x}  (still running to {addr:#x})", flush=True)
    finally:
        try:
            cpu.remove_bpt(bpt.number)
        except Exception:  # noqa: BLE001 — connection may be busy after StepTimeout
            pass
    print(f"{'HIT' if hit else 'NOT REACHED'} {target if isinstance(target, str) else hex(addr)}"
          f" ({addr:#x}, space {space or 'current'}): PC={cpu.get_pc():#x} "
          f"ic={cpu.get_instruction_count()}", flush=True)
    return hit


DEFAULT_REGS = ("X0", "X1", "X2", "X3", "X30", "SP", "ELR_EL3", "SPSR_EL3", "SCR_EL3",
                "SCTLR_EL3", "VBAR_EL3", "SCTLR_EL2", "HCR_EL2", "VBAR_EL2", "MPIDR_EL1")


def show_regs(regs=DEFAULT_REGS, cpu=None, code_bytes=16):
    """Print (and return as a dict) registers by name, plus the bytes at PC.
    (read_all_registers() is keyed by numeric IDs, and CPSR doesn't exist on
    this model, hence reading by name.)"""
    cpu = cpu or cpu0
    vals = {"PC": cpu.get_pc()}
    print(f"PC         = {vals['PC']:#x}   ic={cpu.get_instruction_count()}", flush=True)
    for r in regs:
        try:
            vals[r] = cpu.read_register(r)
            print(f"  {r:10s}= {vals[r]:#x}", flush=True)
        except ValueError:
            print(f"  {r:10s}: (not available)", flush=True)
    if code_bytes:
        print("  bytes at PC:", flush=True)
        dump_mem(cpu, vals["PC"], code_bytes)
    return vals


MILESTONES = [
    ("BL1: Booting BL2", "TF-A BL1 -> BL2"),
    ("BL1: Booting BL31", "TF-A BL2 done -> BL31"),
    ("UEFI v2.70", "EDK2 + UEFI Shell running"),
    ("\nstartup.nsh: launching Linux EFI stub", "UEFI Shell runs startup.nsh"),
    ("EFI stub: Booting Linux", "Linux EFI stub"),
    ("EFI stub: Exiting boot services", "EFI stub ExitBootServices"),
    ("Booting Linux on physical CPU", "Linux kernel entry (start_kernel)"),
    ("Linux version", "Linux banner"),
    ("CPU1: Booted secondary processor", "cpu1 online (PSCI CPU_ON)"),
    ("SMP: Total of 2 processors", "SMP up, 2 CPUs"),
    ("CPU1: failed to come online", "!! cpu1 FAILED to come online"),
    ("Run /init as init process", "userspace /init"),
]


def step_to_init(stop="Run /init as init process", chunk=20_000_000, slice_=1_000_000,
                 wall_limit=1500, milestones=MILESTONES, log=None, progress=10):
    """Step both cores interleaved (so Linux SMP bring-up works) until `stop`
    appears on the UART, printing each milestone as it appears. Only UART
    output produced AFTER this call starts counts, so it works from any
    point, including after an earlier run in the same boot. Returns True
    if `stop` was seen.

    Between milestones, prints a progress line (wall time, instructions per
    core, PCs, last UART line) every `progress` seconds; progress=0 turns
    it off. The longest quiet stretch is "SMP up" -> /init, ~40 s (kernel
    time ~0.07 s -> ~19.9 s under stepping)."""
    halt_all()
    start = len(_log_text(log))
    seen, total, t0 = set(), 0, time.time()
    t_last = t0
    print(f"start: cpu0 PC={cpu0.get_pc():#x} cpu1 PC={cpu1.get_pc():#x}", flush=True)
    while time.time() - t0 < wall_limit:
        _guarded(step_interleaved, chunk, chunk=slice_)
        total += chunk
        new = _log_text(log)[start:]
        for key, label in milestones:
            if key not in seen and key in new:
                seen.add(key)
                line = next((l for l in new.splitlines() if key.strip() in l), "").strip()
                print(f"[{time.time() - t0:6.1f}s +{total / 1e6:7.0f}M insn/core] {label}: "
                      f"cpu0 PC={cpu0.get_pc():#x} cpu1 PC={cpu1.get_pc():#x} | {line[:110]}",
                      flush=True)
                t_last = time.time()
        if stop in new:
            break
        if progress and time.time() - t_last >= progress:
            t_last = time.time()
            last = next((l.strip() for l in reversed(new.splitlines()) if l.strip()), "")
            print(f"  ... {t_last - t0:6.1f}s +{total / 1e6:7.0f}M insn/core  "
                  f"cpu0 PC={cpu0.get_pc():#x} cpu1 PC={cpu1.get_pc():#x} | {last[:70]}",
                  flush=True)
    else:
        print("WALL LIMIT reached", flush=True)
    print(f"icount: cpu0={cpu0.get_instruction_count()} cpu1={cpu1.get_instruction_count()}; "
          f"cpu0 PC={cpu0.get_pc():#x} cpu1 PC={cpu1.get_pc():#x}", flush=True)
    return stop in _log_text(log)[start:]


def find_efi_stub(log=None, stub_line="EFI stub: Booting Linux"):
    """Find where EDK2 loaded the kernel Image (PE/COFF) and the runtime
    address of the EFI stub's entry point. Steps cpu0 until the stub has
    printed `stub_line` (unless it already has), then scans DRAM at 64 KB
    steps for the arm64 Image header (MZ at +0, 'ARMd' at +0x38) and checks
    the entry bytes against the Image file. Leaves the model past the entry.

    Returns (load_base, entry_address, entry_symbol). To stop at the entry,
    restart the model and run_to(entry_address, space="Hyp")."""
    img = open(os.path.join(KDIR, "arch", "arm64", "boot", "Image"), "rb").read()
    pe = struct.unpack_from("<I", img, 0x3c)[0]
    assert img[:2] == b"MZ" and img[pe:pe + 4] == b"PE\0\0", "Image is not a PE/COFF file"
    rva = struct.unpack_from("<I", img, pe + 24 + 16)[0]          # AddressOfEntryPoint
    name = "?"
    try:
        nm = subprocess.run(["aarch64-linux-gnu-nm", os.path.join(KDIR, "vmlinux")], check=True,
                            capture_output=True, text=True).stdout.splitlines()
        syms = [(int(a, 16), n) for a, _, n in (l.split() for l in nm if len(l.split()) == 3)]
        text = next(a for a, n in syms if n == "_text")
        name = next((n for a, n in syms if a == text + rva), "?")
    except (OSError, subprocess.CalledProcessError, StopIteration):
        pass
    print(f"PE AddressOfEntryPoint = {rva:#x} ({name})", flush=True)

    halt_all()
    if stub_line not in _log_text(log):
        for _ in range(4000):
            _guarded(cpu0.step, count=1_000_000)
            if stub_line in _log_text(log):
                break
        else:
            raise RuntimeError(f"'{stub_line}' never appeared on the UART")
    print(f"stub has run: cpu0 PC={cpu0.get_pc():#x} ic={cpu0.get_instruction_count()}", flush=True)

    want, found, t0 = img[rva:rva + 32], [], time.time()
    for addr in range(0x80000000, 0x100000000, 0x10000):          # DRAM0, 64 KB steps
        try:
            h = bytes(cpu0.read_memory(addr, size=1, count=0x3c))
        except Exception:  # noqa: BLE001 — unmapped block
            continue
        if h[:2] == b"MZ" and h[0x38:0x3c] == b"ARMd":
            ok = bytes(cpu0.read_memory(addr + rva, size=1, count=32)) == want
            print(f"  Image header at {addr:#x}; entry bytes match the file: {ok}", flush=True)
            if ok:
                found.append(addr)
    print(f"scan: {time.time() - t0:.0f} s", flush=True)
    if len(found) != 1:
        raise RuntimeError(f"expected exactly one loaded Image, found {[hex(a) for a in found]}")
    base = found[0]
    print(f"load base = {base:#x}; {name} = {base + rva:#x}", flush=True)
    return base, base + rva, name
