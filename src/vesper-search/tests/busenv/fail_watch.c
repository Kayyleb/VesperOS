// Loaded only in the test daemon. Its watch path may be /proc/self/fd/N.
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

int inotify_add_watch(int fd, const char *path, uint32_t mask) {
    struct stat actual, selected;
    const char *folder = getenv("VESPER_TEST_UNWATCHED");
    if (folder && stat(folder, &selected) == 0 && stat(path, &actual) == 0 &&
        actual.st_dev == selected.st_dev && actual.st_ino == selected.st_ino) {
        errno = ENOSPC;
        return -1;
    }
    return syscall(SYS_inotify_add_watch, fd, path, mask);
}
