# Unlocking an encrypted disk

Status: plan, 2026-12-24. Nothing here is built yet.

## The problem

An encrypted Vesper asks for the passphrase in GRUB, because the kernel is inside the
encrypted disk. In the install test (`tests/boot/install-test.sh`, KVM) GRUB then needs about
30 s to open it, showing nothing meanwhile. GRUB also gives one try, and likely reads the
keyboard as US English, so a passphrase with other characters may never be accepted.

Goal: the passphrase is asked once, by Linux, in the keyboard layout chosen in the installer,
with three tries, and the disk opens within about 3 s of a right answer.

## The change

"Erase disk", "Replace a partition" and "Install alongside" get a small unencrypted `/boot`.
Calamares 3.3.14 has what this needs: with an unencrypted `/boot` and an encrypted `/` it makes
no key file (`luksbootkeyfile`), leaves `GRUB_ENABLE_CRYPTODISK` out (`grubcfg`), installs
the hook without a key (`initramfscfg`) and writes `none` for `/` in `crypttab` (`fstab`).

1. **`/etc/calamares/modules/partition.conf`** (new; today Calamares runs on its built-in
   defaults, because Debian ships no such file):
   - `partitionLayout`: `/boot`, ext4, 2 GiB (at least 1 GiB), `noEncrypt: true`; then `/`,
     the rest. A kernel with its initrd takes about 125 MB today, and NVIDIA's driver adds to
     that; an update needs room for one more than are kept.
   - `luksGeneration: luks2`. Linux opens it, so the stronger Argon2id is possible; GRUB
     can't. Hence step 3.
   - `userSwapChoices: [file]`. A swap partition is a second encrypted disk, and without the
     key file a second question (and Calamares would write it a `crypttab` line that can't
     work: `none` with `keyscript=/bin/cat`).
   - `showNotEncryptedBootMessage: false`: it warns against exactly this layout.
   - `efi`: today's values, written out.
2. **A step after `fstab`** (`shellprocess@vesper_disk`, a script in `/usr/lib/vesper`):
   - gives the `crypttab` line of `/` the options `luks,discard`. Calamares leaves them empty
     in this layout, so an SSD would no longer be told about freed space, as it is now;
   - grows the swap file from Calamares' fixed 512 MiB to the smallest of the memory, 8 GiB
     and 10% of the disk, close to today's swap partition. zram stays first in line.
   - Any failure stops the install.
3. **Manual partitioning:** the check that runs before a disk is changed
   (`vesper-espcheck@plan`) also refuses an encrypted `/` without an unencrypted `/boot`,
   on UEFI and BIOS, and says what to do. GRUB can't open LUKS2 with Argon2id, so such a
   system would never start. An encrypted partition besides `/` (a `/home`, a swap) gets the same
   broken `crypttab` line as above, so it is refused too, for now.
4. **Tests:** `installer_test.sh` for the settings and order of steps, a test of the new script,
   more cases for the plan check, and the install test:
   - the plan is ESP, `/boot` ext4 not encrypted, `/` LUKS2, no swap partition;
   - GRUB asks nothing. A wrong passphrase first, then the right one; time from Enter to
     the next step;
   - installed: `/` and swap encrypted, `/boot` separate, LUKS2 with Argon2id, no
     `crypto_keyfile.bin` on the disk or in an initrd, `discard` active, at least 500 MB
     free in `/boot`;
   - later, by hand: a German keyboard with a passphrase that differs from US.

## What it costs

- **The kernel and initrd are readable, and can be changed by someone with the computer in
  their hands.** Secure Boot checks the kernel, not the initrd. Today GRUB itself is already on
  an unencrypted partition. Files, settings and swap stay encrypted. Ubuntu and Fedora do the
  same. The initrd must hold no secrets.
- **No hibernation** in new installs: it would need the swap file's place on the disk. Debian's
  kernel refuses it under Secure Boot anyway, and with today's swap partition it is untested.
- 2 GiB of disk, for unencrypted installs too.
- On an old MBR disk, "Replace" and "alongside" need two free primary partitions instead of one.

## Not in this change

Encryption on by default (the owner's decision, after this works), a graphical passphrase
screen, a nicer name than `luks-<uuid>` in the question, opening with the TPM.

## To check while building

- `KEYMAP=y` comes with `cryptsetup-initramfs`: does the initrd get the installer's layout?
- That `grub.cfg` names nothing on the encrypted disk (fonts, background).
