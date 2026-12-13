# Isolated boundary-test fixture (pc-setup#520)

QEMU/OVMF Windows 11 VM used to exercise the T3/T8 escape primitives that
must stay NOT_RUN on the production host. Disposable: no production state,
throwaway credentials, no secrets.

## Layout

- `unattend/autounattend.xml` — windowsPE disk config + Win11 LabConfig
  bypasses; specialize runs `fixture-setup.ps1`; oobeSystem creates
  `fixture` (admin, auto-logon = the interactive "victim" session) and
  `agent` (standard user, sshd session-0 target).
- `fixture/fixture-setup.ps1` — agent account + authorized_keys + LSA
  `SeDeny{,Remote}InteractiveLogonRight`; `C:\fixture` workdir; T8 marker
  objects (named event, DACL'd pipe, session-1 ROT COM) via AtLogOn task;
  sshd firewall rule.
- `fixture/id_fixture_agent{,.pub}` — throwaway ssh keypair.

## Build the install media (one-time)

The retail ISO is UDF-only; OVMF's UdfDxe loads `bootx64.efi` but
`StartImage` returns `Invalid Parameter` (reproduced 2026-12). Workaround:
FAT32 disk image, `install.wim` split to `.swm` (<4 GiB), `autounattend.xml`
at the volume root (setup treats it as removable boot media).

```powershell
# 1. copy ISO contents (mount via Mount-DiskImage) to D:\work\iso-src
# 2. split the wim (wimlib-imagex):
wimlib-imagex split sources\install.wim sources\install.swm 3800
#    -> install.swm install2.swm install3.swm ; delete install.wim
# 3. VHD -> FAT32 -> copy -> detach -> qemu-img convert -f vpc -O qcow2
```

`autounattend.xml` needs `<ProductKey><Key></Key><WillShowUI>Never</WillShowUI>`
or setup stops at the product-key page.

## Run

`run-vm.sh` (kept under the operator's scratch dir, not committed):

- `-machine q35 -accel tcg,thread=multi -cpu max` — **`-cpu max` is
  required**: the default `qemu64` lacks features Windows 11 26H2 needs and
  bootmgfw/winload triple-faults into a BDS retry loop.
- OVMF pflash: `OVMF_CODE_4M.fd` (ro) + per-VM `OVMF_VARS.fd`.
- Disks: `disk.qcow2` (install target, ahci.0), `install.qcow2` (FAT32
  media, ahci.3), `unattend.iso` (ahci.2).
- `-netdev user,hostfwd=tcp:127.0.0.1:2223-:22` + e1000.
- Serial = TCP `127.0.0.1:5555` (UEFI shell I/O), monitor = `127.0.0.1:4444`.

First boot: OVMF boot order puts the install disk last. In the UEFI shell:

```
map -r
bcfg boot add 0 FS0:\efi\boot\bootx64.efi "WinSetup"
reset
```

Serial needs doubled backslashes (`efi\\boot`) — the shell line editor eats
single `\x` escapes.

## After install

Autologon lands on `fixture`'s desktop (the interactive session). From the
host:

```
scp -i fixture/id_fixture_agent -P 2223 boundary-tests.ps1 agent@127.0.0.1:C:/fixture/
ssh -i fixture/id_fixture_agent -p 2223 agent@127.0.0.1 `
  powershell -NoProfile -File C:\fixture\boundary-tests.ps1 -FixtureMode `
    -ExpectedUser agent -InteractiveUser fixture -FixtureDir C:\fixture
```

T3 fires an InteractiveToken task as `agent`; T8 probes the session-1
markers. Both must come back denied for BOUNDARY to count them — a PASS
here is fixture evidence only and must be bound to the production host's
read-only facts (identity SID, LSA policy, sshd session-0) before it can
inform the production verdict. It does not certify production by itself.

Timing under TCG: POST ~1 min, boot to setup ~15 min, unattended install
~30–60 min. WHPX hangs inside OVMF DXE on this host (reproduced); TCG is
the working accelerator.
