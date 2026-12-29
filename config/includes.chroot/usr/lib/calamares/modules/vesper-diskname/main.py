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


def pretty_name():
    return "Naming the encrypted disk"


def name_for(partition):
    """The new name, or None if this partition isn't one of the system's."""
    if partition.get("fs") == "linuxswap":
        return "Vesper-swap" if partition.get("claimed") else None
    if not partition.get("mountPoint"):
        return None
    place = re.sub(r"[^A-Za-z0-9]+", "-", partition["mountPoint"]).strip("-")
    return "Vesper-" + place if place else "Vesper"


def rename(old, new):
    """Rename an open disk. dmsetup waits until the file in /dev/mapper has the new name."""
    done = subprocess.run(["dmsetup", "rename", old, new], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE, universal_newlines=True, timeout=60)
    if done.returncode != 0:
        raise OSError(done.stderr.strip() or "dmsetup ended with {}".format(done.returncode))


def run():
    partitions = libcalamares.globalstorage.value("partitions") or []
    changed = False
    for partition in partitions:
        old = partition.get("luksMapperName")
        new = name_for(partition) if old else None
        if not new or old == new:
            continue
        try:
            rename(old, new)
            if not os.path.exists(os.path.join(MAPPER, new)):
                rename(new, old)
                raise OSError("no {} in {}".format(new, MAPPER))
        except (OSError, subprocess.SubprocessError) as error:
            libcalamares.utils.warning("vesper-diskname: {} keeps its name: {}".format(old, error))
            continue
        libcalamares.utils.debug("vesper-diskname: {} is now {}".format(old, new))
        partition["luksMapperName"] = new
        changed = True
    if changed:
        libcalamares.globalstorage.insert("partitions", partitions)
    return None
