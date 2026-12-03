#!/bin/bash
# Publish the Base RevC binaries of the current commit as a read-only bundle:
#   artifacts/<short sha>/bin/{bl1.bin,fip.bin,rootfs.squashfs,linux-system.axf,uefi/}
#   artifacts/<short sha>/MANIFEST
# Brings the build up to date first (make base base-bwa, default settings),
# then copies. Doesn't boot anything: run the regression on the bundle with
# the command printed at the end (NOBUILD=1, so nothing is rebuilt).
#
# Refuses to publish if the working tree has uncommitted changes (the bundle
# would not match its SHA) or if this commit is already published.
#
# Usage (from anywhere): script/5_publish_artifacts.sh
# Check a bundle:        cd artifacts/<sha> && sha256sum -c --status MANIFEST
# Delete a bundle:       chmod -R u+w artifacts/<sha> && rm -r artifacts/<sha>

PROJ=$(cd "$(dirname "$0")/.." && pwd)
source "$PROJ/script/0_env_var_setup.sh"
set -eo pipefail
cd "$PROJ"

SHA=$(git rev-parse --short HEAD)
OUT=artifacts/$SHA

DIRTY=$(git status --porcelain)
if [ -n "$DIRTY" ]; then
    printf 'uncommitted changes; commit them before publishing:\n%s\n' "$DIRTY" >&2
    exit 1
fi
if [ -e "$OUT" ]; then
    echo "$OUT is already published (bundles are never overwritten)" >&2
    exit 1
fi

# Defaults on purpose: a UEFI_AUTOBOOT=0 bundle would wait at the UEFI Shell.
make base base-bwa UEFI_AUTOBOOT=1 UEFI_SHELL_CMDS=

# Assemble next to the final path, then rename, so artifacts/<sha> is either
# complete or absent.
mkdir -p artifacts
TMP=$(mktemp -d artifacts/.publish.XXXXXX)
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
chmod 755 "$TMP"   # mktemp makes it 700

mkdir -p "$TMP/bin/uefi"
cp build/tf-a/build/fvp/release/{bl1,fip}.bin build/rootfs.squashfs \
   build/bwa-base2/linux-system.axf "$TMP/bin/"
cp build/uefi/{Image,fvp-base-revc-2core.dtb,startup.nsh} "$TMP/bin/uefi/"

FVP_VERSION=$(FVP_Base_RevC-2xAEMvA --version | sed -n '/Fast Models/p')
{
    echo "commit:      $(git rev-parse HEAD)"
    echo "published:   $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "fvp:         $FVP_VERSION"
    echo "startup.nsh: $(cat build/uefi/.startup_nsh_config)"
    echo
    (cd "$TMP" && find bin -type f | sort | xargs sha256sum)
} > "$TMP/MANIFEST"

chmod -R a-w "$TMP"
mv -T "$TMP" "$OUT"
trap - EXIT

B=$OUT/bin
echo
cat "$OUT/MANIFEST"
cat <<END

published $OUT ($(du -sh "$OUT" | cut -f1)). Run the regression on it:
  NOBUILD=1 BL1=$B/bl1.bin FIP=$B/fip.bin UEFI_DIR=$B/uefi ROOTFS_SQFS=$B/rootfs.squashfs \\
    script/1_run_base_ftrace.sh <log_file>
  BOOT=bwa NOBUILD=1 BASE_AXF=$B/linux-system.axf ROOTFS_SQFS=$B/rootfs.squashfs \\
    script/1_run_base_ftrace.sh <log_file>
END
