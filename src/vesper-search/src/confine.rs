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
//! Linux on x86_64 and aarch64 only. Elsewhere nothing is locked in (macOS runs the tests
//! of the readers), and [`Confined::seccomp`] says so.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use std::io;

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
    linux::seccomp()?;
    Ok(Confined {
        seccomp: true,
        landlock,
    })
}

/// All of [`confine`] but the filter, which would hide the rest from the tests. Returns
/// Landlock's version.
#[doc(hidden)]
#[cfg(target_os = "linux")]
pub fn before_filter() -> io::Result<u8> {
    linux::not_dumpable()?;
    linux::limits()?;
    linux::close_inherited()?;
    linux::landlock()
}

#[cfg(not(target_os = "linux"))]
pub fn confine() -> io::Result<Confined> {
    Ok(Confined::default())
}

#[cfg(target_os = "linux")]
mod linux {
    use std::io;
    use std::mem::size_of;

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

    pub fn limits() -> io::Result<()> {
        for (what, most) in [
            (libc::RLIMIT_AS, MEMORY),
            (libc::RLIMIT_CPU, CPU_SECONDS),
            (libc::RLIMIT_NOFILE, OPEN_FILES),
            (libc::RLIMIT_FSIZE, 0),
            (libc::RLIMIT_CORE, 0),
        ] {
            let mut now = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            // SAFETY: `now` outlives both calls.
            unsafe {
                check(libc::getrlimit(what, &mut now).into())?;
                // Never raised: a lower one set outside (the unit's) stays.
                let most = most.min(now.rlim_max).min(now.rlim_cur);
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

    /// Denies this thread, and what it starts, every right this kernel's Landlock can: all
    /// file rights, TCP, and scopes that end abstract sockets and signals at this process.
    /// Returns Landlock's version, 0 when the kernel has none or it is turned off.
    pub fn landlock() -> io::Result<u8> {
        no_new_privileges()?;
        // SAFETY: this form asks for the version and takes no structure.
        let version = unsafe {
            libc::syscall(
                libc::SYS_landlock_create_ruleset,
                std::ptr::null::<RulesetAttr>(),
                0usize,
                CREATE_RULESET_VERSION,
            )
        };
        if version < 0 {
            let e = io::Error::last_os_error();
            return match e.raw_os_error() {
                Some(libc::ENOSYS | libc::EOPNOTSUPP) => Ok(0),
                _ => Err(e),
            };
        }
        let version = u8::try_from(version).unwrap_or(u8::MAX);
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
            // No rule is added, so nothing is allowed.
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

    // Where `struct seccomp_data` has the number, the architecture, and the low half of the
    // third argument (both architectures are little-endian).
    const NUMBER: u32 = 0;
    const ARCHITECTURE: u32 = 4;
    const THIRD_ARGUMENT: u32 = 16 + 2 * 8;

    fn step(code: u32, k: u32, yes: u8, no: u8) -> sock_filter {
        sock_filter {
            code: code as u16,
            jt: yes,
            jf: no,
            k,
        }
    }

    fn filter() -> Vec<sock_filter> {
        const LOAD: u32 = libc::BPF_LD | libc::BPF_W | libc::BPF_ABS;
        const IF_EQUAL: u32 = libc::BPF_JMP | libc::BPF_JEQ | libc::BPF_K;
        const IF_AT_LEAST: u32 = libc::BPF_JMP | libc::BPF_JGE | libc::BPF_K;
        const IF_ANY_BIT: u32 = libc::BPF_JMP | libc::BPF_JSET | libc::BPF_K;
        const RETURN: u32 = libc::BPF_RET | libc::BPF_K;
        let kill = || step(RETURN, libc::SECCOMP_RET_KILL_PROCESS, 0, 0);
        let allow = || step(RETURN, libc::SECCOMP_RET_ALLOW, 0, 0);

        // A jump skips that many steps; 0 goes on with the next.
        let mut f = vec![
            step(LOAD, ARCHITECTURE, 0, 0),
            step(IF_EQUAL, ARCH, 1, 0),
            kill(),
            step(LOAD, NUMBER, 0, 0),
            step(IF_AT_LEAST, X32, 0, 1),
            kill(),
        ];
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

    /// Kills the process, all its threads, at the first system call that isn't on the list.
    pub fn seccomp() -> io::Result<()> {
        no_new_privileges()?;
        let mut steps = filter();
        let program = sock_fprog {
            len: steps.len() as u16,
            filter: steps.as_mut_ptr(),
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
