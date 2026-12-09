# Regression report

Results of `script/6_handoff_regress.sh` on published bundles
(`script/5_publish_artifacts.sh`), and known issues seen in passing runs.
Raw results are in `regress/results/<sha>/` (not tracked).

## Bundle and scripts numbers

- **Bundle** is the short hash of the commit the binaries were built from:
  `5_publish_artifacts.sh` publishes to `artifacts/$(git rev-parse --short HEAD)/`,
  and its `MANIFEST` records the full hash (`commit:`). It refuses to publish
  when `git status --porcelain` shows changes, so the tracked source matches
  that commit.
- **Scripts** is the commit the regression's run scripts came from
  (`summary.json` → `"scripts"`, from `git describe --always --dirty`). A
  bundle holds binaries only; `1_run_base_ftrace.sh` and
  `6_handoff_regress.sh` come from whatever is checked out at run time, so
  this can differ from the bundle (e.g. bundle `be40076`, scripts `6470f3a`).
- **Caveat: "built from" assumes make rebuilt everything that changed.**
  Publishing runs `make base base-bwa`, which is incremental. The kernel
  `Image` rule depends only on the kernel tree's own `Makefile`, not on the
  project `../Makefile`, so a commit that only changes the kernel
  `scripts/config` flags would reuse the old `Image` under the new hash (read
  from the rule, not tested). After changing kernel config flags, delete
  `build/linux-6.8.12` before publishing. Host inputs (toolchain, busybox
  copied from the host) aren't pinned by the commit either.

## Runs

| Bundle | Scripts | UEFI | boot-wrapper | Notes |
|---|---|---|---|---|
| `9d6f1f9` | `9d6f1f9` | PASS, 113 s | PASS, 71 s | binaries identical to `be40076` (commit changed scripts/docs only); Codex ran `--run` once, no triage |
| `be40076` | `6470f3a` | PASS, 127 s | PASS, 88 s | |

Both boots in each run: 2 CPUs online at EL2, ftrace entries on both CPUs
(~9,300 each), `FTRACE_RESULT PASS`.

## Known issues

Both appear in every run so far, in both boots (UEFI and boot-wrapper), and
don't affect the boot or the ftrace test. Left as is on purpose.

### SP804 timers fail to initialize

```
timer_sp804: timer clock not found: -517
timer_sp804: arm,sp804 clock not found: -2
Failed to initialize '/bus@8000000/motherboard-bus@8000000/iofpga-bus@300000000/timer@110000': -22
(same three lines for timer@120000)
```

- **Cause:** the SP804 timers take their clocks from the SP810 system
  controller (`v2m_sysctl` in `rtsm_ve-motherboard.dtsi`), but the SP810
  clock driver isn't built: `CONFIG_CLK_SP810` defaults to `y` only for
  32-bit Arm (`default y if (ARCH_VEXPRESS && ARM)`), so arm64 `defconfig`
  leaves it off. `of_clk_get()` then returns `-EPROBE_DEFER` (-517), the
  driver's fallback `clk_get_sys("sp804", …)` returns `-ENOENT` (-2), and
  `sp804_of_init()` gives up with `-EINVAL` (-22)
  (`drivers/clocksource/timer-sp804.c`, `timer-probe.c`).
- **Impact:** none. The kernel uses the Arm generic timer
  (`arch_timer: cp15 timer(s) running at 100.00MHz`,
  `Switched to clocksource arch_sys_counter`); the SP804 would only be a
  lower-rated extra.
- **Fix, if wanted:** add `--enable CONFIG_CLK_SP810` to the kernel
  `scripts/config` call in `../Makefile`. Changes the kernel image: rebuild,
  publish a new bundle, rerun the regression.

### vexpress-sysreg GPIO cells have no device-tree node

```
basic-mmio-gpio: Failed to locate of_node [id: -2]      (x3)
```

- **Cause:** `drivers/mfd/vexpress-sysreg.c` always registers three
  `basic-mmio-gpio` cells (`sys_led`, `sys_mci`, `sys_flash`) and looks for
  matching child nodes under `sysreg@10000`. The arm64 FVP device tree
  (`rtsm_ve-motherboard.dtsi`) has none; the 32-bit Versatile Express ones
  do (`vexpress-v2m.dtsi`, `vexpress-v2m-rs1.dtsi`). `mfd-core.c` warns and
  registers each cell without a node.
- **Impact:** none for this test: these are the board's LED, MMC
  card-detect and flash write-protect bits. The flash is driven by
  `physmap-flash`, which comes up right after.
- **Fix, if wanted:** add the three child nodes under `v2m_sysreg` in
  `../dts/fvp-base-revc-2core.dts`, copied from `vexpress-v2m-rs1.dtsi`.
  Same rebuild/publish/rerun as above.
