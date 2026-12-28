# Plan: dual-boot beside Debian

Status: option A chosen by the owner (2026-12-07), prototyped in a VM the same day. Installer
design v2 below, revised after Codex's critique. Implemented and VM-tested 2026-12-10
(results under "VM results").
Fixes the known limitation in M1 item 14.

## Problem

Debian's signed GRUB only looks for `/EFI/debian/grub.cfg`, which is compiled into the
binary.
- On a disk whose ESP already has Debian's `EFI/debian/grub.cfg` (Debian, or a derivative
  that uses Debian's signed GRUB), Vesper's GRUB reads Debian's config.
- Vesper's menu is never reached.

This can't be configured away while we use Debian's signed GRUB, and we can't sign our own
GRUB.

## Two options

**A. Keep signed GRUB; give Vesper its own ESP when another distro's GRUB is there**
(recommended).
- Debian's signed GRUB reads `EFI/vesper/grub.cfg` when *its* ESP has no `EFI/debian`.
  This was tested in the VM in M1.
- So when the chosen ESP already has `EFI/debian/grub.cfg`, the installer
  makes a second, Vesper-only ESP (512 MiB) and installs GRUB there.
- The encrypted layout stays as tested: kernel and initramfs inside the encrypted disk,
  one passphrase prompt (in GRUB). *Changed 2026-12-24: they are on an unencrypted `/boot`
  and Linux asks, see [disk-unlock.md](disk-unlock.md).*
- Each OS keeps its own ESP. Switching OS is done from the firmware's boot menu (F12 and
  similar), or from Debian's GRUB if the user enables os-prober there.
- Two ESPs on one disk are allowed by UEFI. Some tools dislike it, notably Windows'
  installer, which only matters if Windows is installed later.
- Proven in a VM (below).

Only `EFI/debian/grub.cfg` collides. Ubuntu and Mint sign their own GRUB with the prefix
`/EFI/ubuntu`, so Vesper can share their ESP as it is. The collision is with Debian itself
and with derivatives that use Debian's signed GRUB.

### Option A prototype (2026-12-07, QEMU, OVMF with Microsoft keys, Secure Boot on)

Setup:
1. An encrypted erase-disk install from CI build `8f13781`.
2. Its swap partition replaced by a second ESP (`vda3`), holding Debian's signed shim and
   GRUB in `EFI/debian` with a decoy `grub.cfg` menu.
3. A firmware entry "debian" for that ESP, first in BootOrder.

Results:
- The "debian" entry showed the decoy menu: the second ESP works as Debian's would.
- Choosing "vesper" in the firmware's Boot Manager reached Vesper's GRUB passphrase prompt
  and the Vesper desktop, and never showed the decoy. `mokutil`: Secure Boot enabled. No
  failed units. `loglevel=3` appeared once on the command line.

### Installer design (option A), v2

Calamares can't create a second ESP in its automatic modes: "Install alongside" and "Replace
a partition" reuse an existing ESP, and offer a chooser when there are several. Calamares
publishes the partition layout to jobs only at the end of the partition step, after the
disk has changed. Its log has the same layout before that, from the Summary page (step 2).

1. **Warn before the installer opens.**
   - The "Install Vesper" icon runs a small `vesper-install` wrapper. It finds every ESP
     (`lsblk` partition type), mounts each read-only in a temp dir and looks for
     `EFI/debian/grub.cfg`.
   - If it finds one, a dialog (`kdialog`) names the disk and partition, explains the
     problem and gives the manual steps:
     1. choose Manual partitioning;
     2. create a 512 MiB FAT32 partition, mount point `/boot/efi`, boot flag;
     3. leave the existing EFI partition unmounted and unformatted.
   - Buttons: Continue to the installer, or Cancel.
   - It changes nothing on disk, and works with AI and network off.
   - Wording: "An EFI partition with a Debian boot loader". The dialog doesn't claim which
     system owns it.
2. **Refuse a bad choice before the disk changes: `vesper-espcheck@plan`** (2026-12-23, from
   Codex's review; before that only the backstop below refused, after "Install alongside"
   had already shrunk a partition).
   - The same Python job as the backstop, first in the exec sequence, before `partition`.
   - Calamares 3.3.14 gives a job there only the kind of install (`partitionChoices`). The
     layout is in its log: the Summary page calls `FillGlobalStorageJob`'s description,
     which logs every partition's device (empty if new), mount point and "claimed" (will be
     formatted), at every debug level. The job reads the last such list of this run.
   - It mounts the chosen ESP read-only and refuses it if it holds `EFI/debian/grub.cfg`,
     can't be read, or can't be unmounted again. It also refuses no ESP, two ESPs, and a list
     it can't find. A new ESP and one that will be formatted pass.
   - "Erase disk" goes on without a list, but a list is checked: Calamares only takes back
     the choices on the disk being erased, so a mount point given in Manual mode on another
     disk is still in the plan.
   - A Windows that is only asleep (Fast Startup: its normal "Shut down" hibernates) is refused
     too, if it stays and its disk changes (2026-12-29, #277). KPMcore shrinks NTFS with
     `ntfsresize --force`, which doesn't look for it; `ntfs-3g.probe --readwrite` does. A
     partition that is made smaller must also be without faults. Which disks and partitions
     change is in the log too: Calamares lists all jobs before it starts the first.
     `vesper-install` warns before the installer opens. BitLocker hides it from all of this.
   - The message says that nothing on the disks was changed, and gives the manual steps.
   - The hook fails the build if Calamares' partition module no longer has the log's texts.
   - Checked with trixie's Calamares 3.3.14 on a scratch disk in a VM (arm64, partition and
     mount steps only): "Install alongside" and manual reuse of Debian's ESP are refused
     with the partition table and ESP byte-identical; a second, clean ESP, a new ESP and
     "Erase disk" go through both checks.

   **Backstop, `vesper-espcheck`.**
   - In the exact order `vesper-espcheck@plan → partition → mount → vesper-espcheck →
     unpackfs`. The hook asserts that order, and that each appears exactly once.
   - It finds the `partitions[]` row whose `mountPoint` is `/boot/efi`, and checks with
     `findmnt` that this device is the one mounted under `rootMountPoint/boot/efi`.
   - It fails if:
     - the mount is missing, ambiguous or a different device;
     - the ESP holds `EFI/debian/grub.cfg`.
   - It skips only confirmed BIOS installs.
   - Its message says the disk may already have been changed, to reboot the live system
     before retrying (Calamares' emergency unmount doesn't close LUKS mappings), and the
     manual steps.
3. **Don't overwrite another system's fallback loader.** This applies to every UEFI install,
   and fixes a gap in today's installer.
   - Today `installEFIFallback` (Debian's Calamares config) and our `vesper_efi_fallback`
     step write `EFI/BOOT/BOOTX64.EFI` even on a shared ESP. On a Windows disk that
     replaces the copy Windows uses after an NVRAM reset.
   - Rule: set `installEFIFallback: false`, and `force_efi_extra_removable` false, so
     neither Calamares nor a GRUB or shim update writes `EFI/BOOT`.
     `/usr/lib/vesper/efi-fallback` does, only when the whole folder is Vesper's: empty or
     missing, or every file in it has the checksum Vesper recorded for it in
     `EFI/vesper/fallback.sha256` on the same ESP.
   - The same signed shim in `BOOTX64.EFI` proves nothing: another system has the same shim
     with its own GRUB beside it. A missing `BOOTX64.EFI` beside other files doesn't either.
     (Until 2026-12-23 both counted as Vesper's; found by Codex's review.)
   - After each apt run a hook refreshes a set that is still Vesper's. If another system has
     taken it (Windows installed later), the record goes and Vesper never writes there again.
     The hook is in the package `vesper-startup`; without it the set stays as it is.
   - Two Vespers on one ESP share `EFI/vesper` and the record. A refresh acts only while
     `EFI/vesper` holds that system's own shim and GRUB, so the older one doesn't put its
     files back.
   - The entry that shim's fallback program makes again has its name from
     `EFI/vesper/BOOTX64.CSV`, which is "debian" in Debian's shim. The same script writes
     "vesper" there, at install and after each apt run, also beside another system (#155).
   - A fallback that can't be written, on a full ESP say, is left out and logged. Vesper's
     own entry is in place by then, so the install goes on.
   - Reinstalling Vesper on the same ESP finds the record and updates the set. A Vesper
     installed before 2026-12-23 keeps its old way: GRUB updates go on writing its fallback.
     If a newer Vesper is installed on that ESP, there is no record, so the old set stays and
     isn't updated any more; its `fbx64.efi` still starts the new `EFI/vesper`.
   - On firmware that only starts `EFI/BOOT`, a Vesper that left another system's set alone
     can't be started. That is the price of not breaking the other system; the log says so.
   - The step's errors stop the install instead of being ignored.
4. **The manual path.** Calamares lets the user create the ESP and continue.
   - `grub-install --efi-directory=/boot/efi` targets the mounted partition.
   - `fstab` mounts only Vesper's ESP.
5. **Docs.** The dual-boot steps go in the README's install section, with a screenshot of
   the manual partition page.
6. **Later (optional):** a Debian entry in Vesper's GRUB menu.
   - A chainload of `/EFI/debian/shimx64.efi`, found by filesystem UUID.
   - Needs its own Secure Boot test through to Debian's kernel, including current
     SBAT/dbx revocations.
   - Picking Debian from Vesper's menu still needs Vesper's passphrase first, because
     GRUB is behind it.

Tests (Codex):
- `vesper-install`, with fake `lsblk` and `mount` on the PATH and fixture ESP trees:
  - warns on `EFI/debian/grub.cfg`;
  - stays silent for `EFI/ubuntu`, `EFI/Microsoft`, no ESP, and an unreadable ESP (it
    warns that it couldn't check);
  - always unmounts and removes its temp dir.
- `vesper-espcheck`, with a fake target root and a `findmnt` stub:
  - fails on `EFI/debian/grub.cfg`, on a missing or mismatched mount, and on two
    `/boot/efi` rows;
  - passes on an empty ESP, `EFI/ubuntu` and `EFI/Microsoft`;
  - skips BIOS installs.
- Fallback rule:
  - writes when `EFI/BOOT` is absent, empty or matches Vesper's record;
  - leaves any other set byte-for-byte unchanged, at install and after a GRUB update.
- Hook: the exact sequence order, and `installEFIFallback: false`.

VM (Claude), in the order users will meet it:
1. Install real Debian 13 first, encrypted, with Secure Boot.
2. Run Vesper's installer: the warning appears.
3. Manual partitioning with a new ESP:
   - both systems boot;
   - Vesper's `fstab` has the new ESP's UUID;
   - `efibootmgr -v` shows the new ESP's PARTUUID with `\EFI\vesper\shimx64.efi`;
   - Debian's `EFI/BOOT` is untouched.
4. Run Debian's `grub-install` and `apt upgrade` afterwards: Vesper still boots from the
   firmware menu.
5. Clear the NVRAM entries: what each ESP's fallback does (recorded, not pass/fail).
6. Erase disk: unchanged.
7. A Windows-style `EFI/BOOT/BOOTX64.EFI` on a shared ESP stays unchanged after install.

VM results (2026-12-10, QEMU TCG, OVMF with Microsoft keys, Secure Boot on, offline;
Debian 13's official nocloud image as the existing system, disk grown to 40 GB):
1. Debian boots on its own; its ESP (`vda15`) holds `EFI/debian/grub.cfg`. Checksums of its
   nine ESP files recorded.
2. "Install Vesper" shows the warning naming `/dev/vda15`.
3. Backstop: "Replace a partition" on the free space (which reuses `vda15`) stops right
   after mount with Vesper's message. Debian's ESP files are byte-identical afterwards; the
   new empty root partition stays, as the message warns.
4. Manual install, new 512 MiB ESP (`vda2`), encrypted root: passes the backstop, installs.
   Debian's ESP files byte-identical. `fstab` mounts only `vda2`; the `vesper` entry points
   at `vda2`'s PARTUUID with `\EFI\vesper\shimx64.efi`; the fallback is written (fresh
   ESP, debconf `force_efi_extra_removable` true); installer helpers gone.
5. Vesper boots to its passphrase prompt and desktop. Debian boots from its own entry.
6. Debian's `grub-install` and `update-grub`: Debian moves itself first in BootOrder (as
   expected); Vesper still boots from the firmware Boot Manager.
7. Windows-style disk (fresh VM disk: 260 MiB ESP with `EFI/Microsoft/Boot/bootmgfw.efi`
   and a foreign `EFI/Boot/bootx64.efi`, MSR, a basic-data partition, free space):
   "Replace a partition" on the free space shares the ESP. Both foreign files are
   byte-identical after the install, Vesper adds only `EFI/vesper/`, and Vesper boots from
   its own `vesper` entry with Secure Boot on. (No real Windows, so the NTFS shrink of
   "Install alongside" was not exercised; that part is stock Calamares.)
8. Found and fixed: a slow first double-click on "Install Vesper" plus a second one ran
   two launchers that raced for the same mount, and the warning called the clean ESP
   unreadable. The launcher now holds a flock until the installer exits.
Follow-up (from Codex's PR review; fixed 2026-12-23, step 3): the fallback decision was made
once, at install time, and GRUB updates then rewrote `EFI/BOOT` even if Windows had been
installed on the same ESP since. Now the GRUB packages never write there, and Vesper's own
refresh looks first whose the files are.

- Not run: `apt upgrade` on Debian (VM offline), cleared NVRAM, erase disk (unchanged
  code path).
- Note: the nocloud image never registers a firmware entry; it boots through its ESP's
  fallback path. With two ESPs on one disk, the firmware's generic disk entry may start
  either ESP's fallback. A normal Debian install registers a `debian` entry, so this
  only matters after NVRAM loss; the entry was added by hand for steps 5-6.

**B. shim + systemd-boot for all UEFI installs.** One ESP and a menu listing both systems,
but a security step back (below), and more installer work. Details follow for the record.

### Why B is a security step back (Codex)

- With GRUB, the initramfs is inside the encrypted root.
- With systemd-boot (Type 1 entries), the kernel is checked by Secure Boot, but the
  initramfs and the kernel command line sit on the unencrypted ESP and are **not**
  checked. Someone with brief physical access could replace the initramfs with one that
  records the passphrase at the next boot.
- Closing that needs signed unified kernel images (UKI). Debian doesn't ship them signed,
  so users would have to enroll our key in shim (MOK) at first boot. That's too much for
  now.

## Option B details

### Prototype (2026-12-07, QEMU with OVMF and Microsoft Secure Boot keys)

Steps:
1. An encrypted erase-disk install from the CI ISO (`6439aec`), with Secure Boot on.
2. On the installed system: `apt-get install systemd-boot systemd-boot-efi-amd64-signed`,
   removing `grub-efi-amd64-signed`, `grub-efi-amd64` and `grub-efi`.
3. Added a decoy `EFI/debian/grub.cfg`.
4. Rebooted with Secure Boot on.

Results:

- **Works.** The decoy was ignored.
  - The boot chain was firmware → `EFI/vesper/shimx64.efi` → systemd-boot 257 → kernel →
    initramfs passphrase prompt → Vesper login.
  - `bootctl status`: Secure Boot enabled (user); current boot loader systemd-boot.
- **Debian's postinst does the shim work.** The shim step runs only when signed GRUB is not
  installed. It:
  - puts shim, `fbx64` and `mmx64` in `EFI/vesper` (the os-release `ID`), plus
    `BOOTX64.CSV`;
  - puts shim at `EFI/BOOT/BOOTX64.efi`, the removable path;
  - adds a firmware entry, "Vesper", that starts shim with systemd-boot as its argument;
  - copies the kernel and initramfs to the ESP through `kernel-install`;
  - also adds a firmware entry for "Linux Boot Manager". Under Secure Boot that entry
    starts systemd-boot without shim (not tested).
- `apt` refuses to remove `grub-efi-amd64-signed` without `--allow-remove-essential`
  (Protected). Not a problem for us: the installer won't install it on UEFI.

Problems found, all solvable:

1. **The LUKS key file ends up on the unencrypted ESP.**
   - With GRUB, Calamares embeds `/crypto_keyfile.bin` in the initramfs so the disk is
     unlocked only once. That's safe because GRUB keeps the initramfs inside the encrypted
     root.
   - With systemd-boot, the initramfs is on the ESP, so anyone with the disk could read the
     key.
   - Fix: no key file for UEFI installs. In the prototype it took four steps:
     - remove it from both LUKS volumes (`luksRemoveKey`);
     - remove Calamares' `encrypt_hook`;
     - set `none` in `crypttab`;
     - rebuild.
   - Afterwards `lsinitramfs` found no key.
   - In the installer: drop `luksbootkeyfile` from the sequence and make sure `initramfscfg`
     writes `encrypt_hook_nokey` (it chooses by partition layout; to check).
2. **The passphrase is asked twice** (root, then swap).
   - Fix: `keyscript=decrypt_keyctl` with one key id for both lines in `crypttab`, so one
     passphrase unlocks both.
   - Or use a swap file inside the root volume (Calamares `userSwapChoices: file`).
   - To decide in implementation; the swap file is simpler, the keyctl line keeps
     hibernate.
3. **ESP size.** One kernel plus its initramfs is about 74 MB on the ESP, and `apt` keeps
   two kernels. Calamares made a 300 MiB ESP.
   - Fix: 1 GiB for new ESPs (`partition.conf` `efi.recommendedSize`).
   - Shared ESPs: see "Install alongside".
4. **Kernel command line.** It moves from `/etc/default/grub` to `/etc/kernel/cmdline`:
   - `loglevel=3`, `quiet` and the cryptsetup and resume parameters;
   - our `grub.d/vesper.cfg` becomes BIOS-only.
5. **No menu by default.** `loader.conf` timeout 0. With another OS present, the menu must
   show. Two settings do it:
   - `timeout menu-hidden`, where any key shows the menu;
   - or a 3 s timeout when a second entry exists.
6. **Debian isn't listed in the menu.** systemd-boot auto-detects Windows, but not another
   distro's shim.
   - Fix: write `loader/entries/debian.conf` (`efi /EFI/debian/shimx64.efi`) when
     `EFI/debian/shimx64.efi` exists. Same for `ubuntu`.
   - shim then loads Debian's GRUB, which reads Debian's own config.

### Installer changes (option B)

Don't use Calamares' own systemd-boot mode.
- It runs `bootctl install` after the package postinst, which replaces shim at the
  removable path with bare systemd-boot. That fallback path then fails under Secure Boot.
- Instead, a `shellprocess` step replaces the `bootloader` module on UEFI (BIOS still runs
  `bootloader` with GRUB). The step:
  1. writes `/etc/kernel/cmdline` from the Calamares kernel parameters (the same values the
     `grubcfg` module computes; to check how to read them: globalstorage or
     `/etc/default/grub` after `grubcfg`);
  2. `apt-get install systemd-boot systemd-boot-efi-amd64-signed shim-signed` from the
     offline pool, so the postinst does shim, entries and `kernel-install`;
  3. writes `loader.conf` (timeout) and any Debian/Ubuntu chainload entries;
  4. checks:
     - `EFI/BOOT/BOOTX64.efi` is shim;
     - `EFI/vesper/shimx64.efi` exists;
     - a loader entry exists for every installed kernel;
     - the initramfs on the ESP has no `crypto_keyfile.bin`.
- Offline pool (`installer-efi.list.binary`): replace the GRUB EFI packages with the
  systemd-boot packages.
- The EFI fallback step from M1 (`vesper_efi_fallback`) goes away; the postinst covers it.

### Install alongside an existing Debian (option B)

Calamares reuses the existing ESP. Debian's installer makes a ~500 MB ESP that holds only
GRUB (a few MB), so two Vesper kernels fit.
- If the free space is below 200 MB, the shellprocess step stops with a clear message
  instead of a half-installed system. Better: Calamares checks it before partitioning
  (to research).
- Debian updating its own GRUB later (`grub-install`) puts Debian first in the firmware
  BootOrder. Vesper still boots from the firmware's boot menu, but no longer by default.
  - Document this.
  - Optional: a `vesper-boot-default` helper that restores the order.

### Tests (option B)

Codex (`tests/shell/*.sh`, no VM):
- the shellprocess config parses and is in the sequence before `umount`, and `bootloader`
  is skipped on UEFI;
- `luksbootkeyfile` is absent;
- the `installer-efi.list.binary` contents;
- the chainload-entry writer:
  - entries for Debian and Ubuntu shims, none when absent;
  - idempotent;
  - paths with spaces.

VM (Claude, recorded in the PR):
1. Erase disk, Secure Boot, encrypted, offline: one passphrase prompt, boots.
2. Debian 13 installed first, then Vesper alongside: both boot from systemd-boot's menu
   with Secure Boot.
3. After (2), run Debian's `grub-install` and confirm Vesper is still reachable.
4. A kernel update on Vesper (`apt install` of a newer kernel): the new entry appears, and
   the oldest is removed from the ESP.
5. BIOS install: unchanged GRUB path.

### More from Codex's review, if B is ever chosen

- Debian's `bootloader-config` helper installs `grub-efi` and runs `update-grub` before our
  step. Branch it by firmware so no GRUB stays active on UEFI.
- Write `crypttab` and `/etc/kernel/cmdline` from the target system. `shellprocess` can't
  read the Calamares partition list.
- Skip `luksbootkeyfile` before the `fstab` module writes `crypttab`.
- Check every initramfs on the ESP for keys.
- The postinst also writes shared paths: `EFI/BOOT`, `loader/loader.conf` and
  `EFI/systemd`. A shared ESP needs an inventory first, so another distro's files aren't
  overwritten.
- `install_shim` can skip creating the firmware entry, for example without `efibootmgr`.
  Check entries with `efibootmgr -v` and test with cleared NVRAM.
- Kernel removal (not installation) frees ESP space. Check free bytes before partitioning.
- One passphrase prompt and hibernation are separate tests. `decrypt_keyctl` needs the
  same passphrase and key id on both volumes.

## Not in scope

- Unified kernel images (UKI).
- TPM unlock.
- Measured boot.

These are possible later on this base, but not needed for dual-boot.

## Owner decision

Decided: option A (owner, 2026-12-07). Still open: the optional Debian entry in Vesper's GRUB
menu (item 6), now or later. Recommendation: later.
