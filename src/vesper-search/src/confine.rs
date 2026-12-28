//! confine.rs
//!
//! Locks the process that reads documents in (`docs/plans/content-search.md`, decision 3).
//! After [`confine`] it can read and write what it has open, ask for memory, and end;
//! nothing else, whatever a crafted file makes it do.
//!
//! Three layers, all from inside the process, so they hold without systemd too:
//!
//! 1. resource limits: memory, processor time, no files written; and no core dump, which
//!    would hold a document's text, nor a look inside for the user's other programs;
//! 2. Landlock: no file, no TCP, and from Linux 6.12 no abstract socket and no signal to
//!    another process. A kernel without it leaves the third layer;
//! 3. seccomp: a short list of system calls, and the process is killed for any other.
//!    There is no way to open a file or a socket on it, so `/proc/PID/root` leads nowhere.
//!
//! The helper for PDFs has to start a program (`pdf.rs`), so its walls are others
//! ([`confine_but`]): Landlock lets it run that program and read the system's libraries, and
//! seccomp refuses what could lead around Landlock. Without Landlock it reads nothing.
//!
//! Linux on x86_64 and aarch64 only. Elsewhere nothing is locked in (macOS runs the tests
//! of the readers), and [`Confined::seccomp`] says so.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use std::io;
use std::path::Path;

/// Which layers hold.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Confined {
    pub seccomp: bool,
    /// Landlock's version in this kernel, 0 without Landlock.
    pub landlock: u8,
}

/// Memory the process may map, in bytes: a document of 2 MiB takes a few times that.
#[cfg(target_os = "linux")]
const MEMORY: u64 = 1 << 30;
/// Seconds of processor time, over all documents of one process. A second later it is
/// killed for good.
#[cfg(target_os = "linux")]
const CPU_SECONDS: u64 = 60;
#[cfg(target_os = "linux")]
const OPEN_FILES: u64 = 32;

/// Locks this process in for good, and closes everything it has open from descriptor 3 on.
/// Call it before reading any input, with one thread running. On an error the process
/// must end: some layers may be missing.
#[cfg(target_os = "linux")]
pub fn confine() -> io::Result<Confined> {
    let landlock = before_filter()?;
    linux::seccomp(&linux::filter())?;
    Ok(Confined {
        seccomp: true,
        landlock,
    })
}

/// The same, but `program` can still be started, and with it read the system's libraries and
/// Poppler's own tables: no other file, and nothing of the user's. All this holds for the program
/// too. An error if the kernel has no Landlock.
#[cfg(target_os = "linux")]
pub fn confine_but(program: &Path) -> io::Result<Confined> {
    let landlock = before_filter_but(program)?;
    linux::seccomp(&linux::filter_to_run())?;
    Ok(Confined {
        seccomp: true,
        landlock,
    })
}

/// All of [`confine_but`] but the filter, for the tests.
#[doc(hidden)]
#[cfg(target_os = "linux")]
pub fn before_filter_but(program: &Path) -> io::Result<u8> {
    linux::not_dumpable()?;
    // That ends when the program starts. A limit of 1 on dumps is the kernel's sign for "not to
    // another program either".
    linux::limits(1)?;
    linux::close_inherited()?;
    match linux::landlock(Some(program))? {
        0 => Err(io::Error::other("this kernel has no Landlock")),
        version => Ok(version),
    }
}

/// What `program` is held to besides, set by the helper's child just before it starts it: from there on
/// it is the file that may be in charge ([`Held::now`]).
#[cfg(target_os = "linux")]
pub struct Held(Vec<libc::sock_filter>);

#[cfg(target_os = "linux")]
impl Held {
    pub fn new() -> Held {
        Held(linux::filter_when_started())
    }

    /// One system call or two, and no memory taken: allowed between `fork` and `exec`.
    pub fn now(&self) -> io::Result<()> {
        linux::seccomp(&self.0)
    }
}

#[cfg(target_os = "linux")]
impl Default for Held {
    fn default() -> Held {
        Held::new()
    }
}

/// The calls that a started program is killed for, whatever it asks of them. For the tests.
#[doc(hidden)]
#[cfg(target_os = "linux")]
pub fn refused() -> impl Iterator<Item = libc::c_long> {
    linux::REFUSED.iter().chain(linux::REFUSED_WHEN_STARTED).copied()
}

/// Whether a helper for PDFs can be locked in on this computer.
#[cfg(target_os = "linux")]
pub fn has_landlock() -> bool {
    linux::landlock_version().is_ok_and(|version| version > 0)
}

#[cfg(not(target_os = "linux"))]
pub fn confine_but(_: &Path) -> io::Result<Confined> {
    Ok(Confined::default())
}

/// There is none elsewhere, nor is anything else locked in.
#[cfg(not(target_os = "linux"))]
pub fn has_landlock() -> bool {
    true
}

/// All of [`confine`] but the filter, which would hide the rest from the tests. Returns
/// Landlock's version.
#[doc(hidden)]
#[cfg(target_os = "linux")]
pub fn before_filter() -> io::Result<u8> {
    linux::not_dumpable()?;
    linux::limits(0)?;
    linux::close_inherited()?;
    linux::landlock(None)
}

#[cfg(not(target_os = "linux"))]
pub fn confine() -> io::Result<Confined> {
    Ok(Confined::default())
}

#[cfg(target_os = "linux")]
mod linux {
    use std::ffi::CString;
    use std::io;
    use std::mem::size_of;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    use libc::{c_int, c_long, c_ulong, sock_filter, sock_fprog};

    use super::{CPU_SECONDS, MEMORY, OPEN_FILES};

    fn check(result: c_long) -> io::Result<c_long> {
        if result < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(result)
        }
    }

    /// No core dump, and `/proc/PID/mem`, `fd` and `environ` closed to the user's other
    /// programs. The limit below isn't enough: the kernel ignores it when dumps go to a
    /// program (systemd-coredump), which would also log the paths of open files.
    pub fn not_dumpable() -> io::Result<()> {
        // SAFETY: takes numbers only.
        check(unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) }.into())?;
        Ok(())
    }

    /// `core`: how large a dump may be.
    pub fn limits(core: u64) -> io::Result<()> {
        for (what, most) in [
            (libc::RLIMIT_AS, MEMORY),
            (libc::RLIMIT_CPU, CPU_SECONDS),
            (libc::RLIMIT_NOFILE, OPEN_FILES),
            (libc::RLIMIT_FSIZE, 0),
            (libc::RLIMIT_CORE, core),
        ] {
            let mut now = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            // SAFETY: `now` outlives both calls.
            unsafe {
                check(libc::getrlimit(what, &mut now).into())?;
                // Never raised: a lower one set outside (the unit's) stays.
                let mut most = most.min(now.rlim_max);
                // Dumps are the exception: 1 means fewer than 0 does.
                if what != libc::RLIMIT_CORE {
                    most = most.min(now.rlim_cur);
                }
                // At the first it gets SIGXCPU, which tells what happened, and at the
                // second SIGKILL.
                let extra = if what == libc::RLIMIT_CPU { 1 } else { 0 };
                let new = libc::rlimit {
                    rlim_cur: most,
                    rlim_max: (most + extra).min(now.rlim_max),
                };
                check(libc::setrlimit(what, &new).into())?;
            }
        }
        Ok(())
    }

    /// Closes all but standard input, output and error: what a parent left open would stay
    /// readable.
    pub fn close_inherited() -> io::Result<()> {
        // SAFETY: closes descriptors nothing here uses; no memory is involved.
        check(unsafe { libc::syscall(libc::SYS_close_range, 3u32, u32::MAX, 0u32) })?;
        Ok(())
    }

    /// Both layers need it, and it keeps setuid programs from gaining anything.
    fn no_new_privileges() -> io::Result<()> {
        // SAFETY: takes numbers only.
        check(unsafe { libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) }.into())?;
        Ok(())
    }

    // ---- Landlock (linux/landlock.h) ----

    #[repr(C)]
    struct RulesetAttr {
        handled_access_fs: u64,
        handled_access_net: u64,
        scoped: u64,
    }

    const CREATE_RULESET_VERSION: u32 = 1;

    /// The file rights a version knows: each bit is one, and a version adds to the last.
    fn file_rights(version: u8) -> u64 {
        let bits = match version {
            0 => 0,
            1 => 13,
            // Linking and renaming between folders.
            2 => 14,
            // Truncating.
            3 | 4 => 15,
            // ioctl on devices.
            _ => 16,
        };
        (1 << bits) - 1
    }

    /// Which Landlock this kernel has: 0 when it has none or it is turned off.
    pub fn landlock_version() -> io::Result<u8> {
        // SAFETY: this form asks for the version and takes no structure.
        let version = unsafe {
            libc::syscall(
                libc::SYS_landlock_create_ruleset,
                std::ptr::null::<RulesetAttr>(),
                0usize,
                CREATE_RULESET_VERSION,
            )
        };
        if version >= 0 {
            return Ok(u8::try_from(version).unwrap_or(u8::MAX));
        }
        let e = io::Error::last_os_error();
        match e.raw_os_error() {
            Some(libc::ENOSYS | libc::EOPNOTSUPP) => Ok(0),
            _ => Err(e),
        }
    }

    // The file rights that are given back to run a program.
    const EXECUTE: u64 = 1 << 0;
    const READ_FILE: u64 = 1 << 2;
    const READ_DIR: u64 = 1 << 3;

    /// What `pdftotext` reads besides its input, as traced with Poppler 25.03: its libraries, where
    /// the loader finds them, Poppler's tables for the letters of East Asian fonts, and time zones.
    const LIBRARIES: [&str; 4] = [
        "/usr/lib",
        "/etc/ld.so.cache",
        "/usr/share/poppler",
        "/usr/share/zoneinfo",
    ];

    #[repr(C, packed)]
    struct PathBeneath {
        allowed_access: u64,
        parent_fd: i32,
    }

    /// Gives back the right to run or read what is at `path`, if there is such a thing.
    fn give_back(ruleset: c_int, path: &Path) -> io::Result<()> {
        const RULE_PATH_BENEATH: c_int = 1;
        let name = CString::new(path.as_os_str().as_bytes())?;
        // SAFETY: `name` and `rule` outlive the calls; the descriptors are new and closed here.
        unsafe {
            let fd = libc::open(name.as_ptr(), libc::O_PATH | libc::O_CLOEXEC);
            if fd < 0 {
                let e = io::Error::last_os_error();
                return if e.kind() == io::ErrorKind::NotFound {
                    Ok(())
                } else {
                    Err(e)
                };
            }
            let folder = if path.is_dir() { READ_DIR } else { 0 };
            let rule = PathBeneath {
                allowed_access: EXECUTE | READ_FILE | folder,
                parent_fd: fd,
            };
            let done = check(libc::syscall(
                libc::SYS_landlock_add_rule,
                ruleset,
                RULE_PATH_BENEATH,
                &raw const rule,
                0u32,
            ));
            libc::close(fd);
            done.map(drop)
        }
    }

    /// Denies this thread, and what it starts, every right this kernel's Landlock can: all
    /// file rights, TCP, and scopes that end abstract sockets and signals at this process.
    /// But for `program`, if there is one, and what it needs to run.
    /// Returns Landlock's version, 0 when the kernel has none or it is turned off.
    pub fn landlock(program: Option<&Path>) -> io::Result<u8> {
        no_new_privileges()?;
        let version = landlock_version()?;
        if version == 0 {
            return Ok(0);
        }
        let attr = RulesetAttr {
            handled_access_fs: file_rights(version),
            // Binding and connecting TCP sockets.
            handled_access_net: if version >= 4 { 0b11 } else { 0 },
            // Abstract Unix sockets, and signals.
            scoped: if version >= 6 { 0b11 } else { 0 },
        };
        // An older kernel takes a shorter structure (and would take this one, as what it
        // doesn't know is 0).
        // SAFETY: `attr` outlives the call; the kernel gives a new descriptor, closed here.
        unsafe {
            let ruleset = check(libc::syscall(
                libc::SYS_landlock_create_ruleset,
                &attr as *const RulesetAttr,
                size_of::<RulesetAttr>(),
                0u32,
            ))? as c_int;
            // Without a rule nothing is allowed.
            if let Some(program) = program {
                let paths = LIBRARIES.iter().map(Path::new).chain([program]);
                for path in paths {
                    give_back(ruleset, path).inspect_err(|_| {
                        libc::close(ruleset);
                    })?;
                }
            }
            let done = check(libc::syscall(libc::SYS_landlock_restrict_self, ruleset, 0u32));
            libc::close(ruleset);
            done?;
        }
        Ok(version)
    }

    // ---- seccomp ----

    #[cfg(target_arch = "x86_64")]
    const ARCH: u32 = 0xC000_003E;
    #[cfg(target_arch = "aarch64")]
    const ARCH: u32 = 0xC000_00B7;
    #[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
    compile_error!("the filter's list needs a look for this architecture");

    /// x86_64 kernels may take the x32 calls too, with this bit in their number.
    const X32: u32 = 0x4000_0000;

    /// What the reader needs: its open descriptors, memory and an end. `recvmsg` brings the
    /// next file. `mmap` is let through apart, and `mprotect` isn't needed by one thread.
    /// **A call added here is one a crafted file can make.**
    const ALLOWED: &[c_long] = &[
        libc::SYS_read,
        // From any place in the file: a ZIP archive's list is at its end.
        libc::SYS_pread64,
        libc::SYS_write,
        libc::SYS_recvmsg,
        libc::SYS_close,
        libc::SYS_brk,
        libc::SYS_munmap,
        libc::SYS_mremap,
        libc::SYS_madvise,
        libc::SYS_futex,
        libc::SYS_clock_gettime,
        libc::SYS_getrandom,
        libc::SYS_rt_sigreturn,
        libc::SYS_exit,
        libc::SYS_exit_group,
    ];

    // Where `struct seccomp_data` has the number, the architecture, and the low halves of the
    // first three arguments (both architectures are little-endian).
    const NUMBER: u32 = 0;
    const ARCHITECTURE: u32 = 4;
    const FIRST_ARGUMENT: u32 = 16;
    const SECOND_ARGUMENT: u32 = 16 + 8;
    const THIRD_ARGUMENT: u32 = 16 + 2 * 8;

    fn step(code: u32, k: u32, yes: u8, no: u8) -> sock_filter {
        sock_filter {
            code: code as u16,
            jt: yes,
            jf: no,
            k,
        }
    }

    const LOAD: u32 = libc::BPF_LD | libc::BPF_W | libc::BPF_ABS;
    const IF_EQUAL: u32 = libc::BPF_JMP | libc::BPF_JEQ | libc::BPF_K;
    const IF_AT_LEAST: u32 = libc::BPF_JMP | libc::BPF_JGE | libc::BPF_K;
    const IF_ANY_BIT: u32 = libc::BPF_JMP | libc::BPF_JSET | libc::BPF_K;
    const RETURN: u32 = libc::BPF_RET | libc::BPF_K;

    fn kill() -> sock_filter {
        step(RETURN, libc::SECCOMP_RET_KILL_PROCESS, 0, 0)
    }

    fn allow() -> sock_filter {
        step(RETURN, libc::SECCOMP_RET_ALLOW, 0, 0)
    }

    /// Kills for the calls of another architecture, and leaves this call's number to look at.
    /// A jump skips that many steps; 0 goes on with the next.
    fn number() -> Vec<sock_filter> {
        vec![
            step(LOAD, ARCHITECTURE, 0, 0),
            step(IF_EQUAL, ARCH, 1, 0),
            kill(),
            step(LOAD, NUMBER, 0, 0),
            step(IF_AT_LEAST, X32, 0, 1),
            kill(),
        ]
    }

    /// `libc` has no name for it yet. The same on both architectures.
    const FCHMODAT2: c_long = 452;

    /// What can lead around Landlock, or reach another process of the user's. `pdftotext` needs
    /// none of it, but a list of what it does need would break with a new version of a library.
    ///
    /// Landlock has no say in Unix sockets with a name, in memory and messages shared by number
    /// (X11 has some), in looking into other processes, and in what `io_uring` does. Nor in who may
    /// open a file, its dates and other marks, or in how much time and memory another program gets.
    /// New namespaces and mounts could put other files where it lets this read.
    /// `socketpair` stays here, as the standard library starts programs with one. The program itself
    /// may not have one ([`REFUSED_WHEN_STARTED`]).
    pub const REFUSED: &[c_long] = &[
        libc::SYS_socket,
        libc::SYS_connect,
        libc::SYS_bind,
        libc::SYS_io_uring_setup,
        libc::SYS_io_uring_enter,
        libc::SYS_io_uring_register,
        libc::SYS_ptrace,
        libc::SYS_process_vm_readv,
        libc::SYS_process_vm_writev,
        libc::SYS_process_madvise,
        libc::SYS_pidfd_open,
        libc::SYS_pidfd_getfd,
        libc::SYS_pidfd_send_signal,
        libc::SYS_kcmp,
        libc::SYS_kill,
        libc::SYS_tkill,
        libc::SYS_tgkill,
        libc::SYS_rt_sigqueueinfo,
        libc::SYS_rt_tgsigqueueinfo,
        libc::SYS_shmget,
        libc::SYS_shmat,
        libc::SYS_shmctl,
        libc::SYS_semget,
        libc::SYS_semop,
        libc::SYS_semtimedop,
        libc::SYS_semctl,
        libc::SYS_msgget,
        libc::SYS_msgsnd,
        libc::SYS_msgrcv,
        libc::SYS_msgctl,
        libc::SYS_mq_open,
        libc::SYS_mq_unlink,
        libc::SYS_memfd_create,
        libc::SYS_memfd_secret,
        libc::SYS_userfaultfd,
        libc::SYS_bpf,
        libc::SYS_perf_event_open,
        libc::SYS_add_key,
        libc::SYS_request_key,
        libc::SYS_keyctl,
        libc::SYS_personality,
        libc::SYS_unshare,
        libc::SYS_setns,
        libc::SYS_mount,
        libc::SYS_umount2,
        libc::SYS_pivot_root,
        libc::SYS_chroot,
        libc::SYS_open_tree,
        libc::SYS_move_mount,
        libc::SYS_mount_setattr,
        libc::SYS_fsopen,
        libc::SYS_fsconfig,
        libc::SYS_fsmount,
        libc::SYS_fspick,
        libc::SYS_open_by_handle_at,
        libc::SYS_init_module,
        libc::SYS_finit_module,
        libc::SYS_kexec_load,
        libc::SYS_fchmod,
        libc::SYS_fchmodat,
        FCHMODAT2,
        libc::SYS_fchown,
        libc::SYS_fchownat,
        libc::SYS_utimensat,
        libc::SYS_setxattr,
        libc::SYS_lsetxattr,
        libc::SYS_fsetxattr,
        libc::SYS_removexattr,
        libc::SYS_lremovexattr,
        libc::SYS_fremovexattr,
        libc::SYS_setpriority,
        libc::SYS_ioprio_set,
        libc::SYS_sched_setaffinity,
        libc::SYS_sched_setscheduler,
        libc::SYS_sched_setparam,
        libc::SYS_sched_setattr,
        libc::SYS_migrate_pages,
        libc::SYS_move_pages,
        // Older names of some of these.
        #[cfg(target_arch = "x86_64")]
        libc::SYS_chmod,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_chown,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_lchown,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_utime,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_utimes,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_futimesat,
    ];

    /// The first call that came after Linux 6.12, Debian 13's. What it and later ones do wasn't
    /// looked at here: a program is told that there is none, as on an older kernel.
    const LATER: u32 = 463;

    /// `CLONE_NEW...`: a new process in namespaces of its own.
    const NEW_NAMESPACES: u32 = 0x7E02_0000;

    /// For the helper that starts a program: all calls but the refused ones.
    pub fn filter_to_run() -> Vec<sock_filter> {
        let mut f = number();
        for &call in REFUSED {
            f.push(step(IF_EQUAL, call as u32, 0, 1));
            f.push(kill());
        }
        // Its flags are in memory, where a filter can't look. Told that there is no such call, the C
        // library takes `clone`.
        let no_such_call = || step(RETURN, libc::SECCOMP_RET_ERRNO | libc::ENOSYS as u32, 0, 0);
        f.push(step(IF_EQUAL, libc::SYS_clone3 as u32, 0, 1));
        f.push(no_such_call());
        f.push(step(IF_AT_LEAST, LATER, 0, 1));
        f.push(no_such_call());
        // Limits: its own (0), not another program's.
        f.push(step(IF_EQUAL, libc::SYS_prlimit64 as u32, 0, 4));
        f.push(step(LOAD, FIRST_ARGUMENT, 0, 0));
        f.push(step(IF_EQUAL, 0, 1, 0));
        f.push(kill());
        f.push(allow());
        f.push(step(IF_EQUAL, libc::SYS_clone as u32, 0, 3));
        f.push(step(LOAD, FIRST_ARGUMENT, 0, 0));
        f.push(step(IF_ANY_BIT, NEW_NAMESPACES, 0, 1));
        f.push(kill());
        f.push(allow());
        f
    }

    /// What `pdftotext` may not do besides. A pair of sockets can send to any other socket that has a
    /// name, the journal's for one. A lock on the user's file would hold up who wants to write to it, and
    /// watches tell the names of files.
    pub const REFUSED_WHEN_STARTED: &[c_long] = &[
        libc::SYS_socketpair,
        libc::SYS_flock,
        libc::SYS_inotify_init1,
        libc::SYS_inotify_add_watch,
        libc::SYS_fanotify_init,
        libc::SYS_fanotify_mark,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_inotify_init,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_fork,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_vfork,
    ];

    /// The uses of `fcntl` that are about a descriptor. Others lock files, or send signals.
    const DESCRIPTORS: [c_int; 5] = [
        libc::F_DUPFD,
        libc::F_DUPFD_CLOEXEC,
        libc::F_GETFD,
        libc::F_SETFD,
        libc::F_GETFL,
    ];

    /// For the program that the helper starts, on top of [`filter_to_run`].
    pub fn filter_when_started() -> Vec<sock_filter> {
        let error = |e: c_int| step(RETURN, libc::SECCOMP_RET_ERRNO | e as u32, 0, 0);
        let mut f = number();
        for &call in REFUSED_WHEN_STARTED {
            f.push(step(IF_EQUAL, call as u32, 0, 1));
            f.push(kill());
        }
        // Threads, but no other process: one could stay when this one is ended.
        f.push(step(IF_EQUAL, libc::SYS_clone as u32, 0, 4));
        f.push(step(LOAD, FIRST_ARGUMENT, 0, 0));
        f.push(step(IF_ANY_BIT, libc::CLONE_THREAD as u32, 1, 0));
        f.push(kill());
        f.push(allow());
        // Nor may it stay itself: it ends with the helper, which has seen to that before this.
        f.push(step(IF_EQUAL, libc::SYS_prctl as u32, 0, 4));
        f.push(step(LOAD, FIRST_ARGUMENT, 0, 0));
        f.push(step(IF_EQUAL, libc::PR_SET_PDEATHSIG as u32, 0, 1));
        f.push(kill());
        f.push(allow());
        // It is asked whether something is a terminal, which nothing is. Others mark the user's file,
        // even through a descriptor that is only for reading.
        f.push(step(IF_EQUAL, libc::SYS_ioctl as u32, 0, 1));
        f.push(error(libc::ENOTTY));
        let uses = DESCRIPTORS.len() as u8;
        f.push(step(IF_EQUAL, libc::SYS_fcntl as u32, 0, uses + 3));
        f.push(step(LOAD, SECOND_ARGUMENT, 0, 0));
        for (left, &what) in (1..=uses).rev().zip(&DESCRIPTORS) {
            f.push(step(IF_EQUAL, what as u32, left, 0));
        }
        f.push(error(libc::EPERM));
        f.push(allow());
        f.push(allow());
        f
    }

    /// For the helper that starts nothing: only the calls that it needs.
    pub fn filter() -> Vec<sock_filter> {
        let mut f = number();
        for &call in ALLOWED {
            f.push(step(IF_EQUAL, call as u32, 0, 1));
            f.push(allow());
        }
        // New memory, but not to run code from: `PROT_EXEC` is in the third argument.
        f.push(step(IF_EQUAL, libc::SYS_mmap as u32, 0, 4));
        f.push(step(LOAD, THIRD_ARGUMENT, 0, 0));
        f.push(step(IF_ANY_BIT, libc::PROT_EXEC as u32, 1, 0));
        f.push(allow());
        f.push(kill());
        f.push(kill());
        f
    }

    /// Has the kernel hold this process, all its threads and what it starts to these steps.
    pub fn seccomp(steps: &[sock_filter]) -> io::Result<()> {
        no_new_privileges()?;
        let program = sock_fprog {
            len: steps.len() as u16,
            filter: steps.as_ptr().cast_mut(),
        };
        // SAFETY: `program` and the steps it points at outlive the call.
        let result = unsafe {
            libc::syscall(
                libc::SYS_seccomp,
                libc::SECCOMP_SET_MODE_FILTER as c_ulong,
                // For threads there may be already, too.
                libc::SECCOMP_FILTER_FLAG_TSYNC as c_ulong,
                &program as *const sock_fprog,
            )
        };
        match check(result)? {
            0 => Ok(()),
            // The number of a thread that couldn't be locked in.
            _ => Err(io::Error::other("a thread stayed outside the filter")),
        }
    }
}
