// hold_vacuum.c
//
// Hold the test daemon inside VACUUM: the first time it asks whether to stop (a poll of its
// command wakeup that doesn't wait, `EventFd::waits`), say so with a marker file, and answer
// only when a wakeup comes. So a test can act while VACUUM runs, however fast the machine.
//
// Author: Kayyleb
// Created: 2026-12-23
// License: GPL-3.0-or-later
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int is_eventfd(int fd) {
    char link[64], target[64];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, target, sizeof target - 1);
    if (n < 0)
        return 0;
    target[n] = 0;
    return strcmp(target, "anon_inode:[eventfd]") == 0;
}

int poll(struct pollfd *fds, nfds_t n, int timeout) {
    static int held;
    int (*real_poll)(struct pollfd *, nfds_t, int) = dlsym(RTLD_NEXT, "poll");
    if (n == 1 && timeout == 0 && fds[0].events == POLLIN && !held && is_eventfd(fds[0].fd)) {
        held = 1;
        int marker = creat(getenv("VESPER_TEST_IN_VACUUM"), 0600);
        if (marker == -1)
            _exit(1);
        close(marker);
        int ready;
        do
            // No wakeup in this time: the test fails, and says why, without hanging.
            ready = real_poll(fds, 1, 30000);
        while (ready == -1 && errno == EINTR);
        return ready;
    }
    return real_poll(fds, n, timeout);
}
