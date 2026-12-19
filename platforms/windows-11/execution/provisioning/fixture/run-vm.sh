#!/bin/bash
# Launch the fixture VM. Requires QEMU for Windows (qemu-system-x86_64.exe),
# OVMF firmware files, and the disks described in ../fixture-build.md.
#
# Environment overrides:
#   VM_DIR     scratch dir holding disk.qcow2 / install.qcow2 / unattend.iso
#              / OVMF_CODE_4M.fd / OVMF_VARS.fd   (default: /d/work/vm)
#   QEMU       qemu-system-x86_64.exe path
#   SSH_PORT   hostfwd port for guest sshd       (default: 2223)
#   MON_PORT   QEMU monitor port                 (default: 4444)
#   SER_PORT   serial TCP port                   (default: 5555)
set -euo pipefail

VM_DIR=${VM_DIR:-/d/work/vm}
QEMU=${QEMU:-/d/work/qemu/qemu-system-x86_64.exe}
SSH_PORT=${SSH_PORT:-2223}
MON_PORT=${MON_PORT:-4444}
SER_PORT=${SER_PORT:-5555}

exec "$QEMU" \
  -machine q35 -accel tcg,thread=multi -cpu max -m 8192 -smp 4 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$VM_DIR/ovmf/data/usr/share/OVMF/OVMF_CODE_4M.fd" \
  -drive if=pflash,format=raw,unit=1,file="$VM_DIR/OVMF_VARS.fd" \
  -drive file="$VM_DIR/disk.qcow2",if=none,id=hd0,format=qcow2 -device ich9-ahci,id=ahci -device ide-hd,drive=hd0,bus=ahci.0 \
  -drive file="$VM_DIR/install.qcow2",if=none,id=hd1,format=qcow2 -device ide-hd,drive=hd1,bus=ahci.3 \
  -drive file="$VM_DIR/unattend.iso",if=none,id=cd1,media=cdrom -device ide-cd,drive=cd1,bus=ahci.2 \
  -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$SSH_PORT"-:22 -device e1000,netdev=n0 \
  -display none \
  -monitor tcp:127.0.0.1:"$MON_PORT",server=on,wait=off \
  -serial tcp:127.0.0.1:"$SER_PORT",server=on,wait=off \
  -debugcon file:"$(cygpath -w "$VM_DIR" 2>/dev/null || echo "$VM_DIR")\debug.log" -global isa-debugcon.iobase=0x402 \
  -boot order=d
