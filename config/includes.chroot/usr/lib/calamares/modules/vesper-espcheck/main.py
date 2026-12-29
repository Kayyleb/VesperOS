#!/usr/bin/env python3
# main.py
#
# Vesper: a Calamares job that stops an install that would not start afterwards.
#
# - The EFI partition (ESP) chosen for Vesper already has a Debian boot loader
#   (EFI/debian/grub.cfg). Debian's signed GRUB, which Vesper uses too, always reads that
#   file on its own ESP, so the computer would start Debian's menu and never reach Vesper's.
# - An encrypted /boot, or an encrypted / without a /boot: GRUB can't open the disk
#   (partition.conf).
# - / or /boot would keep what is on them. An earlier Vesper there may have left the key that
#   opens the disk in an initrd, and Calamares neither notices nor removes it.
# - "Replace a partition" or "Install alongside" on a disk with an old partition table (MBR),
#   which has room for four partitions of the usual kind. Vesper needs two, and Calamares only
#   finds out that there is no room after it has shrunk or deleted what was there.
# - A Windows that is only asleep on a disk that would change, and is to stay. Its normal "Shut
#   down" hibernates: it would wake up with its old picture of the disk and could destroy its own
#   file system. "Install alongside" and shrinking by hand also need a Windows
#   partition without faults. The installer's own tool shrinks both kinds without a word
#   (ntfsresize --force).
# - A computer without UEFI, and GRUB would go on a disk with a GPT partition table that has no
#   small "bios-grub" partition for it. Calamares only mentions it (Manual mode) or says nothing,
#   and forces GRUB in all the same: into files whose place on the disk it remembers. Once they
#   move, after a repair or a copy of the file system, say, the computer no longer starts.
# - The same, and the "bios-grub" flag is on a partition with something in it. GRUB goes by the
#   flag alone and would write over its beginning.
#
# It runs twice (0400-installer.hook.chroot checks the order):
#
#   vesper-espcheck@plan   before "partition", so before anything on a disk changes. It
#                          reads what the installer is about to do and refuses a bad choice.
#                          Its config, vesper-espcheck-plan.conf, says "when: plan".
#   vesper-espcheck        right after "mount", before anything is copied: a second look, at
#                          the partitions really mounted (Calamares only logs a mount that
#                          fails, and goes on). By then the disks have changed, so its
#                          message says to restart the live system before trying again.
#
# The "Install Vesper" launcher (vesper-install) warns before the installer opens; these
# catch someone who goes on and picks that partition all the same.
#
# The plan: Calamares 3.3.14 puts the list of partitions in its global storage at the end of
# the partition step, too late. Before that it holds only the kind of install (erase,
# replace, alongside or manual). But the Summary page, which nobody can skip, works out the
# same list and writes it to the installer's log (FillGlobalStorageJob::createPartitionList;
# the log always has these lines, whatever the debug level). So the first job reads the last
# list there: each partition's disk, device (empty for a new one), type, file system, mount point,
# whether it will be formatted ("claimed"), and "luksMapperName:" for an encrypted one. Our patch of Calamares
# adds each disk's kind of partition table and each partition's bios-grub flag. Which disks and
# partitions change is in the list of all jobs that the installer logs before it starts the first.
# The build fails if Calamares no longer has those texts (the 0400-installer hook). Without a list,
# only "Erase disk" goes on, which always makes a new ESP. With one it is checked too: a mount point
# given to another disk's partition in Manual mode, before going back and choosing "Erase disk" on
# this one, is still in the plan.
#
# Both also check that exactly one partition is /, at most one /boot, and on UEFI exactly one
# the ESP, and the second that they are the ones mounted under the target. BIOS installs have
# no ESP to check.
#
# Author: Kayyleb
# Created: 2026-12-09
# License: GPL-3.0-or-later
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

MOUNT_TITLE = "Vesper can't be installed on these partitions"
MOUNT_STEPS = (
    "Restart the computer from the Vesper live system. The installer has already changed the "
    "disks, so check the partitions before trying again."
)
PLAN_AGAIN = (
    "Your disks, and the systems on them, are as they were. Close this window, open \"Install "
    "Vesper\" again and choose \"Manual partitioning\".\n"
)
BOOT_STEPS = PLAN_AGAIN + (
    "Besides the partition for / create one of 2 GiB, ext4, not encrypted, with the "
    "mount point /boot. Or choose \"Erase disk\", which does this by itself."
)
FORMAT_STEPS = PLAN_AGAIN + "Edit the partition and choose \"Format\". That deletes what is on it."
MBR_STEPS = PLAN_AGAIN + (
    "Create an unencrypted ext4 partition of 2 GiB with the mount point /boot, and one with the "
    "mount point /. If the disk is out of primary partitions, make them logical ones."
)
WINDOWS_STEPS = (
    "Your disks, and the systems on them, are as they were. Close this window and start Windows. "
    "There, click Restart in the Start menu, not Shut down: only that ends Windows completely. "
    "Then start the Vesper live system again.\n"
    "If that Windows is gone or no longer starts, copy the files you need from the partition to "
    "another disk. Then format or delete it with \"Manual partitioning\"."
)
WINDOWS_FAULT_STEPS = (
    "Your disks, and the systems on them, are as they were. Close this window and start Windows. If "
    "it checks its disk, let it finish. Then click Restart in the Start menu, and start the Vesper "
    "live system again."
)
IN_USE_STEPS = (
    "Your disks, and the systems on them, are as they were. Close this window. If you opened that "
    "partition in the file manager, right-click it there and choose Unmount. Then open \"Install "
    "Vesper\" again."
)
BIOS_STEPS = PLAN_AGAIN + (
    "Besides the other partitions, create one of 8 MiB on {}, \"unformatted\", without a mount "
    "point, and give it the \"bios-grub\" flag. Or choose another disk under \"Install boot loader "
    "on\". \"Erase disk\" needs no such partition, but deletes everything on that disk."
)
FLAG_STEPS = PLAN_AGAIN + (
    "Take the \"bios-grub\" flag off that partition. Then create one of 8 MiB on {}, \"unformatted\", "
    "without a mount point, and give that one the flag. Or, if nothing on the partition is needed any "
    "more, edit it and choose \"Format\" and \"unformatted\"."
)
TABLE_STEPS = PLAN_AGAIN + (
    "Choose another disk under \"Install boot loader on\", or make a \"New Partition Table\" on {}, "
    "which deletes everything on it."
)
# The type of a partition on the disk that already is one for GRUB.
BIOS_BOOT = "21686148-6449-6e6f-744e-656564454649"


def pretty_name():
    return "Checking the partitions"


def fail(problem, title=TITLE, steps=STEPS):
    libcalamares.utils.warning("vesper-espcheck: " + problem)
    return (title, problem + "\n\n" + steps)


def refuse(problem, steps=PLAN_STEPS):
    libcalamares.utils.warning("vesper-espcheck@plan: " + problem)
    return (PLAN_TITLE, problem + "\n\n" + steps)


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
    """The last partition list in the log of the running installer: a list of dicts with disk,
    device, type, fs, mountPoint, claimed, encrypted and biosGrub. None if there is none, or it can't be
    understood."""
    log = log.rpartition("=== START CALAMARES")[2]
    _, found, text = log.rpartition("Building partition information map")
    if not found:
        return None
    rows = []
    disk = ""
    blocks = re.split(r"^.*\bmapping for ", text, flags=re.MULTILINE)
    for before, block in zip(blocks, blocks[1:]):
        # The disk is named once, above its first partition.
        disk = (re.findall(r'\bpartitions on "([^"\n]*)" *$', before, re.MULTILINE) or [disk])[-1]
        device = re.match(r'"([^"\n]*)" "', block)
        mount_point = re.search(r'^ +mountPoint: : +"([^"\n]*)" *$', block, re.MULTILINE)
        kind = re.search(r'^ +parttype : +"([^"\n]*)" *$', block, re.MULTILINE)
        fs = re.search(r'^ +fs: : +"([^"\n]*)" *$', block, re.MULTILINE)
        claimed = re.search(r'^ +claimed : +"(true|false)" *$', block, re.MULTILINE)
        bios_grub = re.search(r'^ +biosGrub: : +"true" *$', block, re.MULTILINE)
        if not (device and kind and fs and mount_point and claimed):
            return None
        rows.append({"disk": disk, "device": device[1], "mountPoint": mount_point[1],
                     "type": kind[1].lower(), "fs": fs[1],
                     "claimed": claimed[1] == "true", "biosGrub": bool(bios_grub),
                     "encrypted": bool(re.search(r"^ +luksMapperName: :", block, re.MULTILINE))})
    return rows or None


def planned_jobs(log):
    """What the installer is about to do, from its log: it lists the names of all jobs before it
    starts the first one, which is this check. They are translated, but every one that changes a
    disk or a partition names it. None if there is no such list, or it can't be understood."""
    log = log.rpartition("=== START CALAMARES")[2]
    text = log.rpartition(" jobs, total weight ")[2]
    return re.findall(r'^[^\n]* Job \d+ "(.*)" \+wt ', text, re.MULTILINE) or None


def named(jobs, path):
    """Whether a job names this disk or partition. Every disk that changes is named itself: its
    mounts are cleared first."""
    # Not \w: Korean puts a letter of its own right behind the name.
    return jobs is None or any(re.search(re.escape(path) + "(?![0-9A-Za-z_])", job) for job in jobs)


def planned_loader(log):
    """Where GRUB goes on a computer without UEFI, and the kind of partition table that disk will
    have ("gpt", "msdos"). None for what the log of the running installer doesn't say."""
    log = log.rpartition("=== START CALAMARES")[2]
    paths = re.findall(r'\bPCM::setBootLoaderInstallPath "([^"\n]*)" *$', log, re.MULTILINE)
    path = paths[-1] if paths else None
    tables = re.findall(r'\bpartition table type "([^"\n]*)" on "([^"\n]*)" *$',
                        log.rpartition("Building partition information map")[2], re.MULTILINE)
    return path, {disk: table for table, disk in tables}.get(path)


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


def mounted_at(device):
    """Where a partition is mounted, as findmnt -r writes it."""
    found = subprocess.run(["findmnt", "-rno", "TARGET", "--source", device],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           universal_newlines=True, timeout=30)
    return found.stdout.splitlines() if found.returncode == 0 else []


def device_has_debian_grub(device):
    """has_debian_grub for a partition, mounted read-only for a moment if it isn't mounted."""
    targets = mounted_at(device)
    if targets:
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


def read_log():
    try:
        with open(log_file(), encoding="utf-8", errors="replace") as log:
            return log.read()
    except OSError as error:
        libcalamares.utils.warning("vesper-espcheck@plan: {}".format(error))
        return ""


def twice(mount_point, rows):
    return refuse("More than one partition has the mount point {}: {}. A choice made for "
                  "another disk before going back can cause this; it is gone when you open "
                  "\"Install Vesper\" again.".format(
        mount_point, ", ".join(p["device"] or "a new one" for p in rows)))


def table_type(disk):
    """The kind of partition table on a disk, as lsblk calls it: gpt, dos. None if unknown."""
    try:
        found = subprocess.run(["lsblk", "-dnro", "PTTYPE", disk], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, universal_newlines=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    return found.stdout.strip() if found.returncode == 0 else None


def check_plan_system(plan, choice):
    """/ and /boot, on UEFI and BIOS."""
    found = {}
    for mount_point in ("/", "/boot"):
        rows = [p for p in plan if norm(p["mountPoint"]) == mount_point]
        if len(rows) > 1:
            return twice(mount_point, rows)
        found[mount_point] = rows[0] if rows else None
    root, boot = found["/"], found["/boot"]
    if not root:
        return refuse("No partition has the mount point /, so there is no place for Vesper.", PLAN_AGAIN)
    for row in (root, boot):
        if row and not row["claimed"]:
            return refuse("The partition {} ({}) would keep what is on it. Vesper needs it empty: files of "
                          "an earlier system there could stop Vesper from starting, or give away the key to "
                          "an encrypted disk.".format(row["device"], row["mountPoint"]), FORMAT_STEPS)
    if boot and boot["encrypted"]:
        return refuse("The partition for /boot would be encrypted. The computer could not open it when it "
                      "starts.", BOOT_STEPS)
    if root["encrypted"] and not boot:
        return refuse("The partition for Vesper would be encrypted, without an unencrypted partition for /boot. "
                      "The computer could not open it when it starts.", BOOT_STEPS)
    if choice in ("replace", "alongside"):
        table = table_type(root["disk"])
        if table != "gpt":
            return refuse("The disk {} has an old kind of partition table ({}), which may not have room for the "
                          "two partitions Vesper needs.".format(root["disk"], table or "unknown"), MBR_STEPS)
    return None


# What ntfs-3g.probe says about a partition (its manual page).
NTFS_FINE, NTFS_NONE, NTFS_FAULTY, NTFS_ASLEEP, NTFS_UNCLEAN = 0, 12, 13, 14, 15


def ntfs_state(device):
    """Could it be written to? Nothing changes on one that is asleep. None if it can't tell."""
    try:
        return subprocess.run(["ntfs-3g.probe", "--readwrite", device], stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, timeout=60).returncode
    except (OSError, subprocess.SubprocessError) as error:
        libcalamares.utils.warning("vesper-espcheck@plan: {}".format(error))
        return None


def check_plan_windows(plan, jobs):
    """Windows' partitions that stay, on the disks that change."""
    windows = [p for p in plan if p["fs"] == "ntfs" and p["device"] and not p["claimed"]]
    if windows and jobs is None:
        libcalamares.utils.warning("vesper-espcheck@plan: no list of jobs, so any disk may change")
    for row in windows:
        device = row["device"]
        if not (named(jobs, row["disk"]) or named(jobs, device)):
            continue
        state, is_open = ntfs_state(device), bool(mounted_at(device))
        libcalamares.utils.debug("vesper-espcheck@plan: ntfs-3g.probe says {} for {}".format(state, device))
        if state == NTFS_ASLEEP:
            return refuse("Windows wasn't shut down completely ({}). It is probably only asleep. If its disk "
                          "changes now, Windows can destroy its files when it starts again.".format(device),
                          WINDOWS_STEPS)
        if state in (NTFS_FAULTY, NTFS_UNCLEAN) and not is_open:
            # Only what is made smaller must be without faults.
            if named(jobs, device):
                return refuse("Windows' partition {} has faults that Windows must repair before it can be "
                              "changed.".format(device), WINDOWS_FAULT_STEPS)
        # One that is open for writing looks faulty too, and is fine once it is closed.
        elif state != NTFS_FINE and (is_open or named(jobs, device)):
            return refuse("Vesper couldn't check Windows' partition {}, so it isn't safe to change its "
                          "disk.".format(device), IN_USE_STEPS)
    return None


def check_plan(gs, firmware):
    esp_mount = gs.value("efiSystemPartition")
    if firmware == "efi" and not esp_mount:
        return refuse("The installer didn't say where the EFI partition goes.")
    choice = (gs.value("partitionChoices") or {}).get("install")
    log = read_log()
    plan = planned_partitions(log)
    if plan is None:
        if choice == "erase":
            libcalamares.utils.debug("vesper-espcheck@plan: erasing the disk makes new partitions")
            return None
        return refuse("Vesper couldn't check which partitions the installer would use.")
    return check_plan_system(plan, choice) or check_plan_windows(plan, planned_jobs(log)) or (
        check_plan_esp(plan, esp_mount) if firmware == "efi" else check_plan_bios(plan, *planned_loader(log)))


def check_plan_bios(plan, loader, table):
    # Somebody may choose to install no boot loader, or to put it into a partition.
    if loader is not None and not loader.startswith("/dev/"):
        return None
    if table is None:
        return refuse("Vesper couldn't check the disk that the computer would start from.", PLAN_AGAIN)
    if table in ("", "none"):  # "none": a file system on the whole disk
        return refuse("The boot loader would go on {}, which has no partition table.".format(loader),
                      TABLE_STEPS.format(loader))
    if table != "gpt":
        return None
    flagged = [p for p in plan if p["disk"] == loader and p["biosGrub"]]
    for p in flagged:
        # An existing one that already is GRUB's has no file system that Calamares knows.
        empty = p["fs"] == "unformatted" or p["fs"] == "unknown" and p["type"] == BIOS_BOOT
        if p["mountPoint"] or not empty:
            name = p["device"] or p["mountPoint"] or "to be created on " + loader
            return refuse("The partition {} has the \"bios-grub\" flag, but it may hold something else. The boot "
                          "loader would write over it.".format(name), FLAG_STEPS.format(loader))
    if not flagged:
        return refuse("The disk {} has no \"bios-grub\" partition. This computer needs one to start from a disk with "
                      "this kind of partition table (GPT). It might start at first, and stop starting "
                      "later.".format(loader), BIOS_STEPS.format(loader))
    return None


def check_plan_esp(plan, esp_mount):
    rows = [p for p in plan if norm(p["mountPoint"]) == norm(esp_mount)]
    if not rows:
        return refuse("No partition has the mount point {}, so Vesper couldn't start.".format(esp_mount))
    if len(rows) > 1:
        return twice(esp_mount, rows)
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


def mount_problem(target, device, what="partition"):
    """What is wrong with the mount at target, which must be device. None if nothing is."""
    try:
        result = subprocess.run(["findmnt", "-rno", "SOURCE", "--mountpoint", target],
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                universal_newlines=True, timeout=30)
        sources = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    except (OSError, subprocess.SubprocessError) as error:
        return "Couldn't check the mount at {}: {}.".format(target, error)
    if result.returncode != 0 or not sources:
        return "The {} {} isn't mounted at {}.".format(what, device, target)
    if len(sources) > 1:
        return "More than one file system is mounted at {}: {}.".format(target, ", ".join(sources))
    # Btrfs: /dev/sda2[/@]
    source = re.sub(r"\[.*\]$", "", sources[0])
    if not same_device(source, device):
        return "{} is mounted at {}, not the {} {}.".format(source, target, what, device)
    return None


def check_mounts(partitions, root):
    """/ and /boot are really there: Calamares goes on when a mount fails, and would copy the
    system into the installer's memory, or the kernels where GRUB can't find them."""
    for mount_point in ("/", "/boot"):
        rows = [p for p in partitions if norm(p.get("mountPoint")) == mount_point]
        if not rows and mount_point == "/boot":
            continue
        if len(rows) != 1:
            return "There must be one partition with the mount point {}, not {}.".format(mount_point, len(rows))
        name = rows[0].get("luksMapperName")
        device = "/dev/mapper/" + name if name else rows[0].get("device")
        if not device:
            return "The partition for {} has no device.".format(mount_point)
        problem = mount_problem(os.path.join(root, mount_point.lstrip("/")).rstrip("/"), device)
        if problem:
            return problem
    return None


def run():
    gs = libcalamares.globalstorage
    plan = (libcalamares.job.configuration or {}).get("when") == "plan"
    firmware = gs.value("firmwareType")
    if firmware not in ("bios", "efi"):
        return (refuse if plan else fail)("Unknown firmware type: {!r}.".format(firmware))
    if plan:
        return check_plan(gs, firmware)

    esp_mount = gs.value("efiSystemPartition")
    root = gs.value("rootMountPoint")
    partitions = gs.value("partitions") or []
    if not root:
        return fail("The installer didn't say where it mounted the partitions.", MOUNT_TITLE, MOUNT_STEPS)
    problem = check_mounts(partitions, root)
    if problem:
        return fail(problem, MOUNT_TITLE, MOUNT_STEPS)
    if firmware == "bios":
        libcalamares.utils.debug("vesper-espcheck: BIOS install, no EFI partition to check")
        return None
    if not esp_mount:
        return fail("The installer didn't say where the EFI partition is mounted.")

    rows = [p for p in partitions if norm(p.get("mountPoint")) == norm(esp_mount)]
    if not rows:
        return fail("No partition has the mount point {}.".format(esp_mount))
    if len(rows) > 1:
        return fail("More than one partition has the mount point {}: {}.".format(
            esp_mount, ", ".join(str(p.get("device")) for p in rows)))
    device = rows[0].get("device")
    if not device:
        return fail("The partition for {} has no device.".format(esp_mount))

    target = os.path.join(root, esp_mount.lstrip("/"))
    problem = mount_problem(target, device, "EFI partition")
    if problem:
        return fail(problem)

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
