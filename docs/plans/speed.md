# Boot and login speed

Where the time goes between power-on and a usable Vesper desktop, what has been trimmed,
and what is left. Status: first pass done in CI; nothing measured on real hardware yet.

## How it is measured

CI's boot test (`tests/boot/boot-smoke.sh`) boots the fresh ISO in QEMU under KVM (2
vCPUs, 4 GB, UEFI, virtio-vga, no network). It asks the guest for a timing report two
ways, a fw_cfg entry and an SMBIOS credential (`vesper.boot-profile`);
`vesper-boot-profile.service` runs only then (or with `vesper.boot-profile` on the kernel
command line), so a normal boot runs nothing. Once the Plasma splash closes,
`/usr/lib/vesper/boot-profile` writes `systemd-analyze` (time, blame, critical-chain) for
the system and the user session, unit start times, live-config's log, CPU time per
process and the plot; 100 s later the journal (`journalctl -o short-monotonic`) and what
the initrd holds. QEMU writes it from a third UART to `boot-profile.txt` in the run's
`boot-shots` artifact, next to `boot-timing.txt` (QEMU's start time).

Times below are seconds since the kernel started unless marked "wall" (since QEMU
started; the guest clock comes from QEMU's RTC, so wall times are ±1 s). "Desktop" is
when the splash closed, which Plasma does once plasmashell has drawn the desktop. The
harness's own "desktop reached at 60s" is a screenshot every 30 s, too coarse to use.

Caveat: the CI guest has no GPU, so KWin and every Qt Quick window render with llvmpipe
on 2 shared vCPUs. The session part is CPU-bound in CI in a way it is not on real
hardware. Runners differ run to run; compare a change with runs of the same setup.

## Baseline

Run 50467363739 (commit 79ad7a8, before any change):

| Stage | Time |
|---|---|
| QEMU start to kernel (OVMF, GRUB menu 5 s, loading kernel + 111 MB initrd) | 8.6 s wall |
| Kernel + initramfs (live-boot finds and mounts the squashfs) | 2.7 s |
| Userspace to graphical.target | 8.1 s (10.8 s) |
| SDDM autologin to user manager | 10.7 → 11.1 s |
| KWin running, plasmashell started | 12.8 s, 17.1 s |
| Splash closed (desktop) | 28.5 s, 37.1 s wall |

Top costs:

1. `ldconfig.service`, 5.1 s on the critical path: no `/etc/.updated` in the image, so
   systemd's ConditionNeedsUpdate= units rebuilt the linker cache on every live boot.
2. `live-config.service`, 4.3 s, in parallel with it (sysinit/basic waits for both):
   debconf+hostname ~1 s, user-setup ~0.8 s, locales+tzdata ~1.7 s (locale-gen compiled
   en_US.UTF-8 each boot), the rest ~0.6 s.
3. The session, 11 s from plasmashell start to desktop. Competing for the 2 vCPUs while
   plasmashell loads: DiscoverNotifier (5 s CPU in its first 30 s; how much of it before
   the desktop showed isn't known, and its check with packagekitd, 2 s, comes later),
   ksplashqml (2.7 s CPU, the animated splash under llvmpipe), KWin itself, kdeconnectd,
   xdg-desktop-portal-gtk.
4. GRUB's 5 s menu timeout, about half of the time before the kernel.

Not costs: AppArmor (Debian skips loading profiles on a live system:
`ConditionPathExists=!/run/live/overlay/work`), NetworkManager-wait-online (90 ms, only
pulled in later by PackageKit), apt-daily timers (not triggered at boot), Baloo (0.4 s,
the live home is almost empty).

## Changes

One run each, so treat small differences as noise; the desktop time (llvmpipe on shared
vCPUs) moves by several seconds between identical runs.

| Change | Run | Userspace to graphical.target | live-config | Splash closed |
|---|---|---|---|---|
| Baseline (79ad7a8) | 50467363739 | 8.13 s | 4.34 s | 28.5 s |
| Ship `/etc/.updated` and `/var/.updated` (hook 0990): ldconfig no longer runs | 50470199640 | 7.97 s | 4.28 s | 33.6 s |
| Live session: Discover's update notifier hidden (live only) | 50472799117 | 6.26 s | 3.15 s | 22.5 s |
| en_US.UTF-8 built into the image (hook 0110): locale-gen no longer runs | 50475186806 | 6.66 s | 2.83 s | 29.3 s |
| Initrd without data-centre NICs (initramfs hook vesper-trim) | 50525682426 | 5.73 s | | 26.1 s |

The initrd trim takes it from 201.1 MB (run 50475186806) to 165.2 MB uncompressed and from
111.2 to 104.7 MB compressed (the five NIC families' drivers, their offload drivers and 34 MB of firmware).
In CI the initrd is read from a virtual CD at memory speed, so its effect there is small;
on a USB 2 stick (about 30 MB/s) 6 MB less to read is about 0.2 s. The larger share left is
NVIDIA's firmware (proposal 1).

What these runs prove: `ldconfig.service`, `systemd-sysusers`, the journal catalog update
and `systemd-update-done` no longer run on a live boot, locales are no longer compiled, and
the notifier no longer starts in the live session. What they don't prove is the total saved:

- Removing ldconfig's 5.1 s saved only 0.16 s of the time to graphical.target, because
  live-config, which runs beside it, became the critical path.
- The locale run's live-config is 0.32 s shorter than the run before it. The larger drop,
  4.28 to 3.15 s, came in the notifier run, which doesn't touch live-config; that runner
  was probably just faster (its kernel stage was the shortest too, and that stage, which no
  change here touches, varied from 2.4 to 3.4 s).
- The notifier's effect on the desktop time is lost in that time's noise.

Repeated runs of the same image, or real hardware, are needed to put a number on it.

## Proposals (not done)

1. **Smaller initrd, NVIDIA's part.** The NICs are done (above). Of the 165 MB left, 61.6
   MB is NVIDIA's GSP firmware: nouveau in the initrd needs it for early modesetting on
   newer cards, so leaving it out means keeping nouveau out of the initrd too, and the
   console stays on the firmware framebuffer until the root filesystem is up. Test on
   NVIDIA hardware first; the owner's call.
2. **GRUB's 5 s menu** is half the time before the kernel. Shorter (2 s) or hidden behind
   Esc/Shift; the menu also offers safe graphics, so this is the owner's call.
3. **xdg-desktop-portal-gtk** starts at login (1.8 s in CI). Not a trim: Plasma's own
   `kde-portals.conf` (plasma-workspace-data) sends the Settings portal to `kde;gtk`, and
   plasma-desktop recommends the GTK portal; it gives GTK and Flatpak apps their font,
   cursor and theme settings. Keep it.
4. **Discover's notifier on installed systems** uses 5 s of CPU in its first 30 s in CI. It
   already waits 20 s before its first check (`--check-delay 20`), which can still land
   while the desktop settles; a longer delay moves the check and packagekitd's 2 s, not the
   notifier's own start.
5. **live-config's remaining 2.8 s**: debconf and hostname about 1 s, user-setup about
   0.8 s. Some could be done at build time; each step needs checking against what
   live-config must still do per boot (the live user, the hostname).
6. **kdeconnectd** starts at login and listens for phones; deferring it, or off until
   KDE Connect is first opened, is the owner's call (it's a shipped feature).
7. **The splash** (ksplashqml, 2.7 s CPU in CI) is costly only under llvmpipe; measure on
   real GPUs before changing it. Since #254 it is Vesper's own: a still picture with a bar
   that moves only when a step is done, and one fade of 0.5 s in the light theme. In a virtual
   machine without a graphics card: 1.1 to 1.3 s of CPU in the light theme and 0.5 s in the dark
   one, KDE's took 0.5 s there; the desktop came as soon as before.

## On real hardware

Boot the ISO with `vesper.boot-profile` on the kernel command line (GRUB: `e`, add it to
the `linux` line) and the same report is written to `/run/vesper-boot-profile.txt`
(read it with `sudo` and copy it off before shutting down: `/run` is cleared). It holds
that boot's whole journal, so user, computer and network names: read it before sharing it.
Measure: time to the GRUB menu and from it
to the desktop with a stopwatch from power-on, the report's `systemd-analyze` and splash
times, and the same after install (no live-boot, no live-config, an encrypted disk's
passphrase prompt excluded). Real GPUs change the session part most, so the proposals
above should be ranked again from those numbers.
