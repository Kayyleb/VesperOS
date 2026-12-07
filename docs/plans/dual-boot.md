# Plan: dual-boot beside Debian

Status: option A chosen by the owner (2026-12-07). Next: a VM prototype of the two-ESP layout,
then the installer plan.
Fixes the known limitation in M1 item 14.

## Problem

Debian's signed GRUB only looks for `/EFI/debian/grub.cfg`, which is compiled into the
binary.
- On a disk that has Debian (or Ubuntu or Mint, which also sign GRUB this way), Vesper's
  GRUB reads Debian's config.
- Vesper's menu is never reached.

This can't be configured away while we use Debian's signed GRUB, and we can't sign our own
GRUB.

## Two options

**A. Keep signed GRUB; give Vesper its own ESP when another distro's GRUB is there**
(recommended).
- Debian's signed GRUB reads `EFI/vesper/grub.cfg` when *its* ESP has no `EFI/debian`.
  This was tested in the VM in M1.
- So when the chosen ESP already has `EFI/debian/grub.cfg` (or `ubuntu`…), the installer
  makes a second, Vesper-only ESP (512 MiB) and installs GRUB there.
- The encrypted layout stays as tested: kernel and initramfs inside the encrypted disk,
  one passphrase prompt (in GRUB).
- Each OS keeps its own ESP. Switching OS is done from the firmware's boot menu (F12 and
  similar), or from Debian's GRUB if the user enables os-prober there.
- Two ESPs on one disk are allowed by UEFI. Some tools dislike it, notably Windows'
  installer, which only matters if Windows is installed later.
- Still to prove in a VM: a second ESP on the same disk, a decoy `EFI/debian` on the first
  one, Secure Boot on.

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

Codex (`tests/*.sh`, no VM):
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

1. Option A, a separate Vesper ESP when the chosen ESP already has another distro's GRUB
   (recommended)?
   - Next step: a VM prototype of the two-ESP layout, then an installer plan for detecting
     the collision and creating the second ESP.
2. Or option B, systemd-boot, accepting that the initramfs on the ESP is unchecked?
3. Or document "not supported" for now.
