#!/usr/bin/env python3
# main.py
#
# Vesper: a Calamares job that gives the opened encrypted disk a name that a person knows.
#
# At every start the computer asks "Please unlock disk NAME:". Calamares opens the disk as
# "luks-" and its UUID, and that is the name it would ask for. Here / becomes "Vesper", an
# encrypted /home "Vesper-home" and an encrypted swap "Vesper-swap".
#
# It runs right after "partition", which opens the disk, and before "mount", so before
# anything has used the name. The later steps take it from Calamares' list of partitions, which
# gets the new one: fstab and crypttab, the kernel's command line, and by the disk's real name
# the initrd. So only new installs get it; nothing renames the disk of an installed system.
#
# The name is only for show. If it can't be given, because a disk of that name is open already,
# say, the long one stays, and the install goes on.
#
# Author: Kayyleb
# Created: 2026-12-28
# License: GPL-3.0-or-later
import os
import re
import subprocess

import libcalamares

MAPPER = "/dev/mapper"
BLOCK = "/sys/block"


def pretty_name():
    return "Naming the encrypted disk"


def name_for(partition):
    """The new name, or None if this partition isn't one of the system's."""
    if partition.get("fs") == "linuxswap":
        return "Vesper-swap" if partition.get("claimed") else None
    mount_point = partition.get("mountPoint")
    if not mount_point:
        return None
    if mount_point == "/":
        return "Vesper"
    place = re.sub(r"[^A-Za-z0-9]+", "-", mount_point).strip("-")
    return "Vesper-" + place if place else None


def rename(old, new):
    """Rename an open disk. dmsetup waits until the file in /dev/mapper has the new name."""
    done = subprocess.run(["dmsetup", "rename", old, new], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    if done.returncode != 0:
        raise OSError(done.stderr.strip() or "dmsetup ended with {}".format(done.returncode))


def name_of(disk):
    """What the kernel calls an open disk (dm-0) now."""
    with open(os.path.join(BLOCK, disk, "dm", "name"), encoding="utf-8") as file:
        return file.read().strip()


def give_name(old, new):
    """Rename an open disk, and say what it is called then. That is asked, not concluded: dmsetup
    can fail after it has renamed the disk, and with a wrong name the next steps miss the disk."""
    disk = os.path.basename(os.path.realpath(os.path.join(MAPPER, old)))
    now = name_of(disk)
    # Forth, and back again if the new name has no file.
    for start, end in ((old, new), (new, old)):
        if now != start:
            break
        try:
            rename(start, end)
        except (OSError, subprocess.SubprocessError) as error:
            libcalamares.utils.warning("vesper-diskname: {}: {}".format(start, error))
        now = name_of(disk)
        if now == end and os.path.exists(os.path.join(MAPPER, end)):
            break
    return now


def signed(value):
    """A number that Calamares' list takes back. It holds the flags of a partition as 64 bits
    without a sign, and Windows sets the highest one on its recovery partition; from Python it
    takes only numbers with a sign. The bits stay the same."""
    return value - 2**64 if type(value) is int and value >= 2**63 else value


def run():
    partitions = libcalamares.globalstorage.value("partitions") or []
    changed = False
    for partition in partitions:
        old = partition.get("luksMapperName")
        new = name_for(partition) if old else None
        if not new or old == new:
            continue
        try:
            now = give_name(old, new)
        except OSError as error:
            libcalamares.utils.warning("vesper-diskname: {}".format(error))
            continue
        say = libcalamares.utils.debug if now == new else libcalamares.utils.warning
        say("vesper-diskname: {} should be {} and is now {}".format(old, new, now))
        if now != old:
            partition["luksMapperName"] = now
            changed = True
    if changed:
        libcalamares.globalstorage.insert(
            "partitions", [{key: signed(value) for key, value in partition.items()} for partition in partitions])
    return None
