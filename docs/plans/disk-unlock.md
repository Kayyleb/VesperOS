# Unlocking an encrypted disk

Status: built, 2026-12-24; the plan was revised after Codex's review.

## The problem

An encrypted Vesper asks for the passphrase in GRUB, because the kernel is inside the
encrypted disk. In the install test (`tests/boot/install-test.sh`, KVM) GRUB then needs about
30 s to open it, showing nothing meanwhile. GRUB also gives one try, and likely reads the
keyboard as US English, so a passphrase with other characters may never be accepted.

Goal: the passphrase is asked once, by Linux, in the keyboard layout chosen in the installer,
with more than one try, and the disk opens within about 3 s of a right answer.

## The change

"Erase disk", "Replace a partition" and "Install alongside" get a small unencrypted `/boot`.
Calamares 3.3.14 has what this needs: with an unencrypted `/boot` and an encrypted `/` it makes
no key file (`luksbootkeyfile`), leaves `GRUB_ENABLE_CRYPTODISK` out (`grubcfg`), installs
the hook without a key (`initramfscfg`) and writes `none` for `/` in `crypttab` (`fstab`).

1. **`/etc/calamares/modules/partition.conf`** (new; until now Calamares ran on its built-in
   defaults, because Debian ships no such file):
   - `partitionLayout`: `/boot`, ext4, 2 GiB (at least 1 GiB), `noEncrypt: true`; then `/`,
     the rest. A kernel with its initrd takes about 125 MB today, and NVIDIA's driver adds to
     that; an update needs room for one more than are kept, and for a second copy of an initrd.
   - `luksGeneration: luks2`. Linux opens it, so the stronger Argon2id is possible. GRUB
     can't open that, hence step 3.
   - `userSwapChoices: [file]`: 512 MiB on `/`, behind zram. A swap partition is a second
     encrypted disk, and without the key file a second question.
   - `showNotEncryptedBootMessage: false`: it warns against exactly this layout.
2. **`crypttab`:** `fstab.conf` loses `keyscript=/bin/cat`, which only read the key file. A step
   right after `fstab` gives the line of `/` the options `luks,discard,tries=0`: Calamares leaves
   them empty in this layout, and an SSD would no longer be told about freed space. `tries=0`
   (added with the startup screen) asks again after every wrong passphrase. With Debian's three
   tries it asks eight or nine times and then leaves the person at a rescue shell.
3. **The checks around partitioning** (`vesper-espcheck`), on UEFI and BIOS:
   - before a disk is changed: an encrypted `/` needs an unencrypted `/boot`. `/`, and `/boot`
     if there is one, must be new or formatted: an earlier Vesper left there may still hold
     the key that opens the disk. "Replace" and "alongside" are refused on an MBR disk, which
     has room for four primary partitions and now needs two for Vesper; Calamares would find out
     after it has begun. Manual partitioning can use logical ones. Without UEFI, GRUB on a GPT
     disk needs a small partition with the `bios-grub` flag. Calamares only mentions it and forces
     GRUB in, into files whose place on the disk it remembers: when they move, the computer no
     longer starts. So such a plan is refused, with the way to make the partition. So is the flag
     on a partition that is in use: GRUB goes by the flag alone and would write over it;
   - after mounting: `/` and `/boot` are really mounted, from the planned partitions.
     Calamares only logs a failed mount and goes on.
4. **After the initrd is made**, a last check on an encrypted install: every initrd has the
   mapping of `/` and what opens it, and there is no key file on the disk or in an initrd.
   A failure stops the install, with the disk already written but nothing pretending to work.
5. **Hibernation is turned off** (`sleep.conf.d`): nothing would find the saved memory at the
   next start, and it would be lost.

## Tests

- `make test`: settings and order of the steps, both checks, the `crypttab` step, the last check.
- The install test: the plan is ESP, `/boot` ext4 not encrypted, `/` LUKS2, no swap partition.
  GRUB asks nothing. Two wrong passphrases, then the right one, in one start; time from
  Enter to the opened disk. Installed: `/` encrypted with Argon2id and one key slot, `/boot`
  mounted, with room for two more kernels, the swap file on `/`, `discard` on.
- By hand before a release: a German keyboard with a passphrase that differs from US. Done once
  on 2026-12-24 with Debian 13 on arm64 and these steps: two wrong passphrases, then `zyzzy-horse`
  on German keys, open in about 3 s.
- The initrd has the drivers of the usual keyboards (built-in, USB, I2C). The hook
  `vesper-keyboard` adds those of newer Surface laptops and some MacBooks, untried on such
  computers, and QEMU's virtio one.

## What it costs

- **The kernel and initrd are readable, and can be changed by someone with the computer in
  their hands**, for example to catch the next passphrase. Secure Boot checks the kernel, not
  the initrd. Ubuntu and Fedora have the same limit. [dual-boot.md](dual-boot.md) counted this
  against systemd-boot, when GRUB still kept the initrd inside the encrypted disk; half a
  minute, one try and a US keyboard at every start weigh more.
- What is encrypted is `/`, with the swap file on it. Someone who keeps an old, unencrypted `/home`
  or picks other partitions by hand gets what they picked, as before.
- **No hibernation.** Debian's kernel refuses it under Secure Boot anyway.
- 2 GiB of disk, for unencrypted installs too, and less swap on the disk than the up to 8 GiB before.

## The startup screen (2026-12-29, #153)

The question was a line of text in the kernel's font. Now `vesper-startup-screen`, a theme for
Plymouth, shows the logo and a field on a dark background until the login screen comes.

- **What it says:** "Enter the passphrase to unlock the disk" in place of the disk's long
  number, a dot for each letter, and after a wrong one "That didn't unlock the disk. Check Caps
  Lock and try again." It can't say that Caps Lock is on: Debian's keyboard maps for the console
  hide it from Plymouth. The words are English: the startup files hold no translations.
- **Several screens** all show it, each in its middle, also one that is found later.
- **While the computer works** the logo's star grows brighter and darker. No progress bar: it
  would be a guess.
- **Keyboard layout:** as before. Debian's scripts ask; Plymouth only shows it.
- **Any number of tries** (`tries=0` in `crypttab`, step 2 above).
- **When it can't be shown** (no graphics, or a serial console), Plymouth asks as text, with a
  star for each letter. So a recording of a serial console holds the passphrase's length; until
  now it held nothing.
- **Escape** shows the messages behind it.
- **Calamares** adds `splash` to the start options by itself when Plymouth is installed.
- **A theme of its own kind ("script"),** because Debian's hook for the startup files puts Debian's logo
  into the ready-made kind.
- **The install test** reads the screen (`frame_color.py --question`). It counts the dots, so a lost key is
  noticed before Enter.

## Not in this change

A nicer name than `luks-<uuid>` in the question, opening with the TPM.
