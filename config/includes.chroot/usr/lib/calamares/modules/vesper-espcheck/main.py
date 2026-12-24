#!/usr/bin/env python3
# Vesper: a Calamares job that stops the install if the EFI partition (ESP) chosen for
# Vesper already has a Debian boot loader (EFI/debian/grub.cfg). Debian's signed GRUB, which
# Vesper uses too, always reads that file on its own ESP, so the computer would start
# Debian's menu and never reach Vesper's.
#
# It runs twice (0400-installer.hook.chroot checks the order):
#
#   vesper-espcheck@plan   before "partition", so before anything on a disk changes. It
#                          reads what the installer is about to do and refuses a bad choice.
#                          Its config, vesper-espcheck-plan.conf, says "when: plan".
#   vesper-espcheck        right after "mount", before anything is copied: a second look, at
#                          the partition really mounted. By then the disks have changed, so
#                          its message says to restart the live system before trying again.
#
# The "Install Vesper" launcher (vesper-install) warns before the installer opens; these
# catch someone who goes on and picks that partition all the same.
#
# The plan: Calamares 3.3.14 puts the list of partitions in its global storage at the end of
# the partition step, too late. Before that it holds only the kind of install (erase,
# replace, alongside or manual). But the Summary page, which nobody can skip, works out the
# same list and writes it to the installer's log (FillGlobalStorageJob::createPartitionList;
# the log always has these lines, whatever the debug level). So the first job reads the last
# list there: each partition's device (empty for a new one), mount point, and whether it will
# be formatted ("claimed"). The build fails if Calamares no longer has those texts (the
# 0400-installer hook). Without a list, only "Erase disk" goes on, which always makes a new
# ESP. With one it is checked too: a mount point given to another disk's partition in Manual
# mode, before going back and choosing "Erase disk" on this one, is still in the plan.
#
# On UEFI both also check that exactly one partition is the ESP, and the second that it is
# the one mounted under the target. They skip only BIOS installs.
import os
import re
import stat
import subprocess
import tempfile
import time

import libcalamares

OWN_ESP = (
    "{}. In the installer, choose \"Manual partitioning\".\n"
    "{}. Create a 512 MiB FAT32 partition, set its mount point to /boot/efi and give it "
    "the \"boot\" flag.\n"
    "{}. Leave the existing EFI partition as it is: no mount point, not formatted."
)
STEPS = (
    "To install Vesper beside another system:\n"
    "1. Restart the computer from the Vesper live system. The installer may already have "
    "changed the disks, so check the partitions before trying again.\n"
) + OWN_ESP.format(2, 3, 4)
TITLE = "Vesper can't use this EFI partition"

PLAN_TITLE = "Vesper can't be installed this way. Nothing on your disks was changed"
PLAN_STEPS = (
    "Your disks, and the systems on them, are as they were. To install Vesper beside another "
    "system:\n"
    "1. Close this window and open \"Install Vesper\" again.\n"
) + OWN_ESP.format(2, 3, 4)


def pretty_name():
    return "Checking the EFI partition"


def fail(problem):
    libcalamares.utils.warning("vesper-espcheck: " + problem)
    return (TITLE, problem + "\n\n" + STEPS)


def refuse(problem):
    libcalamares.utils.warning("vesper-espcheck@plan: " + problem)
    return (PLAN_TITLE, problem + "\n\n" + PLAN_STEPS)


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


def log_file():
    """The log this Calamares has open, wherever it put it."""
    for fd in os.listdir("/proc/self/fd"):
        try:
            path = os.readlink(os.path.join("/proc/self/fd", fd))
        except OSError:
            continue
        if os.path.basename(path) == "session.log":
            return path
    raise FileNotFoundError("the installer has no session.log open")


def planned_partitions(log):
    """The last partition list in the log of the running installer: a list of dicts with
    device, mountPoint and claimed. None if there is none, or it can't be understood."""
    log = log.rpartition("=== START CALAMARES")[2]
    _, found, text = log.rpartition("Building partition information map")
    if not found:
        return None
    rows = []
    for block in re.split(r"^.*\bmapping for ", text, flags=re.MULTILINE)[1:]:
        device = re.match(r'"([^"\n]*)" "', block)
        mount_point = re.search(r'^ +mountPoint: : +"([^"\n]*)" *$', block, re.MULTILINE)
        claimed = re.search(r'^ +claimed : +"(true|false)" *$', block, re.MULTILINE)
        if not (device and mount_point and claimed):
            return None
        rows.append({"device": device[1], "mountPoint": mount_point[1],
                     "claimed": claimed[1] == "true"})
    return rows or None


class StillMounted(Exception):
    """The partition is in use by our own mount."""


def release(directory):
    """Unmount it. Something may be looking at a new mount for a moment, so try for two
    seconds. Never lazily (umount -l): that hides the mount, but the partition stays in use,
    and the partition step would fail on it half way through."""
    for attempt in range(6):
        if attempt:
            time.sleep(0.4)
        if subprocess.run(["umount", directory], stderr=subprocess.DEVNULL, timeout=30).returncode == 0:
            return
    raise StillMounted(directory)


def device_has_debian_grub(device):
    """has_debian_grub for a partition, mounted read-only for a moment if it isn't mounted."""
    found = subprocess.run(["findmnt", "-rno", "TARGET", "--source", device],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           universal_newlines=True, timeout=30)
    targets = found.stdout.splitlines()
    if found.returncode == 0 and targets:
        # -r writes a space in a path as \x20.
        return has_debian_grub(re.sub(r"\\x([0-9a-f]{2})", lambda m: chr(int(m[1], 16)), targets[0]))
    # vesper-install knows the name: it won't start the installer while this is mounted.
    directory = tempfile.mkdtemp(prefix="vesper-espcheck.")
    try:
        subprocess.run(["mount", "-o", "ro,nodev,nosuid,noexec", "-t", "vfat", device, directory],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.SubprocessError):
        os.rmdir(directory)
        raise
    try:
        return has_debian_grub(directory)
    finally:
        release(directory)
        os.rmdir(directory)


def check_plan(gs):
    esp_mount = gs.value("efiSystemPartition")
    if not esp_mount:
        return refuse("The installer didn't say where the EFI partition goes.")
    try:
        with open(log_file(), encoding="utf-8", errors="replace") as log:
            plan = planned_partitions(log.read())
    except OSError as error:
        libcalamares.utils.warning("vesper-espcheck@plan: {}".format(error))
        plan = None
    if plan is None:
        if (gs.value("partitionChoices") or {}).get("install") == "erase":
            libcalamares.utils.debug("vesper-espcheck@plan: erasing the disk makes a new EFI partition")
            return None
        return refuse("Vesper couldn't check which EFI partition the installer would use.")

    rows = [p for p in plan if norm(p["mountPoint"]) == norm(esp_mount)]
    if not rows:
        return refuse("No partition has the mount point {}, so Vesper couldn't start.".format(esp_mount))
    if len(rows) > 1:
        return refuse("More than one partition has the mount point {}: {}. A choice made for "
                      "another disk before going back can cause this; it is gone when you open "
                      "\"Install Vesper\" again.".format(
            esp_mount, ", ".join(p["device"] or "a new one" for p in rows)))
    device = rows[0]["device"]
    if not device or rows[0]["claimed"]:
        libcalamares.utils.debug("vesper-espcheck@plan: the EFI partition will be new or formatted")
        return None
    try:
        debian = device_has_debian_grub(device)
    except StillMounted:
        return refuse("Vesper looked at the EFI partition {} and couldn't let go of it again. Restart "
                      "the computer from the Vesper live system first.".format(device))
    except (OSError, subprocess.SubprocessError) as error:
        libcalamares.utils.warning("vesper-espcheck@plan: {}".format(error))
        return refuse("Vesper couldn't read the EFI partition {} to check it.".format(device))
    if debian:
        return refuse(
            "You chose the EFI partition {}, which another system (Debian, or one like it) starts "
            "from. If Vesper shared it, the computer would only show that system's start menu, "
            "and Vesper wouldn't start. Vesper needs an EFI partition of its own.".format(device))
    libcalamares.utils.debug("vesper-espcheck@plan: {} is fine".format(device))
    return None


def run():
    gs = libcalamares.globalstorage
    plan = (libcalamares.job.configuration or {}).get("when") == "plan"
    firmware = gs.value("firmwareType")
    if firmware == "bios":
        libcalamares.utils.debug("vesper-espcheck: BIOS install, nothing to check")
        return None
    if firmware != "efi":
        return (refuse if plan else fail)("Unknown firmware type: {!r}.".format(firmware))

    if plan:
        return check_plan(gs)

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
