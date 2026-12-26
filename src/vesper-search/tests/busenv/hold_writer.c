// hold_writer.c
//
// Hold the test daemon's writer thread while the file $VESPER_TEST_HOLD_WRITER exists: where it
// starts (it lowers its priority first) and where it deletes a file; and while the file
// $VESPER_TEST_HOLD_LOCKED exists, where it has just locked the index's folder. On a busy
// machine that thread can wait there for seconds, since it runs only when nothing else wants
// the CPU. A file with `.held` added says that it is held.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/file.h>
#include <unistd.h>

static _Thread_local int writer;

static void hold(const char *var) {
    const char *file = getenv(var);
    if (!writer || !file || access(file, F_OK) != 0)
        return;
    char held[4096];
    snprintf(held, sizeof held, "%s.held", file);
    int marker = creat(held, 0600);
    if (marker == -1)
        _exit(1);
    close(marker);
    // Never let go: the test fails, and says why, without hanging.
    for (int i = 0; i < 3000 && access(file, F_OK) == 0; i++)
        usleep(10000);
}

int sched_setscheduler(pid_t pid, int policy, const struct sched_param *param) {
    int (*real)(pid_t, int, const struct sched_param *) = dlsym(RTLD_NEXT, "sched_setscheduler");
    writer = 1;
    hold("VESPER_TEST_HOLD_WRITER");
    return real(pid, policy, param);
}

int unlink(const char *path) {
    int (*real)(const char *) = dlsym(RTLD_NEXT, "unlink");
    hold("VESPER_TEST_HOLD_WRITER");
    return real(path);
}

int unlinkat(int folder, const char *name, int flags) {
    int (*real)(int, const char *, int) = dlsym(RTLD_NEXT, "unlinkat");
    hold("VESPER_TEST_HOLD_WRITER");
    return real(folder, name, flags);
}

int flock(int fd, int how) {
    int (*real)(int, int) = dlsym(RTLD_NEXT, "flock");
    int r = real(fd, how);
    if (r == 0)
        hold("VESPER_TEST_HOLD_LOCKED");
    return r;
}
