#!/usr/bin/env python3
# Vesper: a Calamares job that stops the install if Vesper's EFI partition (ESP) already
# has a Debian boot loader (EFI/debian/grub.cfg). Debian's signed GRUB, which Vesper
# uses too, always reads that file on its own ESP, so the computer would start Debian's
# menu and never reach Vesper's.
#
# It runs right after "mount" and before anything is copied (0400-installer.hook.chroot
# checks the order). It's a backstop: the "Install Vesper" launcher (vesper-install)
# already warns before the installer opens. By the time this job runs the partition step
# has changed the disks, so the message says to restart the live system before retrying.
#
# On UEFI it also checks that the ESP mounted under the target is the partition the
# installer chose (one partitions row with the ESP mount point, one mount there, same
# device). It skips only BIOS installs.
import os
import stat
import subprocess

import libcalamares

STEPS = (
    "To install Vesper beside another system:\n"
    "1. Restart the computer from the Vesper live system. The installer may already have "
    "changed the disks, so check the partitions before trying again.\n"
    "2. In the installer, choose \"Manual partitioning\".\n"
    "3. Create a 512 MiB FAT32 partition, set its mount point to /boot/efi and give it "
    "the \"boot\" flag.\n"
    "4. Leave the existing EFI partition as it is: no mount point, not formatted."
)
TITLE = "Vesper can't use this EFI partition"


def pretty_name():
    return "Checking the EFI partition"


def fail(problem):
    libcalamares.utils.warning("vesper-espcheck: " + problem)
    return (TITLE, problem + "\n\n" + STEPS)


def child_ci(directory, name):
    """The entry of directory named name, ignoring case (FAT ignores case), or None.
    A directory that can't be read raises OSError: unchecked is not the same as clean."""
    try:
        entries = os.listdir(directory)
    except (FileNotFoundError, NotADirectoryError):
        return None
    for entry in entries:
        if entry.lower() == name.lower():
            return os.path.join(directory, entry)
    return None


def has_debian_grub(esp):
    path = esp
    for part in ("EFI", "debian", "grub.cfg"):
        path = child_ci(path, part)
        if path is None:
            return False
    # The name is listed, so the file is there. Only "not found" means no; any other
    # error (an I/O error on a failing disk) goes up and stops the install.
    try:
        return not stat.S_ISDIR(os.stat(path).st_mode)
    except FileNotFoundError:
        return False


def same_device(a, b):
    if os.path.realpath(a) == os.path.realpath(b):
        return True
    try:
        sa, sb = os.stat(a), os.stat(b)
    except OSError:
        return False
    return sa.st_rdev != 0 and sa.st_rdev == sb.st_rdev


def norm(mount_point):
    return os.path.normpath(mount_point) if mount_point else ""


def run():
    gs = libcalamares.globalstorage
    firmware = gs.value("firmwareType")
    if firmware == "bios":
        libcalamares.utils.debug("vesper-espcheck: BIOS install, nothing to check")
        return None
    if firmware != "efi":
        return fail("Unknown firmware type: {!r}.".format(firmware))

    esp_mount = gs.value("efiSystemPartition")
    root = gs.value("rootMountPoint")
    if not esp_mount or not root:
        return fail("The installer didn't say where the EFI partition is mounted.")

    rows = [p for p in (gs.value("partitions") or [])
            if norm(p.get("mountPoint")) == norm(esp_mount)]
    if not rows:
        return fail("No partition has the mount point {}.".format(esp_mount))
    if len(rows) > 1:
        return fail("More than one partition has the mount point {}: {}.".format(
            esp_mount, ", ".join(str(p.get("device")) for p in rows)))
    device = rows[0].get("device")
    if not device:
        return fail("The partition for {} has no device.".format(esp_mount))

    target = os.path.join(root, esp_mount.lstrip("/"))
    try:
        result = subprocess.run(["findmnt", "-rno", "SOURCE", "--mountpoint", target],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                universal_newlines=True, timeout=30)
        sources = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    except (OSError, subprocess.SubprocessError) as error:
        return fail("Couldn't check the mount at {}: {}.".format(target, error))
    if result.returncode != 0 or not sources:
        return fail("The EFI partition {} isn't mounted at {}.".format(device, target))
    if len(sources) > 1:
        return fail("More than one file system is mounted at {}: {}.".format(
            target, ", ".join(sources)))
    if not same_device(sources[0], device):
        return fail("{} is mounted at {}, not the EFI partition {}.".format(
            sources[0], target, device))

    try:
        debian = has_debian_grub(target)
    except OSError as error:
        return fail("Couldn't read the EFI partition {} at {}: {}.".format(device, target, error))
    if debian:
        return fail(
            "The EFI partition {} has a Debian boot loader (EFI/debian/grub.cfg). If Vesper "
            "shares it, the computer starts Debian's boot menu instead of Vesper's, and "
            "Vesper won't start.".format(device))

    libcalamares.utils.debug("vesper-espcheck: {} at {} is fine".format(device, target))
    return None
