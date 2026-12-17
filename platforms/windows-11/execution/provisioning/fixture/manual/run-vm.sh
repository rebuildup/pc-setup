#!/bin/bash
# Launch the fixture VM in manual-apply mode: hd1 is install-manual.qcow2
# (FAT32 media whose boot.wim startnet.cmd runs apply-install.cmd ->
# diskpart + dism /Apply-Image + bcdboot, bypassing the windowsPE
# compatibility scan entirely). See fixture-build.md "Manual apply".
#
# Environment overrides: same as run-vm.sh (VM_DIR/QEMU/SSH_PORT/MON_PORT/SER_PORT/NEED_GIB)
# VM_DIR and QEMU are admission-checked by placement/guard.ps1 (pc-setup#542).
set -euo pipefail

GUARD_PS1="$(cd "$(dirname "$0")/../../../.." && pwd)/placement/guard.ps1"

VM_DIR=${VM_DIR:-}
if [ -z "$VM_DIR" ]; then
  echo "run-vm.sh: VM_DIR is required -- point it at scratch storage on an eligible fixed internal volume (see platforms/windows-11/placement/guard.ps1). The portable SSD is not eligible (pc-setup#542)." >&2
  exit 2
fi
QEMU=${QEMU:-$(command -v qemu-system-x86_64 || command -v qemu-system-x86_64.exe || true)}
if [ -z "$QEMU" ]; then
  echo "run-vm.sh: qemu-system-x86_64 not found on PATH; set QEMU= to an eligible install location" >&2
  exit 2
fi

powershell -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$GUARD_PS1")" \
  -Path "$VM_DIR" -NeedGiB "${NEED_GIB:-45}" || exit 2
powershell -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$GUARD_PS1")" \
  -Path "$QEMU" -NeedGiB 0 -ReserveGiB 0 || exit 2
SSH_PORT=${SSH_PORT:-2223}
MON_PORT=${MON_PORT:-4444}
SER_PORT=${SER_PORT:-5555}

exec "$QEMU" \
  -machine q35 -accel tcg,thread=multi -cpu max -m 8192 -smp 4 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$VM_DIR/ovmf/data/usr/share/OVMF/OVMF_CODE_4M.fd" \
  -drive if=pflash,format=raw,unit=1,file="$VM_DIR/OVMF_VARS.fd" \
  -drive file="$VM_DIR/disk.qcow2",if=none,id=hd0,format=qcow2 -device ich9-ahci,id=ahci -device ide-hd,drive=hd0,bus=ahci.0 \
  -drive file="$VM_DIR/install-manual.qcow2",if=none,id=hd1,format=qcow2 -device ide-hd,drive=hd1,bus=ahci.3 \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 -device e1000,netdev=n0 \
  -display none \
  -monitor tcp:127.0.0.1:"$MON_PORT",server=on,wait=off \
  -serial tcp:127.0.0.1:"$SER_PORT",server=on,wait=off \
  -debugcon file:"$(cygpath -w "$VM_DIR" 2>/dev/null || echo "$VM_DIR")\debug.log" -global isa-debugcon.iobase=0x402 \
  -boot order=d
