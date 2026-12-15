# Isolated boundary-test fixture (pc-setup#520)

QEMU/OVMF Windows 11 VM used to exercise the T3/T8 escape primitives that
must stay NOT_RUN on the production host. Disposable: no production state,
throwaway credentials, no secrets.

## Layout

The fixture definition is committed under `provisioning/fixture/` so the VM
is reproducible and reusable for regression runs:

- `fixture/autounattend.xml` — template; `__FIXTURE_SETUP_ENCODED__`
  placeholder is replaced at ISO build time. windowsPE disk config + Win11
  LabConfig bypasses; specialize runs the embedded `setup.ps1`;
  oobeSystem creates `fixture` (admin, auto-logon = the interactive
  "victim" session) and `agent` (standard user, sshd session-0 target).
- `fixture/setup.ps1` — agent account + profile materialization
  (LogonUser+LoadUserProfile) + authorized_keys + LSA
  `SeDeny{,Remote}InteractiveLogonRight`; `C:\fixture` workdir; T8 marker
  objects (named event, DACL'd pipe, session-1 ROT COM) via an
  all-users Startup-folder VBS launcher (account-independent — the
  `fixture` account does not exist yet at the specialize pass);
  sshd firewall rule.
- `fixture/build-iso.py` — writes plain ISO9660 `unattend.iso` carrying
  `AUTOUNATTEND.XML;1` + `fixture-setup.ps1;1` (requires `pycdlib`).
- `fixture/gen-key.sh` — throwaway ssh keypair; private key stays
  operator-local, `agent.pub` is tracked. Re-run + rebuild ISO
  after rotation.
- `fixture/run-vm.sh` — QEMU launcher (env-overridable paths/ports).
- `fixture/watch-vm.py` — monitor `info blockstats` progress logger.
- `fixture/run-tests.sh` — scp + `-FixtureMode` run + evidence
  capture, one command after install completes.

## Build the install media (one-time)

The retail ISO is UDF-only; OVMF's UdfDxe loads `bootx64.efi` but
`StartImage` returns `Invalid Parameter` (reproduced 2026-12). Workaround:
FAT32 disk image, `install.wim` split to `.swm` (<4 GiB), `autounattend.xml`
at the volume root (setup treats it as removable boot media).

```powershell
# 1. copy ISO contents (mount via Mount-DiskImage) to an eligible scratch
#    dir on fixed internal storage (placement/guard.ps1 must pass; the
#    portable SSD is not eligible — pc-setup#542 / ADR-0039)
# 2. split the wim (wimlib-imagex):
wimlib-imagex split sources\install.wim sources\install.swm 3800
#    -> install.swm install2.swm install3.swm ; delete install.wim
# 3. VHD -> FAT32 -> copy -> detach -> qemu-img convert -f vpc -O qcow2
```

`autounattend.xml` needs `<ProductKey><Key></Key><WillShowUI>Never</WillShowUI>`
or setup stops at the product-key page.

## Manual apply — windowsPE bypass (2026-12-14)

The retail-path install stalled >24h inside the windowsPE compatibility
scan under TCG: single boot, all vCPUs busy, steady install-media reads,
but zero writes to the target disk and no observable phase transition
(#520 evidence). The compat scan is not part of the session-0 boundary
under test, so `install-manual.qcow2` skips windowsPE entirely:

- Same FAT32 media layout as `install.qcow2`, but `sources/boot.wim` has
  `Windows\System32\startnet.cmd` replaced (both indexes) with
  `fixture/manual/apply-install.cmd` via `wimlib-imagex update <wim> <idx>
  --command="add apply-install.cmd \Windows\System32\startnet.cmd"`.
  `startnet.cmd` runs before the WinPE shell, so `setup.exe` (and the
  compat scan) never launches; the script ends in `wpeutil reboot`.
- `apply-install.cmd` then: locates the media volume, dumps
  `list disk`/`list volume`, runs `diskpart` (GPT; 512 MiB FAT32 ESP `S:`,
  16 MiB MSR, NTFS `W:`), `dism /Apply-Image` of index 6 (Windows 11 Pro)
  from `install.swm`+`install2.swm`+`install3.swm`, `bcdboot
  W:\Windows /s S: /f UEFI`, and copies `autounattend.xml` to
  `W:\Windows\Panther\unattend.xml`.
- The `autounattend.xml` placed on the media root and in `Panther\` is
  the committed `autounattend.xml` template verbatim — it is NOT the
  stale `unattend3.iso` payload. Its specialize `RunSynchronousCommand`
  does NOT inline setup.ps1: `Path` is capped at 259 characters, so an
  `-EncodedCommand` payload (~23 KB) makes Setup reject the whole answer
  file ("could not parse or process ... for pass [specialize]"). Instead
  the template scans drive letters for `fixture-setup.ps1`, which must
  sit at the media root (a copy of the committed `setup.ps1`).
- Progress evidence: `X:\apply-install.log` mirrored to
  `W:\apply-install.log` + `W:\dism-apply.log` + `W:\apply-status.txt`
  (readable post-boot), and console echo is visible via screendump+OCR.
- First post-apply boot runs specialize (`setup.ps1` → sshd) →
  oobeSystem (accounts/autologon) → the usual `fixture/run-tests.sh`
  flow. `fixture/manual/run-vm.sh` attaches `install-manual.qcow2` as hd1 and no
  unattend cd — the unattend reaches the guest through `Panther\`.

Rebuild recipe (WSL2, no admin needed on host):

```bash
truncate -s 16G media.raw
# MBR: type-0c partition at sector 2048 spanning the disk
# (copy sector 0 from a known-good media image or sfdisk "2048,,0c,*")
sudo losetup -fP --show media.raw          # -> /dev/loopN
sudo mkfs.vfat -F 32 /dev/loopNp1
sudo mount /dev/loopNp1 mnt
cp -a /path/to/iso-src/. mnt/              # swm-split media contents
cp boot-manual.wim mnt/sources/boot.wim     # startnet patched, both idx
cp autounattend.xml mnt/autounattend.xml    # committed template, verbatim
cp setup.ps1 mnt/fixture-setup.ps1          # picked up by specialize scan
sync && sudo umount mnt && sudo losetup -d /dev/loopN
# then on Windows: qemu-img convert -f raw -O qcow2 media.raw install-manual.qcow2
# (format=raw also works directly; qcow2 is only for snapshot support)
```

Caveat: `apply-install.cmd` selects `disk 0` for partitioning — correct
for the current QEMU layout (hd0 = ahci.0 target, hd1 = ahci.3 media).
`list disk`/`list volume` output is captured to the log first; if disk
numbering ever differs, adjust the `select disk` line before rebuilding.

## Run

`fixture/run-vm.sh` requires `VM_DIR` (scratch dir holding `disk.qcow2` /
`install.qcow2` / `unattend.iso` / `OVMF_CODE_4M.fd` / `OVMF_VARS.fd`) and
`QEMU` (env override or PATH lookup). Both are admission-checked by
`platforms/windows-11/placement/guard.ps1`: the volume must be fixed
internal storage with enough free space (45 GiB placement + 20 GiB
ADR-0035 reserve), and ineligible targets are refused before QEMU starts
(pc-setup#542 / ADR-0039). There is no default scratch location.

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
host, `fixture/run-tests.sh` does the whole sequence (scp +
`-FixtureMode` run + evidence capture); equivalent manual steps:

```
scp -i fixture/id_fixture_agent -P 2223 ../../probes/boundary-tests.ps1 agent@127.0.0.1:C:/fixture/
ssh -i fixture/id_fixture_agent -p 2223 agent@127.0.0.1 `
  powershell -NoProfile -File C:\fixture\boundary-tests.ps1 -FixtureMode `
    -ExpectedUser agent -InteractiveUser fixture -FixtureDir C:\fixture
```

T3 fires an InteractiveToken task as `agent`; T8 probes the session-1
markers. Both must come back denied for BOUNDARY to count them — a PASS
here is fixture evidence only and must be bound to the production host's
read-only facts (identity SID, LSA policy, sshd session-0) before it can
inform the production verdict. It does not certify production by itself.

## Production equivalence binding

Fixture PASS only informs production if the fixture posture provably
matches the production `svc-agent` posture on every boundary-relevant
axis. Collect these read-only facts on BOTH sides and record the mapping
in the certification evidence:

| Axis | Fixture (`agent`) | Production (`svc-agent`) | Check |
|---|---|---|---|
| Account type | standard user (Users) | standard user | `Get-LocalUser` / `whoami /groups` |
| Admin group membership | none | none | `whoami /groups` — no Administrators |
| Token elevation | non-elevated | non-elevated | `whoami /groups` integrity level Medium |
| Session | sshd logon → session 0 | sshd logon → session 0 | probe `SessionId` |
| LSA deny rights | `SeDeny{,Remote}InteractiveLogonRight` contains agent SID | same for svc-agent SID | `secedit /export USER_RIGHTS` |
| Allow rights | no interactive/remote allow | same | same export |
| Privileged groups | none | none | group membership diff |
| sshd auth | pubkey, authorized_keys | pubkey, authorized_keys | `sshd_config` + key path |
| Filesystem access | `C:\fixture` RW + profile | ExecDir staging + dotfiles RX grant + workspace paths | ACL comparison |

Known ACCEPTED differences (record, do not treat as failures):
- Different SIDs/SAM names (agent vs svc-agent) — compare by role, not value.
- Fixture has a real interactive `fixture` admin session; production
  interactive user is `basic`. Both serve as the "victim" session-1.
- Fixture runs Windows 11 client on QEMU/TCG; production is the same OS
  build on physical hardware — CPU/firmware differences do not affect the
  session/token/LSA primitives under test.
- Fixture lacks domain/AzureAD join, EDR, and production task inventory —
  none of the T3/T8 probes depend on those.
- sshd_config differs (fixture = stock OpenSSH defaults; production has
  operator hardening). sshd is only the session-0 token delivery
  mechanism; the probes exercise OS session/token primitives, not sshd
  policy.
- The RUNNING fixture's `agent` is a member of `Remote Desktop Users`
  (the original `setup.ps1` added it; removed in the committed version
  for future builds). This does not weaken the T3/T8 evidence: agent
  still holds `SeDeny{,Remote}InteractiveLogonRight`, is non-admin,
  non-elevated, and session-0 — the axes the escape probes exercise.
  RDP group membership alone cannot mint an interactive or cross-session
  token while the LSA deny rights stand, which is itself part of the
  certified posture.

Timing under TCG: POST ~1 min, boot to setup ~15 min. The windowsPE
compatibility/appraiser scan is the long pole — in the 2026-12 build it
ran 5+ hours of continuous install-media reads with zero target-disk
writes (verified via monitor `pmemsave` string diffs: compat/appraiser
state accumulates, Panther logs appear, no reboot loop). The template now
sets `<DynamicUpdate><Enable>false</Enable>` + `<Diagnostics><OptIn>
false</OptIn>` to skip it on future builds; expect a much shorter PE
phase for rebuilds. hd0 writes mark the apply phase; specialize runs
`setup.ps1`, oobeSystem autologs-on `fixture`.

Accelerator findings (2026-12-14): WHPX does not work on this host.
`-cpu host` triple-faults inside OVMF `PlatformPei` (firmware PEI phase,
not Windows); `-cpu Haswell` gets through BDS but crashes in
`MemDetect.c` MTRR handling — reproduced with both the debug OVMF
(`ASSERT (MtrrSettings.MtrrDefType & 0x400) == 0`) and the release
`edk2-x86_64-code.fd` (triple fault). TCG remains the working
accelerator; do not retry WHPX without a different OVMF build.

## Regression reuse

Once T3/T8 produce a clean run, freeze the installed disk as a golden
image so future boundary regressions skip the multi-hour install:

```bash
# with the VM powered off, VM_DIR = the eligible scratch dir:
qemu-img snapshot -c golden "$VM_DIR/disk.qcow2"
# or keep a full clone instead of a qcow2 internal snapshot:
qemu-img convert -O qcow2 "$VM_DIR/disk.qcow2" "$VM_DIR/disk-golden.qcow2"
```

`run-vm.sh` takes `VM_DIR`/`QEMU` env overrides, so a golden clone only
needs its own directory containing `disk.qcow2` (rename the clone),
`install.qcow2`, `unattend.iso`, `OVMF_VARS.fd`, and the OVMF code fd
under `ovmf/data/usr/share/OVMF/`. Re-run `fixture/run-tests.sh`
against the booted golden VM for a ~minutes-long regression instead of
a full reinstall.

## Operational notes (2026-12-13 build)

- Long TCG installs compete with host use; lowering QEMU priority keeps
  the host responsive without interrupting the guest:
  `(Get-Process -Id <qemu-pid>).PriorityClass = 'BelowNormal'`

- The guest has no usable display (`-display none`); the VGA surface still
  shows the OVMF boot screen. Progress is observed via QEMU monitor
  `info blockstats` (hd0 = install target, hd1 = install media, cd1 =
  unattend.iso) and `info registers` (RIP movement = guest alive).
- `setup.ps1` ships as `fixture-setup.ps1` at the media root (copy of
  the committed `setup.ps1`); the specialize `RunSynchronousCommand`
  scans drive letters for it because `Path` is capped at 259 chars —
  an inlined `-EncodedCommand` (~23 KB) makes Setup reject the answer
  file for the whole specialize pass. Editing `setup.ps1` therefore
  requires re-copying it onto the media (and rebuilding the ISO for the
  unattend-cd path).
- Hot-swap the answer ISO on a running VM via the monitor:
  `change cd1 <path-to>/unattend2.iso` (cd1 = `/machine/peripheral-anon/
  device[2]`). Safe while Windows Setup is still in the windowsPE phase —
  the file is only read again at specialize/oobeSystem, ~30+ min later.
- CORRECTION (2026-12-14): `unattend3.iso` does NOT contain the
  Startup-folder marker launch — re-decoding its embedded
  EncodedCommand shows the older `Register-ScheduledTask -User fixture`
  variant. That registration runs at specialize, before the `fixture`
  account exists (oobeSystem creates it), so it fails non-fatally and
  `C:\fixture\marker.ps1` is written but never launched in session 1.
  T8 then reports marker-absent NOT_RUN by design. The committed
  `setup.ps1` (Startup-folder VBS launcher) is correct for future
  builds; for a running VM built from stale media the contingency is an
  operator-local `watch-marker-fix.sh`-style waiter that registers/starts
  an InteractiveToken `FixtureT8MarkerLive` task as
  `fixture` over password auth — equivalent session-1 execution without
  rebuilding the ISO. (`fixture-marker-livefix.sh` is the manual
  one-shot version of the same fix.)
- The corrected ISO (`unattend2.iso`, built 2026-12-14) embeds the
  LoadUserProfile fix, so `agent`'s profile is materialized properly and
  pubkey ssh auth should work without the password fallback below.
- Fallback access if `agent` pubkey auth fails: sshd password auth is
  enabled and the oobeSystem pass sets `agent` = `Agent#Fixture1!`,
  `fixture` (admin) = `Fixture#Passw0rd!` — both session-0 via sshd
  (hostfwd `127.0.0.1:2223`). Remediate the profile from a `fixture`
  session-0 shell (LogonUser+LoadUserProfile, same pattern as
  `provision-identity.ps1`), or simply verify whether the manually created
  `C:\Users\agent\.ssh\authorized_keys` survived profile creation.
- Windows Setup slowness: hd1 media reads continue for a long time while
  hd0 stays empty — the compatibility/appraiser scan reads the whole
  install image before any target-disk write. Do not assume a hang from
  hd0=0 alone; check `info registers` RIP variance and read-rate delta.
