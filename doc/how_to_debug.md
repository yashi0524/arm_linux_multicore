# How to debug this project

Copied from [`../../arm_bare_metal_multi/doc/how_to_debug.md`](../../arm_bare_metal_multi/doc/how_to_debug.md),
along with `../script/run_base_debug_iris/run_base_debug_iris_connect.py` (unchanged: same model
`FVP_Base_RevC_2xAEMvA`, port 7100, cluster0 cpu0/cpu1). The API notes
apply as-is. The worked examples (`smc_handler`, the mailbox,
semihosting `hlt`) come from that bare-metal project and were not re-run here.

## Contents

- [Differences for this project](#differences-for-this-project)
- [Which run target: run-base, run-base-shell, run-base-debug](#which-run-target-run-base-run-base-shell-run-base-debug)
  - [Make variables (set on the command line; no Makefile edits)](#make-variables-set-on-the-command-line-no-makefile-edits)
- [Interactive session: run_base_debug_iris_targets](#interactive-session-run_base_debug_iris_targets)
- [Debugging TF-A (UEFI flow)](#debugging-tf-a-uefi-flow)
  - [Crossing BL31 → BL33 (secure → non-secure eret)](#crossing-bl31--bl33-secure--non-secure-eret)
- [Inspecting firmware state from the UEFI Shell](#inspecting-firmware-state-from-the-uefi-shell)
- [Debugging the Linux EFI stub](#debugging-the-linux-efi-stub)
- [Debug options landscape](#debug-options-landscape)
- [Iris debug API cheat sheet](#iris-debug-api-cheat-sheet)
  - [Connecting](#connecting)
  - [Closing the session safely](#closing-the-session-safely)
  - [Execution control](#execution-control)
  - [Registers](#registers)
  - [Memory](#memory)
  - [Breakpoints / watchpoints](#breakpoints--watchpoints)
  - [Print debugging](#print-debugging)
  - [Other](#other)

## Differences for this project

- Iris server: `make run-base-debug` (TF-A + UEFI) or
  `make run-base-bwa-debug` (boot-wrapper). Both connect with
  `run_base_debug_iris_connect.py`. After connecting, both cores sit at PC 0x0 (BL1 reset
  vector); cpu0 MPIDR is 0x81000000.
- **Start a session with `script/2_run_base_debug_iris.sh`.** In one terminal it
  (1) reuses a DUT already listening on `IRIS_HOST:IRIS_PORT`, or launches
  `make run-base-debug` detached, output in `build/run_base_debug.log`;
  (2) waits until the port accepts connections; (3) runs the client:

  ```bash
  script/2_run_base_debug_iris.sh                                # ipython3 -i ..._connect.py <log>
  script/2_run_base_debug_iris.sh break_tfa 0x88000000 --space Hyp   # a layer-3 script + its args
  script/2_run_base_debug_iris.sh --status                       # is a DUT up?
  script/2_run_base_debug_iris.sh --stop                         # stop the local model on IRIS_PORT
  ```

  The model keeps running after the client exits (left halted), so the next
  call continues from there; `--stop` ends it. Step 2 matters: a client
  started right after `make … &` fails with `IrisError: E_connection_refused`
  (verified 2026-12-08: ipython connected 0.5–0.8 s after `make` started, the
  Iris port came up after ~1 s). For a DUT that isn't this simulator, set
  `DUT_LAUNCH` (any command that starts one) or `DUT_LAUNCH=none` (launch
  nothing, wait for it), plus `IRIS_HOST`/`IRIS_PORT`; `DUT_WAIT_S` (120)
  bounds the wait. Exit status: the client's, 3 = DUT not reachable, 4 =
  launch failed. The UART output goes to the log, not the screen: read it
  with `uart_tail()` or `tail -f build/run_base_debug.log`.

  Doing it by hand instead: two terminals (`make run-base-debug` in one, the
  client in the other, Ctrl-C stops the model), or one terminal with an
  explicit wait:

  ```bash
  make run-base-debug > build/run_base_debug.log 2>&1 &
  until ss -ltn | grep -q ':7100 '; do sleep 1; done
  ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py build/run_base_debug.log
  ```
- **Script layers** (each calls the one below):
  `2_run_base_debug_iris.sh` (launcher: start/reuse the DUT, wait) →
  `run_base_debug_iris_<task>.py` (one-shot CLI wrappers) →
  `run_base_debug_iris_targets.py` ("get to X" functions) →
  `run_base_debug_iris_connect.py` (the connection, `cpu0`/`cpu1`). Running
  `ipython3 -i run_base_debug_iris_connect.py` loads all of layer 2, so the
  interactive session can do everything the CLI wrappers do. See
  [Interactive session](#interactive-session-run_base_debug_iris_targets).
- **`run-base-debug` looks hung, and that's expected.** After the
  `FlashLoader: Loaded …` lines, the model waits at reset and prints
  nothing until an Iris client steps it. Both debug targets print a hint
  line saying so. It goes to the terminal (`/dev/tty`) even when the
  output is redirected to a log, and to stdout when there's no terminal.
- **Full 2-core boot under Iris (UEFI flow, verified 2026-11-23):**
  `../script/run_base_debug_iris/run_base_debug_iris_step_to_init.py` steps from reset to `Run /init` with
  `step_interleaved()` and prints each milestone. Results (instructions per core
  between UART checks: 20M, slice: 1M):

  | Milestone | cpu0 instructions | Wall time |
  |---|---|---|
  | TF-A BL1 → BL2 → BL31 | < 20M | 0.5 s |
  | EDK2 + UEFI Shell | 1320M | 34 s |
  | EFI stub | 1880M | 55 s |
  | `Booting Linux on physical CPU 0x0` | 1900M | 56 s |
  | `CPU1: Booted secondary processor` (kernel time 0.037 s) | 2080M | 62 s |
  | `Run /init as init process` | 3080M | 104 s |

  At the end, both cores were in `cpu_do_idle` (`0xffff800080f9aef0`);
  cpu1 had retired 1.01G instructions, all after PSCI CPU_ON.
- **Stepping only cpu0 does not boot SMP.** Each `step()` runs one core, so
  cpu1 never executes and Linux logs `CPU1: failed to come online` after
  its 5 s timeout (seen 2026-11-23 with `cpu0.step()` alone). Use
  `step_interleaved()`.
- **Stepping a powered-off core swallows the next step on another core.**
  Before CPU_ON, `cpu1.step(n)` returns at once (PC stays 0x0, counter
  +1), and then the next `cpu0.step()` returns with zero progress.
  Measured: `cpu1.step(10)` followed by three `cpu0.step(1000)` gave
  0 / 1000 / 1000 instructions. A naive cpu0/cpu1 alternation leaves cpu0
  stuck forever; `step_interleaved()` re-issues any step that made no
  progress.
- Target-side output is the kernel's PL011 UART (`bp.pl011_uart0.out_file=-`),
  which also goes to the FVP's stdout (the log, e.g. `build/run_base_debug.log`), not semihosting.
- The `-debug` targets pass `$(BASE_EXTRA)` like `run-base`, e.g.
  `make run-base-debug BASE_EXTRA="-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE"`
  makes the model exit when the ftrace test finishes.
- Kernel symbols for breakpoints come from `build/linux-6.8.12/System.map`
  or `vmlinux` (`aarch64-linux-gnu-nm`). The kernel is built with
  `CONFIG_RANDOMIZE_BASE=y` and neither cmdline passes `nokaslr`, but in
  practice the base is **not** randomized in the UEFI flow: the EFI stub
  prints `EFI_RNG_PROTOCOL unavailable` (no seed), and runtime PCs seen
  under Iris land on `System.map` symbols (e.g. `0xffff800080038974` in
  `create_kpti_ng_temp_pgd`, verified 2026-11-23). So link-time addresses
  work for `add_bpt_prog()`. If a future firmware provides an RNG, add
  `nokaslr` to `UEFI_CMDLINE`.
- OS-hosted GDB (`gdbserver`) would be possible here in principle, but
  the busybox rootfs doesn't include it.

## Which run target: `run-base`, `run-base-shell`, `run-base-debug`

All three boot the same TF-A + UEFI flow on the 2-core Base RevC model.
Measured 2026-11-23 to 11-30.

| | `make run-base` | `make run-base-shell` | `make run-base-debug` |
|---|---|---|---|
| Model runs | free-running | free-running | **halted at reset** until an Iris client steps it (prints the Iris hint line) |
| After the firmware | `startup.nsh` boots Linux | **Shell waits at `Shell>`**; type `boot.nsh` to boot Linux | `startup.nsh` boots Linux, as far as you step it |
| Terminals | 1 to watch; typing needs a 2nd: `stty raw -echo; nc localhost 5000; stty sane` | **1**: output and typing in the same terminal (`uart_console.py`) | **1**: `script/2_run_base_debug_iris.sh [task]` (launches or reuses the model, waits, runs the client); or 2 by hand |
| Typing into UART0 | yes, over port 5000 (one connection only) | yes, in the same terminal | not practical: the model only runs while stepped |
| Output | stdout (redirect it to keep a log) | `build/run_base_shell.log`; also shown in the terminal | stdout; redirect to a log for `uart_tail()` / `step_to_init()` |
| How it ends | never: Ctrl-C (or `BASE_EXTRA="-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE"`) | Ctrl-] (Ctrl-C goes to the UART and prints a reminder) | `script/2_run_base_debug_iris.sh --stop` (by hand: Ctrl-C in the model's terminal); `model.release()` in ipython only disconnects |
| Time to `Run /init` | 16.5 s | 69 s with commands typed (Shell wait + `memmap` + `boot.nsh`) | about 110 s from reset (`run_to` EFI stub 62 s + `step_to_init` 47 s) |
| EFI stub at `0xf6441578` | yes (normal `startup.nsh`) | not measured free-running; under Iris the same no-boot path loaded it at the same address (see below) | yes, stop there with `run_to(0xf6441578, space="Hyp")` |
| Use it for | a normal boot; the BusyBox shell; the ftrace test | `memmap`, `map`, `devices`, `dmem` at the UEFI Shell | breakpoints, registers and memory from reset through Linux SMP bring-up |

- `run-base-shell` writes the no-boot `startup.nsh` (`UEFI_AUTOBOOT=0`).
  The next `run-base` or `run-base-debug` restores the normal one, so the
  `0xf6441578` address still holds there.
- `run-base-only` and `run-base-bwa-only` boot existing binaries without
  building anything. Choose the files with `BL1`, `FIP`, `UEFI_DIR` and
  `ROOTFS_SQFS` (boot-wrapper: `BASE_AXF` and `ROOTFS_SQFS`). `startup.nsh`
  runs as it is, so the `UEFI_*` knobs other than `UEFI_DIR` have no effect.
- The boot-wrapper flow has `run-base-bwa` and `run-base-bwa-debug`, with
  no UEFI and so no `-shell` variant.
- `make run-base-debug UEFI_AUTOBOOT=0` (Shell prompt under Iris) works.
  It has no target of its own, since `run-base-shell` covers interactive
  Shell use. Verified 2026-11-30, driven from Iris:
  - `step_to_init(stop="staying in the UEFI Shell")` reached the prompt
    after 1.84G instructions (52 s). Don't wait for text near the end of
    that line: the Shell wraps output at 80 columns.
  - The prompt held through 500M more instructions with no typing.
  - Typing over port 5000 works only while the model is stepped. Sending
    one character, then `cpu0.step(count=2_000_000)`, ran `memmap` in
    full.
  - After `boot.nsh`, `find_efi_stub()` found load base `0xf4950000` and
    entry `0xf6441578`, the same as the normal flow, even with `memmap`
    run first. `step_to_init()` then reached `/init` with both CPUs (129 s
    in total).
  - Linux's `Kernel code` in `/proc/iomem` (e.g. `f1c10000`) is where the
    stub relocates the kernel, not the PE load base. Don't compare the two.

### Make variables (set on the command line; no Makefile edits)

Everything a test needs to change goes on the `make` command line, e.g.
`make run-base UEFI_SHELL_CMDS='memmap' BASE_EXTRA="-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE"`.
`run-base-shell` passes them on to its inner `make base` as well.

**Run-time variables** (safe to change from one run to the next):

| Variable | Default | Used by | Effect |
|---|---|---|---|
| `UEFI_AUTOBOOT` | `1` | `base`, `run-base`, `run-base-debug` (`run-base-shell` always sets `0`) | `1`: `startup.nsh` boots Linux. `0`: it only prints a line, the Shell waits at `Shell>`, and the boot commands go into `boot.nsh`. Anything else is rejected |
| `UEFI_SHELL_CMDS` | empty | the same | UEFI Shell commands separated by `;`, which `startup.nsh` runs first, e.g. `'map;memmap;dmem 0x88000000 0x40'`. The output lands in the log |
| `UEFI_CMDLINE` | `dtb=fvp-base-revc-2core.dtb console=ttyAMA0 earlycon=pl011,0x1c090000 root=/dev/vda rootfstype=squashfs ro init=/init` | the same | The kernel command line in `startup.nsh` / `boot.nsh`. Keep `dtb=…`: without it the kernel gets no device tree (ACPI is off) |
| `BASE_EXTRA` | empty | every `run-base*` target | Extra FVP arguments appended to the command, e.g. `-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE` to exit after the ftrace test |
| `IRIS_PORT` | `7100` | `run-base-debug`, `run-base-bwa-debug` | The Iris server port. Give `run_base_debug_iris_connect.py` the same value through the environment: `IRIS_PORT=7101 ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py <log>`. The hint line includes it |
| `SHELL_LOG` | `build/run_base_shell.log` | `run-base-shell` | Where `uart_console.py` writes the model's output |

- **Changing `UEFI_AUTOBOOT`, `UEFI_SHELL_CMDS` or `UEFI_CMDLINE`
  regenerates `startup.nsh`.** The stamp
  `build/uefi/.startup_nsh_config` records the current values. With all
  three at their defaults, `startup.nsh` is byte-identical to the file the
  `0xf6441578` address was measured with. Whether `UEFI_SHELL_CMDS` or a
  different `UEFI_CMDLINE` moves the stub isn't measured; check with
  `find_efi_stub()`. (`memmap` typed at the prompt before `boot.nsh` did
  not move it.)
- **Don't put single quotes in these values**: the recipes quote them
  with `'…'`. `%` is fine.
- To change any other model parameter, add `-C name=value` to
  `BASE_EXTRA`. Whether a later `-C` overrides the same parameter already
  in the command isn't tested. The core count is not a run-time knob: the
  dts, TF-A's build flags and `NUM_CORES` all assume 2 cores.

**Build-time variables** (pinned; changing them means a rebuild and
usually `make clean` or `distclean` first, because the rules don't track
them):

| Variable | Default | What it pins |
|---|---|---|
| `KERNEL_VER` | `6.8.12` | the kernel tarball and tree under `build/` |
| `TFA_TAG` | `v2.15.0` | the TF-A clone (only cloned if `build/tf-a` is missing) |
| `EDK2_SHA`, `EDK2_PLAT_SHA` | see Makefile | the EDK2 and edk2-platforms checkouts (fetched only if missing) |
| `EDK2_BUILD` | `RELEASE` | the EDK2 build type. `DEBUG` builds a separate FD and a new FIP; not tested here |

**Not configurable without editing the Makefile:** the boot-wrapper
flows' kernel command line (`--with-cmdline` in the `$(AXF)` and
`$(BASE_AXF)` rules), and the Foundation `make run`'s arguments. Neither is
used by the three targets above.

**Script arguments:**

| Script | Arguments |
|---|---|
| `2_run_base_debug_iris.sh` | `[ipython\|<task>\|path.py] [task args…]`, or `--status`, `--stop`; env `IRIS_HOST` (`localhost`), `IRIS_PORT` (7100), `DUT_LAUNCH` (`make run-base-debug`; `none`), `DUT_LOG` (`build/run_base_debug.log`), `DUT_WAIT_S` (120) |
| `run_base_debug_iris_connect.py` | `[uart_log]` (for the UART helpers); env `IRIS_HOST` (default `localhost`), `IRIS_PORT` (default 7100) |
| `uart_console.py` | `--log FILE` (required), `--port N` (UART0 telnet port; default: read from the model's `terminal_0: Listening … on port N` line, normally 5000, and the next free port if 5000 is taken), `--host` (`localhost`), `--timeout S` (wait for the port, 60), then `-- <model command>` |
| `1_run_base_ftrace.sh` | `[log_file] [timeout_s]` (default `build/run_base_ftrace.log`, 1200 s); env `BOOT=uefi\|bwa`; `NOBUILD=1` runs existing binaries only, optionally chosen with `BL1`, `FIP`, `UEFI_DIR`, `ROOTFS_SQFS`, `BASE_AXF` |
| `run_base_debug_iris_step_to_init.py` | `<uart_log> [chunk] [slice]` (defaults 20M, 1M instructions) |
| `run_base_debug_iris_break_tfa.py` | `<uart_log> [symbol\|0xADDR] [bl1\|bl2\|bl31] [--space NAME] [--step N]` (defaults `bl31_entrypoint`, `bl31`, current space, 1M) |
| `run_base_debug_iris_find_efi_stub.py` | `<uart_log>` |

## Interactive session: `run_base_debug_iris_targets`

The "get to X" logic lives in `../script/run_base_debug_iris/run_base_debug_iris_targets.py` as functions on top
of `run_base_debug_iris_connect`'s connection (layer 2 of 3). The
`run_base_debug_iris_<task>.py` scripts (layer 3) are thin command-line
wrappers around it. In one `ipython3` session you can jump to a target, step
by hand, then jump on to the next target:

```python
script/2_run_base_debug_iris.sh      # = ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py build/run_base_debug.log
>>> run_to("bl31_entrypoint"); show_regs()      # TF-A symbol (nm on bl31.elf)
>>> cpu0.step(count=1); show_regs()             # by hand
>>> run_to("bl31_main")
>>> run_to(0x88000000, space="Hyp")             # BL33 entry (non-secure EL2)
>>> run_to(0xf6441578, space="Hyp")             # EFI stub entry (see below)
>>> step_to_init()                              # both cores, on to Linux /init
>>> model.release()
```

| Function | Does | CLI wrapper |
|---|---|---|
| `run_to(target, space=None, step=1_000_000, image="bl31", progress=10)` | runs cpu0 to a symbol (resolved with `nm` on a TF-A image) or address, using a breakpoint in `space`. Returns `True` if reached; removes the breakpoint. Prints a progress line every `progress` s (0 = off); BL33 → EFI stub entry takes ~62 s | `run_base_debug_iris_break_tfa.py` |
| `show_regs(regs=…, code_bytes=16)` | prints registers by name plus the bytes at PC; returns a dict | (part of `run_base_debug_iris_break_tfa.py`) |
| `step_to_init(stop="Run /init as init process", chunk=20M, slice_=1M, progress=10)` | steps both cores interleaved, printing boot milestones, until `stop` appears on the UART. Only output produced after the call starts counts. Between milestones, prints a progress line (PCs, last UART line) every `progress` s (0 = off); from the EFI stub entry, `/init` takes ~47 s | `run_base_debug_iris_step_to_init.py` |
| `find_efi_stub()` | returns `(load_base, entry, symbol)` for the EFI stub; leaves the model past the entry | `run_base_debug_iris_find_efi_stub.py` |
| `uart_tail(n=4, prefixes=None)` | prints the last UART lines | |
| `set_uart_log(path)` | where the FVP's stdout is being written (needed by the UART functions); set for you from `run_base_debug_iris_connect.py`'s argument | |

- **Loaded for you when `run_base_debug_iris_connect.py` runs as a script:** its
  `__main__` block does `from run_base_debug_iris_targets import *` and, if given an argument,
  `set_uart_log(<argument>)`. A plain `import run_base_debug_iris_connect` (as the scripts and
  `run_base_debug_iris_targets` do) doesn't load them, which avoids a circular import. You can
  still `from run_base_debug_iris_targets import *` yourself, e.g. in a plain `ipython3`
  session. Verified 2026-11-23: with no explicit import, `run_to("bl31_entrypoint")`,
  `show_regs()` and `uart_tail()` worked on one connection.
- **Each call continues from where the model is now**; none of them restarts
  it. A target the model has already passed is never reached: `run_to`
  steps up to 3G instructions, then returns `False`.
- **Nothing in `run_base_debug_iris_targets` disconnects**: call `model.release()`
  yourself. The CLI wrappers release before exiting.
- **A step that gets no answer raises `StepTimeout`**, e.g. a step of 1 or 2
  across BL31's `eret`. The model is then free-running, so restart it. The
  CLI wrappers turn this into exit status 2.
- **One connection only.** Under `ipython3 -i`, `run_base_debug_iris_connect.py` runs as
  `__main__`, so it registers itself as `run_base_debug_iris_connect` so that `run_base_debug_iris_targets`
  reuses the same connection instead of opening a second one. Verified
  2026-11-23: `sys.modules["run_base_debug_iris_connect"] is sys.modules["__main__"]` →
  `True`.
- Verified 2026-11-23 on one fresh model, in one session: `bl31_entrypoint`
  (16,927,003 instructions) → one manual step (X20 = X0, the first
  `mov x20, x0`) → BL33 entry → EFI stub entry (same X0/X1/X30 as the
  script runs) → `step_to_init()` reached `/init` with both CPUs online.

## Debugging TF-A (UEFI flow)

`../script/run_base_debug_iris/run_base_debug_iris_break_tfa.py <fvp_log> [symbol|0xADDR] [bl1|bl2|bl31] [--space NAME]`
runs a `run-base-debug` model to a TF-A symbol (or a raw address) and
leaves cpu0 halted there. It resolves symbols with `nm` from
`build/tf-a/build/fvp/release/<image>/<image>.elf` (default:
`bl31_entrypoint` in `bl31`), then prints the EL3 and EL2 state and the
last TF-A console lines. Only cpu0 needs stepping: cpu1 stays powered off
through TF-A and EDK2.

- **Raw address:** for code with no symbol of its own. Example:
  `bl31_plat_arch_setup()` is `static __init` with a single caller, so GCC
  inlined it into `bl31_main` (LTO is off). Find the address with
  `aarch64-linux-gnu-objdump -d <image>.elf`.
- **`--space NAME`:** the memory space for the breakpoint. By default it's
  the core's *current* space, which only catches code in the same world
  and EL you're in now. For the BL31 → BL33 hand-off use `--space Hyp`
  (see below).
- **`--step N`:** instructions per `step()` call (default 1,000,000).
  If a step gets no answer (Iris client `E_timeout`, 10 s), the script
  exits 2. The model is then running, not halted, so restart it.

Verified 2026-11-23, `bl31_entrypoint` = `0x04003000`. It was hit after
**16,927,003** instructions, the same count on two fresh runs (the model
is deterministic), right after `NOTICE: BL1: Booting BL31`:

| Register | Value | Meaning |
|---|---|---|
| X0 | `0x04002b98` | BL2 → BL31 handoff arg0 (TF-A: the BL32/BL33 image-info parameter list) |
| X1 / X2 / X3 | `0x04001010` / `0x07f00000` / `0x0` | arg1–3; probably the firmware config and the hardware-config DTB in trusted DRAM, not checked |
| ELR_EL3 / SPSR_EL3 | `0x04003000` / `0x3cd` | BL1 entered BL31 by `eret` into EL3h, interrupts masked |
| SCR_EL3 | `0x630` | NS=0 (secure), RW=1 (lower ELs AArch64), SIF=1 |
| SCTLR_EL3 | `0x30ed083a` | MMU and caches off; BL31 enables them |
| VBAR_EL3 | `0x4800` | still BL1's vectors |

The first instructions are `mov x20..x23, x0..x3`, which save the handoff
arguments.

Further stops on one run (each continuing from the last), all verified
2026-11-23:

| Stop | Address | Instructions since reset | What changed |
|---|---|---|---|
| `bl31_main` | `0x0400564c` | 16,931,011 | `el3_entrypoint_common` ran: VBAR_EL3 → `0x0400e800` (`runtime_exceptions`), SCR_EL3 `0x630` → `0x638` (EA), SCTLR_EL3.I = 1. MMU still off: in TF-A v2.15 the platform setup runs inside `bl31_main` |
| inlined `bl31_plat_arch_setup()` | `0x040059f0` | 17,013,275 | first `bl mmap_add_ctx` of `setup_page_tables()`; X0 = `bl_regions[]` on the stack |
| after `enable_mmu_direct_el3` | `0x04005afc` | 17,063,950 | SCTLR_EL3 `…183a` → `…183f`: **MMU and D-cache on**. MAIR_EL3 `0x4400ff`, TCR_EL3 `0x8081351c` (36-bit VA/PA, 4 KB granule), TTBR0_EL3 `0x4014c01` (`tf_base_xlat_table`, CnP) |
| BL31 banner `bl tf_log` | `0x04006060` | 21,659,800 | X0 → `"\x14BL31: %s\n"`, X1 → `build_version_string`. About 4.6M instructions after the MMU came on (cause not checked) |
| `el3_exit` `eret` | `0x04004edc` | 21,668,178 | ELR_EL3 = `0x88000000`, SPSR_EL3 = `0x3c9` (EL2h), SCR_EL3 = `0x30731` (**NS = 1**, HCE, RW, API/APK), X0 = `0x82000000` (`HW_CONFIG_BASE` DTB for BL33) |
| BL33 entry | `0x88000000` (`--space Hyp`) | 21,668,179 | non-secure EL2: SCTLR_EL2 `0x30c50830` (MMU off), HCR_EL2 `0x80000000` (RW); first instruction `b 0x88007558` |

To find a `NOTICE(...)` call with no symbol, search `.rodata` for its
format string (preceded by a one-byte log marker, `\x14` = NOTICE). Then
look for the `adrp`/`add` that loads that address just before a
`bl tf_log`.

### Crossing BL31 → BL33 (secure → non-secure `eret`)

Verified 2026-11-23:

- **A step across this `eret` uses up 2 extra counts.** Measured on fresh
  models, each stepped once from the `eret` at `0x04004edc`:

  | `cpu0.step(count=…)` | Result | Instructions counted | PC after |
  |---|---|---|---|
  | 1 | never completes | — | |
  | 2 | never completes | — | |
  | 3 | returns at once | +1 | `0x88000000` (BL33 entry) |
  | 1000 | returns | +998 | `0x88004488` |
  | 1,000,000 | returns | +999,998 | `0x88004488` |

  "Never completes": the client times out (`E_timeout` after 10 s), and cpu0
  **free-runs** (about 935M instructions into Linux within the 10 s timeout,
  with `get_execution_state()` reporting `True`). Since only cpu0 was being
  stepped, Linux also logged `CPU1: failed to come online`. Restart the model
  if this happens. *Why* the `eret` uses up 2 counts is not known; this is
  measured behaviour only.
- **To land exactly on BL33 entry, either:**
  - step **3** from the `eret`: `run_base_debug_iris_break_tfa.py <log> 0x88000000 --step 3`
    (no breakpoint needed); or
  - set a breakpoint in the target's memory space,
    `cpu0.add_bpt_prog(0x88000000, memory_space="Hyp")`, then
    `cpu0.step(count=100)` (stopped after 1 instruction, at BL33 entry).
    Script equivalent: `run_base_debug_iris_break_tfa.py <log> 0x88000000 --space Hyp`.
- **A breakpoint in the wrong space never fires.** Set from BL31 without
  `--space`, a breakpoint on `0x88000000` was never hit, even though cpu0
  passed through BL33 and on into Linux (3,000 × 1M steps, `NOT REACHED`).

EDK2 itself is harder to break in: it's a RELEASE build
(`EDK2_BUILD := RELEASE` in the Makefile), and apart from its fixed entry
at `0x88000000` its modules are loaded at runtime addresses, so link-time
addresses don't apply.

## Inspecting firmware state from the UEFI Shell

The Shell built into EDK2 here includes `memmap`, `dmem` (Debug1
library), `devices` (Driver1) and `map` (Level2). This uses the
free-running model (`make run-base`), not Iris: under `run-base-debug` the
model only runs while you step it, so the Shell wouldn't respond to
typing. Verified 2026-11-23.

**Interactive: don't rely on pressing ESC at the countdown.** Tested
2026-11-23 over the UART socket (port 5000), it's unreliable:

- **The socket shows the countdown too late.** When a `nc` client first
  displayed `Press ESC in 5 seconds…`, the log on terminal 1 already
  showed `startup.nsh: launching`. Output on the socket lags well behind
  the model's stdout.
- **Plain `nc` and `telnet` send nothing until Enter.** ESC + Enter
  arrives as `ESC LF`, which didn't skip the countdown.
- **Even with ESC sent at the right moment, it often fails.** Sent from a
  script that watched the log, 1, 2 or 4 ESCs never worked. Five ESCs
  0.3 s apart worked 3 times out of 4. Raw-mode `nc` and `telnet`, with
  ESC timed off the log, failed. The first key the Shell reads decides
  the outcome (ESC skips `startup.nsh`, any other key runs it at once),
  and EDK2's terminal driver holds a lone ESC while it waits for an
  escape sequence.
- The countdown is about 6.5 s of wall time (each "second" is ~1.3 s).
- **The UART port accepts one connection only.** Once the client
  disconnects, reconnecting is refused.
- **Terminal 1 (`make run-base`) takes no input.** `out_file=-` only
  sends UART output to stdout; the model never reads stdin. Five ESCs
  written to its stdin during the countdown did nothing, and Linux booted.
  The UART's only inputs are the telnet port and `bp.pl011_uart0.in_file`.

**What works: `make run-base-shell`.** It runs `make run-base
UEFI_AUTOBOOT=0`, which writes a `startup.nsh` that only prints a line,
so the Shell stops at `Shell>` and waits. The usual boot commands go into
`boot.nsh`; type `boot.nsh` at the prompt to boot Linux. The next plain
`make run-base` (or `run-base-debug`) writes the normal `startup.nsh` again
and removes `boot.nsh`. That `startup.nsh` is byte-identical to before
the switch, so the EFI stub address `0xf6441578` still holds.

```
make run-base-shell        # one terminal: output and typing both here
```

It runs `../script/uart_console.py`, which starts the model with its
stdout in `build/run_base_shell.log`, connects to UART0's port 5000, and
relays this terminal to it in raw mode, so each key is sent as you press
it.

- **Ctrl-] quits.** It restores the terminal and stops the model.
  Everything else, including Ctrl-C and ESC, goes to the UART, so Ctrl-C
  works in the Linux shell. At the UEFI Shell, Ctrl-C does nothing visible,
  so the console also prints `[uart_console: Ctrl-C was sent to the UART.
  Ctrl-] quits.]`, at most once every 5 s. The console also exits when the
  model does, e.g. on a `shutdown_tag`.
- **The first keystroke can be lost** (`memmap` once arrived as `emmap`).
  Press Enter once before the first command.

Verified 2026-11-23, running `make run-base-shell` in a pseudo-terminal.
The prompt waited 3 minutes without booting. Enter, then `memmap` (full
table), then `boot.nsh` booted Linux through to `Run /init`. At the
BusyBox prompt, `uname -m` printed `aarch64`. Ctrl-] stopped the model
(no FVP process left) and make exited 0.

The same UART also works from a second terminal with
`stty raw -echo; nc localhost 5000; stty sane`, if you start the model
another way. Verified earlier with `memmap`, then `boot.nsh` to
`FTRACE_RESULT PASS`. Remember that the port takes one connection only.
- A connected client doesn't slow the boot: `/init` at 19 s with raw
  `nc` attached, 16.5 s without.
- With raw `nc` in a second terminal, Ctrl-C is sent to the model as a
  character; it doesn't stop `nc`. Stop the model from the terminal that
  runs it. That closes the connection, which should end `nc` (not
  tested). Run `stty sane` if the terminal is left garbled.
- **Type by hand rather than pasting.** The emulated PL011 can drop
  characters under fast input (see `README.md`, "the PL011 input
  overrun").

**Scripted:** pass the commands in `UEFI_SHELL_CMDS`, separated by `;`.
`startup.nsh` runs them before booting, and their output lands in the
log; there's no need to edit the Makefile:

```
make run-base UEFI_SHELL_CMDS='map;memmap;devices;dmem 0x88000000 0x40' \
  BASE_EXTRA="-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE" > build/shell_cmds.log 2>&1
```

The next run without the variable restores the default `startup.nsh`.
All four commands were first checked with a scratch copy of `build/uefi`
(via `cluster0.cpu{0,1}.semihosting-cwd`) whose `startup.nsh` held them.

What they showed:

| Command | Notable output |
|---|---|
| `memmap` | 4,030 MB in total. `BS_Data 0x88000000–0x8BFFFFFF` is EDK2 itself |
| `map` | FS0 = firmware volume, FS1 = `MemoryMapped(0xB,0x88000000,0x8827FFFF)` (the FD), FS2 = `VenHw(C5B9C74A…)`, the semihosting directory (`Image`, dtb, `startup.nsh`) |
| `devices` | PL011 `Uart(115200,8,N,1)`, `PcieRoot(0x0)` with its bridges and endpoints, block devices |
| `dmem 0x88000000 0x40` | `56 1D 00 14` (a `b` at EDK2's entry); `_FVH` at +0x28 is the firmware volume header |

**How `make run-base` ends: it doesn't.** After Linux boots, `/init`
runs `/ftrace_test.sh` (prints `FTRACE_RESULT PASS|FAIL`, then
`FTRACE_DONE`) and then `exec /bin/sh`. That leaves a BusyBox shell on
`nc localhost 5000`, and the model keeps running. The model also keeps
running if you stay in the UEFI Shell. Stop it with Ctrl-C in terminal 1;
closing `nc` doesn't stop it. For a run that exits by itself, add the
shutdown tag, as `../script/1_run_base_ftrace.sh` does:

```
make run-base BASE_EXTRA="-C bp.pl011_uart0.shutdown_tag=FTRACE_DONE"
```

The tag only fires once Linux reaches the ftrace test, so it won't end a
run you're holding in the UEFI Shell.

## Debugging the Linux EFI stub

The kernel `Image` is a PE/COFF UEFI application. EDK2 loads it into memory
it allocates at runtime, so the stub's entry point has no fixed address. Two
steps, verified 2026-11-23:

1. **Find the address** on one run:
   `../script/run_base_debug_iris/run_base_debug_iris_find_efi_stub.py <fvp_log>`.
   - It reads `AddressOfEntryPoint` from the `Image` PE header: `0x1af1578`
     = `__efistub_efi_pe_entry`. That's a local symbol, so it's in `nm vmlinux`
     but not in `System.map`.
   - It steps cpu0 until the stub prints `EFI stub: Booting Linux`, then
     scans DRAM in 64 KB steps (the PE SectionAlignment) for the arm64 Image
     header: `MZ` at +0 and `ARMd` at +0x38.
   - Exactly one match, at **load base `0xf4950000`**, and its entry bytes
     match the file. So the entry is at **`0xf6441578`**. The scan takes about 10 s.
   - Sampling PCs and matching their bytes against the file does *not* work:
     while the stub prints, cpu0 is almost always inside EDK2's console code.
2. **Stop there** on a fresh model:
   `../script/run_base_debug_iris/run_base_debug_iris_break_tfa.py <fvp_log> 0xf6441578 --space Hyp`.
   It hit after 1,870,414,293 instructions, before the stub printed anything.
   The model is deterministic, so the address repeats as long as the firmware,
   `Image` and `startup.nsh` don't change. Find it again after rebuilding any of them.

State at `__efistub_efi_pe_entry`, i.e. EDK2 calling `efi_main(ImageHandle, SystemTable)`:

| Register | Value | Meaning |
|---|---|---|
| X0 | `0xfa3eb798` | ImageHandle |
| X1 | `0xfb9d0018` | EFI_SYSTEM_TABLE: signature `"IBI SYST"`, revision `0x20046` (UEFI 2.70), header size 120 |
| X2 | `0xf6441578` | the entry itself: EDK2 calls it with `blr x2` |
| X30 | `0xfb9f35cc` | return address into EDK2 (the instruction before it is `d63f0040` = `blr x2`) |
| SP (SP_EL2) | `0xfbeff2a0` | EDK2's stack; still at non-secure EL2 |
| SCTLR_EL2 | `0x30c5183d` | M, C, I = 1: EDK2 has turned on the EL2 MMU and caches |
| HCR_EL2 / VBAR_EL2 | `0x88000000` / `0xfb43e000` | RW and bit 27 (TGE) set; EDK2's vectors |
| ELR_EL3 / SPSR_EL3 | `0xfaf18254` / `0x60000309` | left over from EDK2's last SMC call into BL31 |

First instructions: `movz x2, #0x31a1` / `paciasp` / `movk x2, #0x5b1b, lsl #16`
/ `stp x29, x30, [sp, #-96]!`. `x2` becomes `0x5b1b31a1`, the first word of
`EFI_LOADED_IMAGE_PROTOCOL_GUID`: the stub starts by looking up its own
LOADED_IMAGE protocol. `paciasp` is pointer authentication in use, which
fits the API/APK bits BL31 set in SCR_EL3.

Other stub functions are at the same offset from the load base as from
`_text` in `vmlinux`. For example, `__efistub_efi_stub_common`
(`ffff800081af177c`) = `0xf4950000 + 0x1af177c`. Not yet stopped there.

## Debug options landscape

What's actually available for debugging on this host, and why the raw
`iris.debug` client (below) is the path this project uses:

- **No GDB-remote or CADI on Foundation Platform's CLI** — `-I`, `-S`, `--plugin` all rejected.
- **Iris genuinely works on Base Platform RevC** — `-I` starts a real server; a Python client (`iris.debug`, shipped in the install) gets a genuine JTAG-equivalent session: halt/resume, register/memory read-write, breakpoints, single-step — see the cheat sheet below. It's driven from an interactive prompt (`ipython3`/`python3 -i`), not just scripted — typing `cpu.step(1)` and seeing the result is exactly like a GDB session, just in Python syntax.
- **`ipython3`** isn't preinstalled here and there's no `pip`/root sudo — resolved via `apt-get download` (no root needed) + `dpkg-deb -x` into a user-local prefix, already wired into `../script/0_env_var_setup.sh`.
- **Real GDB-remote-to-bare-metal exists** (`--allow-debug-plugin --plugin GDBRemoteConnection.so`) but isn't bundled with the free AEM FVP download — it's in the separately-licensed "TPIP" add-on.
- **OS-hosted GDB** (`gdbserver` in a booted Linux guest) is real but needs a running OS — not applicable to raw bare-metal.
- **Arm Debugger (VS Code extension)** is installed and can attach to an already-running Iris session (`connect_existing_model`), and genuinely connects with the right `--cdb-entry` config — but stops at licensing: the free Keil MDK Community license covers launching it, not obtaining a debug license for an Armv8-A/Armv9 target (Keil MDK is scoped to Cortex-M). A real Cortex-A/Armv9 session through it needs a paid Arm Development Studio-class UBL product.
- **Net result:** the raw Python `iris.debug` client is the actually-usable free path — `../script/run_base_debug_iris/run_base_debug_iris_connect.py` gives you exactly that, ready to go.

## Iris debug API cheat sheet

Arm doesn't publish a consolidated Iris debug API reference — the
`iris.debug` module's own docstrings are the only real documentation.
Everything below was verified hands-on against a running FVP as part of
[`../../arm_bare_metal_multi`](../../arm_bare_metal_multi) (see its `README.md`), not copied from an official cheat sheet
(none exists).

### Connecting

```python
from iris.debug.Model import NewNetworkModel
model = NewNetworkModel(host="localhost", port=7100, timeoutInMs=10000, synchronous=True)
cpu0 = model.get_target("component.<SimName>.cluster0.cpu0")
model.release()   # when done
```
- `synchronous=True` is **required** for `step()` to exist at all (only
  `SyncTarget` has it; the default async target doesn't).
- Target names: `component.<SimName>.<path>` — list them all with
  `model.get_target_info()` (a generator of
  `TargetInfo(instance_name, target_name, ...)`).

### Closing the session safely

A halted core stays halted across `model.release()` — verified: it does
**not** auto-resume just because the debug client disconnected. So:

1. If you want the core(s) to keep running after you disconnect,
   `resume_all()` first (see below — one call, all cores). **Skip this**
   if you're going to restart the simulator anyway (the usual case, and
   the default workflow for this project) — there's nothing to "clean up"
   by resuming a process you're about to kill.
2. `model.release()` — cleanly disconnects from the FVP's Iris server
   (rather than just dropping the socket).
3. Then exit `ipython3`/`python3` (`Ctrl+D`, or `exit`) — it'll ask
   "Do you really want to exit ([y]/n)?"; `y` (or Enter) confirms.

This only closes the debug *client*. The FVP simulator itself
(`FVP_Base_RevC-2xAEMvA`) keeps running wherever `make run-base-debug`
was launched — `Ctrl+C` there, or `pkill -f FVP_Base_RevC` from another
shell, to stop that too.

### Execution control

| Call | Notes |
|---|---|
| `cpu.set_execution_state(False)` / `(True)` | halt / resume flag — **real bool**, not `"stop"`/`"run"`. **On a synchronous connection this does NOT make execution progress** — verified: PC stayed frozen for 1.5 real seconds with the flag reporting `True` the whole time. `SyncTarget` has no free-run RPC at all; only `step()` advances it |
| `cpu.get_execution_state()` | returns bool (just the flag above, not "is it actually moving") |
| `cpu.step(count=1, unit='instruction')` | single/multi-step — sync model only, and the *only* real way to advance a synchronous target. **Across BL31's secure → non-secure `eret` it uses up 2 extra counts**: `count` 1 or 2 never completes (cpu0 free-runs), `count=3` lands on BL33 entry (see "Crossing BL31 → BL33" above). **It runs only that one core; every other core stays frozen** — verified 2026-11-23: stepping only `cpu0` from reset to Linux `/init` left `cpu1` at PC `0x0` with nothing retired, and Linux logged `CPU1: failed to come online` after its 5 s timeout. Stepping a powered-off core returns at once without executing anything. A large `count` works fine as a practical "run" — e.g. `cpu.step(count=100000)` drove an entire PSCI CPU_ON handshake to completion in one call in the bare-metal project. **A hit breakpoint stops it early** — verified: `cpu0.step(count=1000)` with `add_bpt_prog(smc_handler)` set returned with PC exactly on `smc_handler`, so step-with-big-count + breakpoint is the GDB `continue` equivalent |
| `cpu.get_pc()` | current PC |
| `cpu.get_instruction_count()` | retired-instruction counter (per-target, not cumulative from reset) |
| `resume_all()` / `halt_all()` / `step_all()` (from `../script/run_base_debug_iris/run_base_debug_iris_connect.py`) | one call each to set/step every core — no bulk primitive exists in the Iris API itself; these just loop `(cpu0, cpu1)` for you. `step_all(n)` runs cpu0 for `n`, **then** cpu1 for `n` (sequential, not concurrent). `resume_all()` alone only sets the flag, per the caveat above |
| `step_interleaved(count, chunk=1_000_000)` (from `../script/run_base_debug_iris/run_base_debug_iris_connect.py`) | advances every core by `count`, round-robin in `chunk`-sized slices, so the cores progress together. **Use this for anything SMP** (Linux secondary bring-up, spinlocks, IPIs) |

Quick summary, since the distinction above is easy to miss:

| Want to... | Use |
|---|---|
| Advance one core (others frozen) | `cpu.step(count=...)` |
| Advance cores that must run together (Linux SMP) | `step_interleaved(count, chunk=1_000_000)` |
| Advance each core in turn (independent work) | `step_all(count=100000)` |
| Just set the running/halted flag (no forward progress) | `resume_all()` / `halt_all()` |

### Registers

| Call | Notes |
|---|---|
| `cpu.read_register(name)` | e.g. `"X1"`, `"PC"`, `"MPIDR_EL1"`, `"SCR_EL3"` |
| `cpu.write_register(name, value)` | |
| `cpu.read_all_registers()` | dict of everything — **keyed by numeric register ID, not by name** (verified 2026-11-23: keys `0, 1, 2, …`, 2086 entries), so `regs["X0"]` fails. Use `read_register(name)` to read by name |
| `cpu.has_register(name)` | check before reading something arch-conditional — e.g. `has_register("CurrentEL")` returns `False` on this FVP, and `read_register("CPSR")` raises `ValueError`. To tell the EL at an exception entry, read `SPSR_EL3` (M[3:0]) instead, e.g. `0x3cd` = EL3h at `bl31_entrypoint` |

### Memory

| Call | Notes |
|---|---|
| `cpu.read_memory(addr, size=1, count=1, memory_space=None)` | returns `bytearray`, always `size*count` long |
| `cpu.write_memory(addr, data, size=1, count=None)` | `data` can be an int if `count=1`, else bytes/bytearray |
| `cpu.memory_spaces_by_name` | dict — `'Physical Memory (Secure)'`/`'SP'`, `'...(Non Secure)'`/`'NP'`, `'Current'`, etc. |

`read_memory()` returns a `bytearray`, whose default repr in ipython is
noisy (`bytearray(b'\xa0\x008\xd5')`). For raw hex, either call `.hex()`
directly on the result (`cpu.read_memory(addr, size=1, count=4).hex()` →
`'a00038d5'`), or use `dump_mem(cpu, address, count=16)` from
`../script/run_base_debug_iris/run_base_debug_iris_connect.py` for a multi-row `hexdump`-style view with
offsets.

Gotcha we hit directly: some real hardware peripherals (e.g. this FVP's
power controller, see `../../arm_bare_metal_multi/src/test.s`) silently **reject**
`write_memory()` — the debug backdoor can't reach them — but a genuine
CPU-issued `str` (single-stepped) works fine. If a write mysteriously
fails on a peripheral address, that's why.

### Breakpoints / watchpoints

| Call | Notes |
|---|---|
| `cpu.add_bpt_prog(addr, memory_space=None)` | instruction breakpoint. **`memory_space=None` means the core's *current* space** (secure while in TF-A), so a breakpoint on code in another world/EL never fires unless you name its space. The core's spaces (`cpu.memory_spaces_by_name`) are **per exception level**, and `S`/`N` are aliases, not security states. Space IDs (verified 2026-11-23): `Secure Monitor` = `S` (0, EL3), `Hyp` (1, EL2), `Guest` = `N` (2, EL1/EL0; the bare-metal project's *secure* EL1 code also reports `Guest`/`N`), `IPA` (3), plus physical `SP`/`NP`/`Physical Memory (…)` and `Current`. **Physical spaces are rejected** for code breakpoints (`E_unsupported_argument_value`). Verified 2026-11-23: `Hyp` catches BL33 entry at `0x88000000` |
| `cpu.add_bpt_mem(addr, on_read=True, on_write=True)` | memory watchpoint |
| `cpu.add_bpt_reg(name, on_read=True, on_write=True)` | register watchpoint — Arm's own docstring says "no Arm models support this as of 2013," untested here |
| `cpu.remove_bpt(bpt.number)` | **note the `.number`** — passing the `Breakpoint` object itself raises `ValueError` |
| `cpu.get_hit_breakpoints()` | generator, valid after a run stops |

### Print debugging

Two different output channels — easy to look in the wrong terminal:

| Output | Appears in |
|---|---|
| Target-side semihosting (`hlt #0xf000` / `SYS_WRITE0` in `../../arm_bare_metal_multi/src/test.s`) | The FVP's own stdout — `build/run_base_debug.log` when redirected as above (`tail -f` it, or `uart_tail()`). **Never** in `ipython3`'s own output |
| Host-side probes (`hex(cpu.get_pc())`, `read_register()`, `dump_mem()`, `print()`) | Your `ipython3` session |

Semihosting text appears **exactly when the `hlt` instruction is
stepped** — verified: "PRIMARY…" was absent from the FVP log while `cpu0`
sat on the `smc_handler` breakpoint, and appeared only once `cpu0` was
single-stepped onward to `primary_loop`. So `cpu.step(1)` pins each
message to the instruction that emitted it, and a message that never
appears means that core never reached its `hlt`.

A verified sequence combining both:

```python
b = cpu0.add_bpt_prog(0x80000c00)            # smc_handler (from nm)
cpu0.step(count=1000)                        # stops at the breakpoint
[h.number for h in cpu0.get_hit_breakpoints()]   # [0]
[hex(cpu0.read_register(r)) for r in ("X0", "X1", "X2")]
# ['0xc4000003', '0x81000100', '0x8000100c'] = CPU_ON, cpu1 affinity, secondary_task
cpu0.remove_bpt(b.number)
dump_mem(cpu0, 0x80001020, 8)                # mailbox: zeros before handler runs
# step cpu0 on past the str -> mailbox reads 0c 10 00 80 ...; past the hlt -> "PRIMARY..." in the FVP log
```

Addresses above are from the current build — re-check with
`aarch64-linux-gnu-nm ../../arm_bare_metal_multi/test/output/test.elf` if that project's `src/test.s` changes.

### Other

- `cpu.disassemble(address, count=1)` returns a **generator**, not a string (verified 2026-11-23), so wrap it in `list(...)`. What each item contains is not yet checked. `dump_mem()` plus decoding by hand works (`f4 03 00 aa` = `mov x20, x0`).
- `model.get_target_info()` — enumerate every component (buses, caches,
  GIC, peripherals — not just CPUs).
