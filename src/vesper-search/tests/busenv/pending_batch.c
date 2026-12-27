// pending_batch.c
//
// Hold the test daemon's batch timer only after it has read the fixture's event.
// All other threads and descriptors keep their ordinary read/poll behavior.
//
// Author: Kayyleb
// Created: 2026-12-15
// License: GPL-3.0-or-later
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/syscall.h>
#include <unistd.h>

static _Thread_local int notify_fd = -1;
static _Thread_local int saw_create;
// Once the event has been read: the batch timer stays off for the rest of the run, so
// only a writer command (the shutdown) can wake the writer.
static _Thread_local int hold;

// The descriptor is an inotify instance (the bus thread's poll has a similar shape).
static int is_inotify(int fd) {
    char link[64], target[64];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, target, sizeof target - 1);
    if (n < 0)
        return 0;
    target[n] = 0;
    return strcmp(target, "anon_inode:inotify") == 0;
}

ssize_t read(int fd, void *buf, size_t size) {
    ssize_t bytes = syscall(SYS_read, fd, buf, size);
    if (fd == notify_fd) {
        for (ssize_t at = 0; at < bytes;) {
            const struct inotify_event *ev = (const void *)((const char *)buf + at);
            if ((ev->mask & IN_CREATE) && ev->len && !strcmp(ev->name, "queued-before-signal"))
                saw_create = 1;
            at += sizeof(*ev) + ev->len;
        }
    }
    return bytes;
}

int poll(struct pollfd *fds, nfds_t n, int timeout) {
    int (*real_poll)(struct pollfd *, nfds_t, int) = dlsym(RTLD_NEXT, "poll");
    // The writer polls inotify, mount changes, its command wakeup, and the index watch.
    if (n == 4 && fds[1].events == POLLPRI && (notify_fd == fds[0].fd || is_inotify(fds[0].fd))) {
        notify_fd = fds[0].fd;
        if (saw_create && !hold) {
            hold = 1;
            int marker = creat(getenv("VESPER_TEST_BATCH_PENDING"), 0600);
            if (marker == -1)
                _exit(1);
            close(marker);
        }
        if (hold) {
            // Only a writer command (the shutdown) may wake it: a mount change or index
            // event would let an ordinary batch apply the row, and the test would pass
            // without the shutdown flush.
            struct pollfd command = fds[2];
            int ready;
            do
                ready = real_poll(&command, 1, -1);
            while (ready == -1 && errno == EINTR);
            for (nfds_t i = 0; i < n; i++)
                fds[i].revents = 0;
            fds[2].revents = command.revents;
            return ready;
        }
    }
    return real_poll(fds, n, timeout);
}
