# Makefile — minimal multicore Linux boot + ftrace on Arm FVP
# Builds mainline Linux + boot-wrapper-aarch64 + a busybox rootfs from
# scratch, then boots all 4 cores on Foundation Platform and runs the
# kernel's `function` ftrace tracer across them. See doc/README.md.
#
# `source script/0_env_var_setup.sh` first — puts Foundation Platform,
# and the no-root-installed dtc/flex/bison, on PATH.
#
# Heavy, one-time steps (kernel source download + build, boot-wrapper
# clone + build) live under build/ and are NOT rebuilt once their target
# already exists — `make clean` only removes the fast-to-rebuild bits
# (dtb, rootfs squashfs, boot-wrapper binary); `make distclean` removes
# everything, including the ~140MB kernel source tree.

KERNEL_VER    := 6.8.12
BUILD_DIR     := build
KERNEL_TARBALL:= $(BUILD_DIR)/linux-$(KERNEL_VER).tar.xz
KERNEL_SRC    := $(BUILD_DIR)/linux-$(KERNEL_VER)
KERNEL_IMAGE  := $(KERNEL_SRC)/arch/arm64/boot/Image
DTB           := $(BUILD_DIR)/foundation-platform.dtb
BWA_DIR       := $(BUILD_DIR)/bwa
AXF           := $(BWA_DIR)/linux-system.axf
ROOTFS_SQFS   := $(BUILD_DIR)/rootfs.squashfs

FOUNDATION_HOME := $(HOME)/work/0_simulator/arm_fvp/Foundation_Platform_11.32_19
FOUNDATION_DTS  := $(FOUNDATION_HOME)/examples/foundation-platform.dts

# --- Base Platform RevC variant (run-base / run-base-debug) ---
# Same kernel Image and rootfs, different board: GICv3 (+ITS) instead of
# Foundation's GICv2, so it needs its own dtb and its own boot-wrapper
# build (--enable-gicv3). 2 cores — see dts/fvp-base-revc-2core.dts.
BASE_DTS_NAME := fvp-base-revc-2core
BASE_DTS_SRC  := dts/$(BASE_DTS_NAME).dts
BASE_DTS_DIR  := $(KERNEL_SRC)/arch/arm64/boot/dts/arm
BASE_DTB      := $(BASE_DTS_DIR)/$(BASE_DTS_NAME).dtb
BWA_BASE_DIR  := $(BUILD_DIR)/bwa-base2
BASE_AXF      := $(BWA_BASE_DIR)/linux-system.axf
IRIS_PORT     ?= 7100

# --- UEFI boot (default for base / run-base / run-base-debug) ---
# Same Base RevC board, kernel Image, dtb and rootfs, but booted through
# the standard Arm firmware stack instead of boot-wrapper:
#   TF-A BL1 (flash) -> BL2 -> BL31 (EL3, PSCI) -> EDK2 (BL33, NS-EL2)
#   -> UEFI Shell -> startup.nsh -> kernel EFI stub -> Linux
# The kernel is loaded as an EFI application over semihosting from
# UEFI_DIR (EDK2's SemihostFs), with our own dtb passed via dtb=.
TFA_TAG       := v2.15.0
# edk2-platforms has no tags and its master tracks edk2 master (the
# edk2-stable202608 tag is already too old for it: missing
# MdePkg/Library/ArmTransferListLib), so both are pinned to master SHAs
# that build together (verified 2026-11-17).
EDK2_SHA      := 8628578dacd38b327d4f9acf820c6914f4b3a48f
EDK2_PLAT_SHA := 4db2845d14425599238be86b8a73d288f7c0b4a6
TFA_DIR       := $(BUILD_DIR)/tf-a
EDK2_DIR      := $(BUILD_DIR)/edk2
EDK2_PLAT_DIR := $(BUILD_DIR)/edk2-platforms
EDK2_BUILD    := RELEASE
EDK2_FD       := $(BUILD_DIR)/Build/ArmVExpress-FVP-AArch64/$(EDK2_BUILD)_GCC/FV/FVP_AARCH64_EFI.fd
TFA_OUT       := $(TFA_DIR)/build/fvp/release
BL1           := $(TFA_OUT)/bl1.bin
FIP           := $(TFA_OUT)/fip.bin
UEFI_DIR      := $(BUILD_DIR)/uefi
# Run-time knobs: set them on the make command line, never by editing this
# file (doc/how_to_debug.md, "Make variables"). Each of UEFI_CMDLINE,
# UEFI_AUTOBOOT and UEFI_SHELL_CMDS regenerates startup.nsh when it changes.
#
# UEFI_CMDLINE: the kernel command line startup.nsh passes to the EFI stub.
UEFI_CMDLINE  := dtb=$(BASE_DTS_NAME).dtb console=ttyAMA0 earlycon=pl011,0x1c090000 root=/dev/vda rootfstype=squashfs ro init=/init
# UEFI_AUTOBOOT=0: startup.nsh doesn't boot Linux, so the UEFI Shell waits
# at its prompt (for memmap, map, dmem, devices, ...); type `boot.nsh` there
# to boot Linux. `make run-base-shell` is the shortcut. Pressing ESC at the
# Shell's countdown is unreliable over the UART socket (doc/how_to_debug.md).
UEFI_AUTOBOOT ?= 1
# UEFI_SHELL_CMDS: UEFI Shell commands, separated by ';', that startup.nsh
# runs before anything else, e.g. UEFI_SHELL_CMDS='map;memmap;dmem 0x88000000 0x40'.
# Their output lands in the log. Empty (default) keeps startup.nsh unchanged.
UEFI_SHELL_CMDS ?=

all: $(AXF) $(ROOTFS_SQFS)

# Base RevC is opt-in (not part of `all`): `make base`, or just
# `make run-base`, which builds it on demand. Default boot is TF-A + UEFI;
# the older boot-wrapper flow is `make base-bwa` / `make run-base-bwa`.
base: $(BL1) $(FIP) $(UEFI_DIR)/startup.nsh $(ROOTFS_SQFS)

base-bwa: $(BASE_AXF) $(ROOTFS_SQFS)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

# --- Device tree ---
# The FVP ships the matching source directly; only warns (cosmetic
# simple-bus/reg-property nits in the upstream dts), doesn't error.
$(DTB): | $(BUILD_DIR)
	dtc -I dts -O dtb -o $(DTB) $(FOUNDATION_DTS)

# --- Kernel ---
# NOT the host's Ubuntu distro kernel config — that one hangs at
# "NET: Registered PF_PACKET protocol family" on this board (ACPI/PCI/bus
# drivers probing hardware the model doesn't have). CONFIG_FTRACE +
# CONFIG_FUNCTION_TRACER are the point of this whole exercise.
$(KERNEL_TARBALL): | $(BUILD_DIR)
	curl -sL -o $(KERNEL_TARBALL) https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$(KERNEL_VER).tar.xz

$(KERNEL_SRC)/Makefile: $(KERNEL_TARBALL)
	tar -xf $(KERNEL_TARBALL) -C $(BUILD_DIR)
	touch $(KERNEL_SRC)/Makefile

$(KERNEL_IMAGE): $(KERNEL_SRC)/Makefile
	$(MAKE) -C $(KERNEL_SRC) ARCH=arm64 defconfig
	cd $(KERNEL_SRC) && scripts/config \
	  --disable CONFIG_ACPI --disable CONFIG_USB_SUPPORT \
	  --disable CONFIG_SOUND --disable CONFIG_DRM --disable CONFIG_PCI \
	  --disable CONFIG_WIRELESS --disable CONFIG_BT \
	  --disable CONFIG_SECURITY --disable CONFIG_SECURITY_APPARMOR \
	  --enable  CONFIG_VIRTIO_BLK --enable CONFIG_SQUASHFS \
	  --enable  CONFIG_SERIAL_AMBA_PL011_CONSOLE --enable CONFIG_DEBUG_FS \
	  --enable  CONFIG_FTRACE --enable CONFIG_FUNCTION_TRACER
	$(MAKE) -C $(KERNEL_SRC) ARCH=arm64 olddefconfig
	$(MAKE) -C $(KERNEL_SRC) ARCH=arm64 -j$$(nproc) Image

# --- boot-wrapper-aarch64 ---
# Foundation_Platform's --image= needs an ELF; a raw kernel Image isn't
# one. boot-wrapper wraps kernel+dtb into one, and is also what actually
# brings up the secondary cores (NR_CPUS baked in at its own build time —
# must match --cores= at launch, or CPU bring-up hangs).
$(BWA_DIR)/configure: | $(BUILD_DIR)
	git clone https://git.kernel.org/pub/scm/linux/kernel/git/mark/boot-wrapper-aarch64.git $(BWA_DIR)
	cd $(BWA_DIR) && autoreconf -i

$(AXF): $(BWA_DIR)/configure $(KERNEL_IMAGE) $(DTB)
	cd $(BWA_DIR) && ./configure --host=aarch64-linux-gnu \
	  --with-kernel-image=$(abspath $(KERNEL_IMAGE)) \
	  --with-dtb=$(abspath $(DTB)) \
	  --with-cmdline="console=ttyAMA0 earlycon=pl011,0x1c090000 root=/dev/vda rootfstype=squashfs ro init=/init"
	$(MAKE) -C $(BWA_DIR)

# --- Base RevC dtb + boot-wrapper ---
# The dts #includes the kernel's rtsm_ve-motherboard*.dtsi and
# dt-bindings headers, so it's copied into the kernel tree and built by
# kbuild (which runs cpp with the right include paths) rather than by a
# bare `dtc` like the Foundation dtb above.
$(BASE_DTB): $(BASE_DTS_SRC) $(KERNEL_SRC)/Makefile
	cp $(BASE_DTS_SRC) $(BASE_DTS_DIR)/
	$(MAKE) -C $(KERNEL_SRC) ARCH=arm64 arm/$(BASE_DTS_NAME).dtb

# Local clone of the already-cloned boot-wrapper (no second network fetch).
# boot-wrapper's NR_CPUS comes from the dtb's cpu nodes, and its cpu0 waits
# for ALL of them to pass through boot-wrapper before entering the kernel —
# hence pctl.startup in the run targets below.
$(BWA_BASE_DIR)/configure: $(BWA_DIR)/configure
	git clone -q $(BWA_DIR) $(BWA_BASE_DIR)
	cd $(BWA_BASE_DIR) && autoreconf -i

$(BASE_AXF): $(BWA_BASE_DIR)/configure $(KERNEL_IMAGE) $(BASE_DTB)
	cd $(BWA_BASE_DIR) && ./configure --host=aarch64-linux-gnu \
	  --with-kernel-image=$(abspath $(KERNEL_IMAGE)) \
	  --with-dtb=$(abspath $(BASE_DTB)) \
	  --with-cmdline="console=ttyAMA0 earlycon=pl011,0x1c090000 root=/dev/vda rootfstype=squashfs ro init=/init" \
	  --enable-gicv3
	$(MAKE) -C $(BWA_BASE_DIR)

# --- UEFI: EDK2 (BL33) ---
# Fetched by SHA (shallow) — see EDK2_SHA / EDK2_PLAT_SHA above.
# Native aarch64 host: GCC_AARCH64_PREFIX still has to be set for the
# GCC toolchain tag; the host's aarch64-linux-gnu-gcc fits.
# WORKSPACE must be the common parent of edk2/ and edk2-platforms/
# (WORKSPACE=edk2 breaks module output paths: "No rule to make target
# .../NorFlashDxe.map"); output lands in build/Build/.
# Default (non DT_SUPPORT) build: EDK2 publishes ACPI tables, which this
# kernel ignores (CONFIG_ACPI off) — it boots from the dtb= file instead.
# PcdUefiShellDefaultBootEnable=TRUE: ArmPkg's PlatformBootManagerLib
# registers the embedded Shell as an *inactive* option (hotkey 's' only),
# so with no bootable device BDS falls through to the setup front page and
# startup.nsh never runs. With this PCD BDS boots the Shell as its fallback
# (verified 2026-11-17: without it the run stops at the front page).
$(EDK2_DIR)/edksetup.sh: | $(BUILD_DIR)
	git init -q $(EDK2_DIR)
	cd $(EDK2_DIR) && git fetch -q --depth 1 https://github.com/tianocore/edk2.git $(EDK2_SHA) \
	  && git checkout -q FETCH_HEAD && git submodule update --init --depth 1

$(EDK2_PLAT_DIR)/Platform: | $(BUILD_DIR)
	git init -q $(EDK2_PLAT_DIR)
	cd $(EDK2_PLAT_DIR) && git fetch -q --depth 1 https://github.com/tianocore/edk2-platforms.git $(EDK2_PLAT_SHA) \
	  && git checkout -q FETCH_HEAD

$(EDK2_FD): $(EDK2_DIR)/edksetup.sh $(EDK2_PLAT_DIR)/Platform
	$(MAKE) -C $(EDK2_DIR)/BaseTools
	cd $(BUILD_DIR) && export WORKSPACE=$$PWD \
	  PACKAGES_PATH=$$PWD/edk2:$$PWD/edk2-platforms \
	  GCC_AARCH64_PREFIX=aarch64-linux-gnu- && \
	  . edk2/edksetup.sh && \
	  build -a AARCH64 -t GCC -b $(EDK2_BUILD) -n $$(nproc) \
	    -p Platform/ARM/VExpressPkg/ArmVExpress-FVP-AArch64.dsc \
	    --pcd gArmTokenSpaceGuid.PcdUefiShellDefaultBootEnable=TRUE

# --- UEFI: TF-A (BL1, BL2, BL31 in a FIP with EDK2 as BL33) ---
# FVP_CLUSTER_COUNT/FVP_MAX_CPUS_PER_CLUSTER shape TF-A's PSCI topology
# (and its generated HW_CONFIG dtb) to the same 1x2 cores as the model
# and our dts.
# CTX_INCLUDE_AARCH32_REGS=0: with cluster0.has_arm_v9-0=1 the model's
# EL1 is AArch64-only, and TF-A's default (=1) makes BL1 print "EL1
# supports AArch64-only. Please set build flag CTX_INCLUDE_AARCH32_REGS
# = 0" and reset-loop forever (verified 2026-11-17).
$(TFA_DIR)/Makefile: | $(BUILD_DIR)
	git clone --depth 1 -b $(TFA_TAG) https://git.trustedfirmware.org/TF-A/trusted-firmware-a.git $(TFA_DIR)

$(BL1) $(FIP) &: $(TFA_DIR)/Makefile $(EDK2_FD)
	$(MAKE) -C $(TFA_DIR) CROSS_COMPILE=aarch64-linux-gnu- PLAT=fvp \
	  FVP_CLUSTER_COUNT=1 FVP_MAX_CPUS_PER_CLUSTER=2 \
	  CTX_INCLUDE_AARCH32_REGS=0 \
	  BL33=$(abspath $(EDK2_FD)) all fip

# --- UEFI: semihosting directory (what EDK2's SemihostFs exposes) ---
# Image (an arm64 Image is also a PE/COFF EFI app via CONFIG_EFI_STUB),
# the dtb, and startup.nsh, which the UEFI Shell runs automatically.
# With the defaults (UEFI_AUTOBOOT=1, no UEFI_SHELL_CMDS, default
# UEFI_CMDLINE), startup.nsh is byte-identical to before these knobs
# existed: the EFI stub's load address 0xf6441578 was measured with it.
# The stamp holds all three settings and is rewritten only when one of
# them changes, so changing any of them regenerates startup.nsh.
UEFI_NSH_STAMP := $(UEFI_DIR)/.startup_nsh_config
UEFI_NSH_CONFIG = autoboot=$(UEFI_AUTOBOOT) cmds=$(UEFI_SHELL_CMDS) cmdline=$(UEFI_CMDLINE)

$(UEFI_NSH_STAMP): FORCE
	@case '$(UEFI_AUTOBOOT)' in 0|1) ;; *) echo "UEFI_AUTOBOOT must be 0 or 1 (got '$(UEFI_AUTOBOOT)')" >&2; exit 1;; esac
	@mkdir -p $(UEFI_DIR)
	@printf '%s\n' '$(UEFI_NSH_CONFIG)' | cmp -s - $@ || printf '%s\n' '$(UEFI_NSH_CONFIG)' > $@
	@rm -f $(UEFI_DIR)/.uefi_autoboot   # older stamp name

$(UEFI_DIR)/startup.nsh: $(KERNEL_IMAGE) $(BASE_DTB) Makefile $(UEFI_NSH_STAMP)
	mkdir -p $(UEFI_DIR)
	cp $(KERNEL_IMAGE) $(UEFI_DIR)/Image
	cp $(BASE_DTB) $(UEFI_DIR)/
	{ cmds='$(UEFI_SHELL_CMDS)'; IFS=';'; for c in $$cmds; do printf '%s\r\n' "$$c"; done; \
	  if [ '$(UEFI_AUTOBOOT)' = 0 ]; then \
	    printf 'echo "startup.nsh: UEFI_AUTOBOOT=0, staying in the UEFI Shell (type boot.nsh to boot Linux)"\r\n'; \
	  else \
	    printf 'echo "startup.nsh: launching Linux EFI stub"\r\nImage %s\r\n' '$(UEFI_CMDLINE)'; \
	  fi; } > $@
	if [ '$(UEFI_AUTOBOOT)' = 0 ]; then \
	  printf 'echo "startup.nsh: launching Linux EFI stub"\r\nImage %s\r\n' '$(UEFI_CMDLINE)' > $(UEFI_DIR)/boot.nsh; \
	else rm -f $(UEFI_DIR)/boot.nsh; fi

# --- Rootfs ---
# busybox-static squashfs; rootfs/init mounts debugfs, runs
# rootfs/ftrace_test.sh (function-tracer capture on every online CPU,
# prints FTRACE_RESULT PASS|FAIL then FTRACE_DONE), then execs a real shell (see rootfs/init's
# comments for why the exec matters).
# busybox is not tracked in git (binary): copied from the host's
# busybox-static package (static aarch64, so it runs as-is in the rootfs).
rootfs/bin/busybox:
	cp /usr/bin/busybox $@

$(ROOTFS_SQFS): rootfs/init rootfs/ftrace_test.sh rootfs/bin/busybox | $(BUILD_DIR)
	mksquashfs rootfs/ $(ROOTFS_SQFS) -all-root -noappend

# --- Run ---
# --cores=4 must match boot-wrapper's --with-cpu-nr above.
run: $(AXF) $(ROOTFS_SQFS)
	Foundation_Platform --image=$(AXF) --cores=4 --no-gicv3 \
	  --block-device=$(ROOTFS_SQFS) --read-only --uart0-outfile=-

# --- Run under Base Platform RevC (2 cores) ---
# Needs FVP_Base_RevC-2xAEMvA on PATH (script/0_env_var_setup.sh).
# NUM_CORES trims the model to match the dtb's 2 CPUs.
# Console: UART0 is echoed to stdout (out_file=-) and also served
# interactively on TCP port 5000 (`nc localhost 5000`), as with `run`.
# unbuffered_output=1: without it the model block-buffers UART output
# when stdout is a file, so a redirected log only fills in at exit.
BASE_COMMON_ARGS = \
	  -C bp.secure_memory=0 \
	  -C bp.vis.disable_visualisation=1 \
	  -C bp.terminal_0.start_telnet=0 \
	  -C bp.pl011_uart0.out_file=- \
	  -C bp.pl011_uart0.unbuffered_output=1 \
	  -C bp.virtioblockdevice.image_path=$(ROOTFS_SQFS) \
	  -C bp.virtioblockdevice.read_only=1 \
	  -C cluster0.NUM_CORES=2 -C cluster1.NUM_CORES=0 \
	  -C cluster0.has_arm_v9-0=1

# Default: TF-A + UEFI (TF-A BL1 -> BL2 -> BL31 -> EDK2 -> Shell -> EFI stub).
#   - no -a: BL1 is the secure flash (reset vector), the FIP is NOR flash0
#   - no pctl.startup: TF-A expects only cpu0 at reset and powers cpu1
#     on through the FVP power controller on PSCI CPU_ON
#   - no refcounter param: TF-A starts the system counter itself
#   - semihosting-cwd: the directory EDK2's SemihostFs shows to the Shell
BASE_FVP_ARGS = $(BASE_COMMON_ARGS) \
	  -C bp.secureflashloader.fname=$(BL1) \
	  -C bp.flashloader0.fname=$(FIP) \
	  -C cluster0.cpu0.semihosting-cwd=$(abspath $(UEFI_DIR)) \
	  -C cluster0.cpu1.semihosting-cwd=$(abspath $(UEFI_DIR))

# boot-wrapper flow (run-base-bwa*). Two params are required here and both
# were root-caused live (see doc/README.md):
#   bp.refcounter.non_arch_start_at_default=1 — starts the system counter
#     (normally TF-A's job; boot-wrapper doesn't do it). Without it
#     CNTPCT_EL0 stays 0 and Linux hangs forever in GIC ITS init
#     (its_wait_for_range_completion -> __delay never times out).
#   pctl.startup=0.0.*.* — powers BOTH cluster0 cores at reset (default
#     is cpu0 only). boot-wrapper's cpu0 waits for every dtb CPU to check
#     in before entering the kernel; without this it hangs right after
#     "CPU0: (MPIDR ...) initializing...".
BASE_BWA_FVP_ARGS = $(BASE_COMMON_ARGS) -a $(BASE_AXF) \
	  -C bp.refcounter.non_arch_start_at_default=1 \
	  -C pctl.startup=0.0.*.*

# BASE_EXTRA: extra model args, e.g. script/1_run_base_ftrace.sh passes
#   -C bp.pl011_uart0.shutdown_tag=FTRACE_DONE  (model exits after the test)
run-base: base
	FVP_Base_RevC-2xAEMvA $(BASE_FVP_ARGS) $(BASE_EXTRA)

# Run existing binaries without building: deliberately NO prerequisites, so
# make never writes to the files it runs (a copied or read-only bundle works).
# Point them elsewhere with BL1= FIP= UEFI_DIR= ROOTFS_SQFS= (BASE_AXF= and
# ROOTFS_SQFS= for the boot-wrapper one). The build-time knobs (UEFI_CMDLINE,
# UEFI_AUTOBOOT, UEFI_SHELL_CMDS) have no effect here: startup.nsh runs as is.
check_files = @for f in $(1); do [ -r "$$f" ] || { echo "missing: $$f (this target doesn't build)" >&2; exit 1; }; done

run-base-only:
	$(call check_files,$(BL1) $(FIP) $(ROOTFS_SQFS) $(UEFI_DIR)/Image $(UEFI_DIR)/$(BASE_DTS_NAME).dtb $(UEFI_DIR)/startup.nsh)
	FVP_Base_RevC-2xAEMvA $(BASE_FVP_ARGS) $(BASE_EXTRA)

run-base-bwa-only:
	$(call check_files,$(BASE_AXF) $(ROOTFS_SQFS))
	FVP_Base_RevC-2xAEMvA $(BASE_BWA_FVP_ARGS) $(BASE_EXTRA)

# run-base, but the UEFI Shell waits at its prompt instead of booting Linux,
# and you type into UART0 in this same terminal (script/uart_console.py:
# the model's output goes to SHELL_LOG; Ctrl-] quits and stops the model).
# Press Enter once first: the first keystroke can be lost. boot.nsh boots Linux.
SHELL_LOG := $(BUILD_DIR)/run_base_shell.log

run-base-shell:
	$(MAKE) base UEFI_AUTOBOOT=0
	python3 script/uart_console.py --log $(SHELL_LOG) -- \
	  FVP_Base_RevC-2xAEMvA $(BASE_FVP_ARGS) $(BASE_EXTRA)

# Same, plus an Iris debug server. With -I and no -R the model does NOT
# run until a client drives it — model.run() on an async connection, or
# cpu.step() on a synchronous one (see doc/README.md).
# The hint goes to the terminal (/dev/tty), so it shows even when stdout is
# redirected to a log; with no terminal it falls back to stdout.
IRIS_HINT = Iris server on port $(IRIS_PORT): the model waits at reset until a client steps it (this is not a hang). Connect from another terminal: $(if $(filter 7100,$(IRIS_PORT)),,IRIS_PORT=$(IRIS_PORT) )ipython3 -i script/run_base_debug_iris/run_base_debug_iris_connect.py <this log> (script/2_run_base_debug_iris.sh does launch + wait + connect in one)
SHOW_IRIS_HINT = @msg='$(IRIS_HINT)'; { echo "$$msg" > /dev/tty; } 2>/dev/null || echo "$$msg"

run-base-debug: base
	$(SHOW_IRIS_HINT)
	FVP_Base_RevC-2xAEMvA $(BASE_FVP_ARGS) -I --iris-port $(IRIS_PORT) $(BASE_EXTRA)

run-base-bwa: base-bwa
	FVP_Base_RevC-2xAEMvA $(BASE_BWA_FVP_ARGS) $(BASE_EXTRA)

run-base-bwa-debug: base-bwa
	$(SHOW_IRIS_HINT)
	FVP_Base_RevC-2xAEMvA $(BASE_BWA_FVP_ARGS) -I --iris-port $(IRIS_PORT) $(BASE_EXTRA)

# clangd databases (compile_commands.json) for the kernel, EDK2, TF-A and
# boot-wrapper. Rebuilds in a temporary copy; build/'s binaries stay as is.
compile-db:
	script/3_compile_db.sh

clean:
	rm -f $(DTB) $(ROOTFS_SQFS) $(AXF) $(BASE_DTB) $(BASE_AXF)
	rm -rf $(UEFI_DIR)

distclean: clean
	rm -rf $(BUILD_DIR)

.PHONY: all base base-bwa run run-base run-base-only run-base-bwa-only run-base-shell run-base-debug run-base-bwa run-base-bwa-debug compile-db clean distclean FORCE
