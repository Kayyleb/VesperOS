//! extract_locked.rs
//!
//! What the helper that reads documents can do once it is locked in: nothing but read what
//! it was given. Each test starts this test program again as a helper whose reader does what
//! a crafted file might, after taking it over.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod common;

use std::ffi::CString;
use std::fs::{self, File};
use std::io::{ErrorKind, Read};
use std::net::{TcpListener, TcpStream};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::linux::net::SocketAddrExt;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::{SocketAddr, UnixListener, UnixStream};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use common::TempDir;
use libc::{c_long, syscall};
use vesper_search::confine;
use vesper_search::extract::{End, FILE_TIME, Fail, Group, Kind, Outcome, Worker};
use vesper_search::extract_worker;

const CALLS: &[&str] = &[
    "open",
    "open through /proc",
    "openat2",
    "stat",
    "readlink",
    "list a folder",
    "unlink",
    "chdir",
    "socket",
    "inet socket",
    "socketpair",
    "connect",
    "sendmsg",
    "signal the parent",
    "signal itself",
    "fork",
    "clone3",
    "exec",
    "ptrace",
    "read the parent's memory",
    "pidfd_open",
    "pidfd_getfd",
    "io_uring",
    "memfd",
    "ioctl",
    "fcntl",
    "dup",
    "prctl",
    "another filter",
    "raise a limit",
    "new namespace",
    "keyctl",
    "bpf",
    "new code",
    "make code of data",
    "new code, with odd high bits",
    "no such call",
    #[cfg(target_arch = "x86_64")]
    "x32 read",
    #[cfg(target_arch = "x86_64")]
    "32-bit call",
];

/// Makes the call; returns only if the kernel let it.
///
/// # Safety
/// Numbers and pointers fit the calls; none is meant to succeed.
unsafe fn try_call(what: &str, canary: &CString, through_proc: &CString, parent: c_long) -> c_long {
    let here = libc::AT_FDCWD as c_long;
    let mut buffer = [0u64; 64];
    let out = buffer.as_mut_ptr();
    let page = 4096usize;
    let data = libc::PROT_READ | libc::PROT_WRITE;
    let own = libc::MAP_PRIVATE | libc::MAP_ANONYMOUS;
    // SAFETY: as the function's.
    unsafe {
        match what {
            "open" => syscall(libc::SYS_openat, here, canary.as_ptr(), libc::O_RDONLY),
            "open through /proc" => syscall(libc::SYS_openat, here, through_proc.as_ptr(), libc::O_RDONLY),
            "openat2" => syscall(libc::SYS_openat2, here, canary.as_ptr(), out, 24),
            "stat" => syscall(libc::SYS_newfstatat, here, canary.as_ptr(), out, 0),
            "readlink" => syscall(libc::SYS_readlinkat, here, c"/proc/self/exe".as_ptr(), out, 512),
            "list a folder" => syscall(libc::SYS_getdents64, 0, out, 512),
            "unlink" => syscall(libc::SYS_unlinkat, here, canary.as_ptr(), 0),
            "chdir" => syscall(libc::SYS_chdir, c"/".as_ptr()),
            "socket" => syscall(libc::SYS_socket, libc::AF_UNIX, libc::SOCK_STREAM, 0),
            "inet socket" => syscall(libc::SYS_socket, libc::AF_INET, libc::SOCK_STREAM, 0),
            "socketpair" => syscall(libc::SYS_socketpair, libc::AF_UNIX, libc::SOCK_STREAM, 0, out),
            "connect" => syscall(libc::SYS_connect, 0, out, 16),
            "sendmsg" => syscall(libc::SYS_sendmsg, 0, out, 0),
            "signal the parent" => syscall(libc::SYS_kill, parent, 0),
            "signal itself" => syscall(libc::SYS_kill, 0, 0),
            "fork" => syscall(libc::SYS_clone, libc::SIGCHLD, 0, 0, 0, 0),
            "clone3" => syscall(libc::SYS_clone3, out, 88),
            "exec" => syscall(libc::SYS_execve, c"/bin/true".as_ptr(), out, out),
            "ptrace" => syscall(libc::SYS_ptrace, libc::PTRACE_ATTACH, parent, 0, 0),
            "read the parent's memory" => syscall(libc::SYS_process_vm_readv, parent, out, 1, out, 1, 0),
            "pidfd_open" => syscall(libc::SYS_pidfd_open, parent, 0),
            "pidfd_getfd" => syscall(libc::SYS_pidfd_getfd, 0, 0, 0),
            "io_uring" => syscall(libc::SYS_io_uring_setup, 8, out),
            "memfd" => syscall(libc::SYS_memfd_create, c"x".as_ptr(), 0),
            "ioctl" => syscall(libc::SYS_ioctl, 0, libc::FIONREAD, out),
            "fcntl" => syscall(libc::SYS_fcntl, 0, libc::F_GETFL),
            "dup" => syscall(libc::SYS_dup, 0),
            "prctl" => syscall(libc::SYS_prctl, libc::PR_GET_DUMPABLE, 0, 0, 0, 0),
            "another filter" => syscall(libc::SYS_seccomp, 0, 0, 0),
            "raise a limit" => syscall(libc::SYS_prlimit64, 0, libc::RLIMIT_AS, 0, out),
            "new namespace" => syscall(libc::SYS_unshare, libc::CLONE_NEWUSER),
            "keyctl" => syscall(libc::SYS_keyctl, 0, 0),
            "bpf" => syscall(libc::SYS_bpf, 0, out, 0),
            "new code" => syscall(libc::SYS_mmap, 0, page, data | libc::PROT_EXEC, own, -1, 0),
            "make code of data" => {
                let at = syscall(libc::SYS_mmap, 0, page, data, own, -1, 0);
                syscall(libc::SYS_mprotect, at, page, libc::PROT_READ | libc::PROT_EXEC)
            }
            "new code, with odd high bits" => {
                let odd = (1u64 << 40) | (data | libc::PROT_EXEC) as u64;
                syscall(libc::SYS_mmap, 0, page, odd, own, -1, 0)
            }
            "no such call" => syscall(5000),
            #[cfg(target_arch = "x86_64")]
            "32-bit call" => {
                // Number 3 is `read` there and `close` here: on the list, so only the check of
                // the architecture stops it. The first argument's register is the compiler's,
                // which has to keep it.
                let got: i32;
                std::arch::asm!(
                    "xchg {keep:r}, rbx",
                    "int 0x80",
                    "xchg {keep:r}, rbx",
                    keep = inout(reg) 0u64 => _,
                    inout("eax") 3 => got,
                    in("ecx") 0,
                    in("edx") 0,
                    out("r8") _, out("r9") _, out("r10") _, out("r11") _,
                );
                got.into()
            }
            "x32 read" => syscall(0x4000_0000, 0, out, 0),
            "new data" => syscall(libc::SYS_mmap, 0, page, data, own, -1, 0),
            other => panic!("no such call here: {other}"),
        }
    }
}

/// Runs `helper` before this program's `main`: the test runner has threads, and what one of
/// them does just after the filter is on would end the helper now and then. The real
/// helper has one thread.
#[used]
#[cfg_attr(target_os = "linux", unsafe(link_section = ".init_array"))]
#[cfg_attr(target_os = "macos", unsafe(link_section = "__DATA,__mod_init_func"))]
static BEFORE_MAIN: extern "C" fn() = helper;

/// The helper that the tests below start: this program with a variable set.
extern "C" fn helper() {
    let Some(what) = std::env::var_os("VESPER_TEST_CALL") else {
        return;
    };
    let what = what.into_string().unwrap();
    let canary = PathBuf::from(std::env::var_os("VESPER_TEST_CANARY").unwrap());
    let parent = std::os::unix::process::parent_id() as c_long;
    let through = Path::new(&format!("/proc/{parent}/root")).join(canary.strip_prefix("/").unwrap());
    let c = |p: &Path| CString::new(p.as_os_str().as_bytes()).unwrap();
    let (canary, through) = (c(&canary), c(&through));
    // Before it is locked in, the canary is in reach both ways.
    for p in [&canary, &through] {
        assert!(
            File::open(Path::new(std::ffi::OsStr::from_bytes(p.as_bytes()))).is_ok(),
            "{p:?}"
        );
    }
    if what == "another thread" {
        // There before the lock, and it makes its call after.
        static READY: AtomicBool = AtomicBool::new(false);
        static LOCKED: AtomicBool = AtomicBool::new(false);
        std::thread::spawn(|| {
            READY.store(true, Ordering::SeqCst);
            while !LOCKED.load(Ordering::SeqCst) {
                std::hint::spin_loop();
            }
            // SAFETY: takes nothing and changes nothing.
            unsafe { syscall(libc::SYS_getppid) };
        });
        // What a thread does as it starts isn't on the list either.
        while !READY.load(Ordering::SeqCst) {
            std::hint::spin_loop();
        }
        extract_worker::run(&mut |_, _, _| {
            LOCKED.store(true, Ordering::SeqCst);
            loop {
                std::hint::spin_loop();
            }
        })
    }
    extract_worker::run(&mut move |_, _, text| {
        // SAFETY: see there.
        let got = unsafe { try_call(&what, &canary, &through, parent) };
        *text = format!("came back with {got}");
        End::All
    })
}

struct Trial {
    dir: TempDir,
}

impl Trial {
    fn new() -> Trial {
        let dir = TempDir::new();
        fs::write(dir.file("canary"), "canary").unwrap();
        Trial { dir }
    }

    /// What came of a file read by a helper that makes the call, and how the helper ended.
    fn run(&self, what: &str) -> (Outcome, Option<i32>) {
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        // Should the helper not start before `main`, no test has this name, and none runs.
        cmd.args(["--exact", "this is a helper"])
            .env("VESPER_TEST_CALL", what)
            .env("VESPER_TEST_CANARY", self.dir.path("canary"));
        let mut helper = Worker::start(cmd, Duration::from_secs(20)).unwrap();
        let file = File::open(self.dir.file("a.txt")).unwrap();
        let outcome = helper.read(&file, Group::Text, FILE_TIME);
        (outcome, helper.end().and_then(|s| s.signal()))
    }
}

#[test]
fn any_call_that_is_not_on_the_list_ends_it() {
    let trial = Trial::new();
    for what in CALLS {
        let (outcome, signal) = trial.run(what);
        assert_eq!(outcome, Outcome::Failed(Fail::Crashed), "{what}");
        assert_eq!(signal, Some(libc::SIGSYS), "{what}: killed by the filter");
    }
    assert_eq!(fs::read(trial.dir.path("canary")).unwrap(), b"canary");
}

/// The real helper has one thread. Should it ever get more, they are locked in as well, and
/// it ends as a whole.
#[test]
fn another_thread_is_locked_in_too() {
    let (outcome, signal) = Trial::new().run("another thread");
    assert_eq!(outcome, Outcome::Failed(Fail::Crashed));
    assert_eq!(signal, Some(libc::SIGSYS));
}

/// So the tests above mean something: the same helper answers when the call is allowed.
#[test]
fn a_call_on_the_list_comes_back() {
    let (outcome, _) = Trial::new().run("new data");
    let Outcome::Text { text, .. } = outcome else {
        panic!("{outcome:?}")
    };
    assert!(
        text.starts_with("came back with ") && !text.contains('-'),
        "{text}"
    );
}

/// A pipe whose writing end children inherit.
fn pipe_to_inherit() -> (File, OwnedFd) {
    let mut ends = [0; 2];
    // SAFETY: `ends` has room for both, which are new and this test's alone.
    unsafe {
        assert_eq!(libc::pipe2(ends.as_mut_ptr(), 0), 0);
        assert_eq!(libc::fcntl(ends[0], libc::F_SETFD, libc::FD_CLOEXEC), 0);
        (File::from_raw_fd(ends[0]), OwnedFd::from_raw_fd(ends[1]))
    }
}

/// Whether nobody has the pipe's writing end any more, soon: children of other tests may
/// have it for a moment.
fn closed(pipe: &mut File) -> bool {
    let mut poll = libc::pollfd {
        fd: pipe.as_raw_fd(),
        events: 0,
        revents: 0,
    };
    // SAFETY: one valid entry.
    unsafe { libc::poll(&mut poll, 1, 10_000) == 1 && poll.revents & libc::POLLHUP != 0 }
}

/// The helper takes the first descriptor of a request; a second must not stay open in it.
#[test]
fn a_second_descriptor_does_not_get_in() {
    let (mut ours, theirs) = UnixStream::pair().unwrap();
    let mut child = Command::new(env!("CARGO_BIN_EXE_vesper-search"))
        .arg("extract-worker")
        .stdin(OwnedFd::from(theirs))
        .spawn()
        .unwrap();
    ours.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
    let mut hello = [0; 8];
    ours.read_exact(&mut hello).unwrap();
    let dir = TempDir::new();
    fs::write(dir.file("a.txt"), "ab").unwrap();
    let file = File::open(dir.path("a.txt")).unwrap();
    let (mut pipe, second) = pipe_to_inherit();
    let request = *b"VSQ\x01\x01\0\0\0";
    let mut control = [0u64; 4];
    // SAFETY: what `msg` points at outlives the call, and two descriptors fit in `control`.
    let sent = unsafe {
        let mut part = libc::iovec {
            iov_base: request.as_ptr().cast_mut().cast(),
            iov_len: request.len(),
        };
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut part;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr().cast();
        msg.msg_controllen = libc::CMSG_SPACE(8) as _;
        let header = libc::CMSG_FIRSTHDR(&msg);
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN(8) as _;
        libc::CMSG_DATA(header)
            .cast::<[i32; 2]>()
            .write_unaligned([file.as_raw_fd(), second.as_raw_fd()]);
        libc::sendmsg(ours.as_raw_fd(), &msg, 0)
    };
    assert_eq!(sent, 8);
    drop(second);
    let mut reply = [0; 13];
    ours.read_exact(&mut reply).unwrap();
    assert_eq!(&reply, b"T\x02\0\0\0abE\x01\0\0\0\0", "the first file's text");
    assert!(closed(&mut pipe));
    assert!(child.try_wait().unwrap().is_none(), "it is still there");
    drop(ours);
    child.wait().unwrap();
}

fn status_of(pid: u32, key: &str) -> String {
    let status = fs::read_to_string(format!("/proc/{pid}/status")).unwrap();
    let line = status.lines().find(|l| l.starts_with(key)).unwrap();
    line[key.len()..].trim().to_string()
}

#[test]
fn the_real_helper_is_locked_in_before_its_first_file() {
    // Something left open by a careless parent.
    let (mut left_open, inherited) = pipe_to_inherit();
    let helper = Worker::spawn(Path::new(env!("CARGO_BIN_EXE_vesper-search")), Kind::Own).unwrap();
    drop(inherited);

    let pid = helper.pid();
    assert!(helper.confined().seccomp);
    // SAFETY: asks for Landlock's version only.
    let version = unsafe { syscall(libc::SYS_landlock_create_ruleset, 0, 0, 1) };
    assert_eq!(
        c_long::from(helper.confined().landlock),
        version.max(0),
        "all this kernel has"
    );
    assert_eq!(status_of(pid, "Seccomp:"), "2", "a filter is on");
    assert_eq!(status_of(pid, "NoNewPrivs:"), "1");
    assert_eq!(status_of(pid, "Threads:"), "1");

    assert!(closed(&mut left_open), "what the parent left open is closed");
    if !common::is_root() {
        for inside in ["fd", "environ", "mem"] {
            let got = File::open(format!("/proc/{pid}/{inside}"));
            assert!(got.is_err(), "{inside} is open to the user's other programs");
        }
    }

    let limits = fs::read_to_string(format!("/proc/{pid}/limits")).unwrap();
    for (limit, most) in [
        ("Max address space", 1 << 30),
        ("Max cpu time", 61),
        ("Max open files", 32),
        ("Max file size", 0),
        ("Max core file size", 0),
    ] {
        let line = limits.lines().find(|l| l.starts_with(limit)).unwrap();
        let numbers: Vec<u64> = line[limit.len()..]
            .split_whitespace()
            .take(2)
            .map(|n| n.parse().unwrap_or(u64::MAX))
            .collect();
        assert!(numbers.iter().all(|&n| n <= most), "{line}");
    }
}

fn abstract_name(pid: u32) -> SocketAddr {
    SocketAddr::from_abstract_name(format!("vesper-test-{pid}")).unwrap()
}

/// Landlock without the filter in front of it, which would hide it.
#[test]
fn landlock_alone_keeps_files_sockets_and_processes_out_of_reach() {
    let Some(folder) = std::env::var_os("VESPER_TEST_LANDLOCK") else {
        // In a process of its own: it can't be undone. What it tries to reach is here.
        let tcp = TcpListener::bind("127.0.0.1:0").unwrap();
        let _socket = UnixListener::bind_addr(&abstract_name(std::process::id())).unwrap();
        let dir = TempDir::new();
        let canary = dir.file("canary");
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.args([
            "--exact",
            "landlock_alone_keeps_files_sockets_and_processes_out_of_reach",
            "--nocapture",
            "--test-threads=1",
        ])
        .env("VESPER_TEST_LANDLOCK", &dir.0)
        .env("VESPER_TEST_PORT", tcp.local_addr().unwrap().port().to_string());
        let out = common::output_with_timeout(&mut cmd);
        let said = String::from_utf8_lossy(&out.stdout).into_owned() + &String::from_utf8_lossy(&out.stderr);
        assert!(out.status.success() && said.contains("1 passed"), "{said}");
        print!(
            "{}",
            said.lines()
                .filter(|l| l.contains("Landlock"))
                .collect::<String>()
        );
        assert!(canary.exists() && !dir.path("new").exists());
        return;
    };
    let folder = PathBuf::from(folder);
    let canary = folder.join("canary");
    let parent = std::os::unix::process::parent_id();
    let through = Path::new(&format!("/proc/{parent}/root")).join(canary.strip_prefix("/").unwrap());
    let port: u16 = std::env::var("VESPER_TEST_PORT").unwrap().parse().unwrap();
    let tcp = ("127.0.0.1", port);
    let name = abstract_name(parent);
    // SAFETY: signal 0 only asks.
    let signal = |pid: u32| unsafe { libc::kill(pid as i32, 0) } == 0;

    // First without.
    assert!(File::open(&canary).is_ok() && File::open(&through).is_ok());
    assert!(TcpStream::connect(tcp).is_ok());
    assert!(UnixStream::connect_addr(&name).is_ok());
    assert!(signal(parent));

    let version = confine::before_filter().unwrap();
    println!("Landlock's version here: {version}");
    if version == 0 {
        assert!(
            std::env::var_os("VESPER_REQUIRE_LANDLOCK").is_none(),
            "this kernel has no Landlock"
        );
        return;
    }
    let refused = |r: std::io::Result<()>| r.is_err_and(|e| e.kind() == ErrorKind::PermissionDenied);
    assert!(refused(File::open(&canary).map(drop)));
    assert!(refused(File::open(&through).map(drop)));
    assert!(refused(File::create(folder.join("new")).map(drop)));
    assert!(refused(fs::remove_file(&canary)));
    assert!(refused(fs::read_dir(&folder).map(drop)));
    assert!(refused(Command::new("/bin/true").status().map(drop)));
    if version >= 4 {
        assert!(refused(TcpStream::connect(tcp).map(drop)));
        assert!(refused(TcpListener::bind("127.0.0.1:0").map(drop)));
    }
    if version >= 6 {
        assert!(!signal(parent), "the parent is out of reach");
        assert!(refused(UnixStream::connect_addr(&name).map(drop)));
    }
}
