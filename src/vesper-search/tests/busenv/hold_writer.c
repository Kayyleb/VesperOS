// Hold the test daemon's writer thread while the file $VESPER_TEST_HOLD_WRITER exists: where it
// starts (it lowers its priority first) and where it deletes a file. On a busy machine that
// thread can wait there for seconds, since it runs only when nothing else wants the CPU. A file
// with `.held` added says that it is held.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static _Thread_local int writer;

static void hold(void) {
    const char *file = getenv("VESPER_TEST_HOLD_WRITER");
    if (access(file, F_OK) != 0)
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
    hold();
    return real(pid, policy, param);
}

int unlink(const char *path) {
    int (*real)(const char *) = dlsym(RTLD_NEXT, "unlink");
    if (writer)
        hold();
    return real(path);
}
