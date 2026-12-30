//! pdf.rs
//!
//! PDFs: what comes back for normal, scanned, locked, cut-off and very long ones from the real
//! helper and the real `pdftotext`, and what a `pdftotext` that a crafted file took over could do.
//! For that, the helper starts this test program in its place.
//!
//! Author: Kayyleb
//! Created: 2026-12-28
//! License: GPL-3.0-or-later

mod common;
#[cfg(target_os = "linux")]
#[path = "common/pdf.rs"]
mod made;

use vesper_search::extract::{Group, Kind};
use vesper_search::pdf::{MAX_PAGES, tidy};

// What pdftotext wrote, tidied up

#[test]
fn words_have_one_space_between_them_and_lines_one_end() {
    let said = "  A   title \n\n\n  two\u{a0}words\tand more\n\x0Cpage two\n\x0C";
    let (text, whole) = tidy(said.as_bytes(), false);
    assert_eq!(text, "A title\ntwo words and more\npage two");
    assert!(whole);
    assert_eq!(tidy(b"\x0C", false), (String::new(), true), "a scan");
    assert_eq!(tidy(b"", false), (String::new(), true));
}

#[test]
fn a_text_that_goes_on_is_not_the_whole() {
    let (text, whole) = tidy("caf\u{e9}".as_bytes().split_last().unwrap().1, true);
    assert_eq!((text.as_str(), whole), ("caf", false), "no half letter");
    let pages = |n: usize| "x\n\x0C".repeat(n);
    assert!(tidy(pages(MAX_PAGES - 1).as_bytes(), false).1);
    assert!(!tidy(pages(MAX_PAGES).as_bytes(), false).1, "there may be more");
}

#[test]
fn a_pdf_has_a_helper_of_its_own() {
    for group in Group::ALL {
        let kind = if group == Group::Pdf { Kind::Pdf } else { Kind::Own };
        assert_eq!(group.kind(), kind, "{group:?}");
    }
    assert!(Group::Pdf.is_last(), "one file for each");
    assert_ne!(Kind::Own.command(), Kind::Pdf.command());
}

#[cfg(target_os = "linux")]
mod real {
    use std::fs::{self, File};
    use std::net::{TcpListener, TcpStream};
    use std::os::unix::net::{UnixDatagram, UnixListener, UnixStream};
    use std::os::unix::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::time::{Duration, Instant};

    use libc::{c_long, syscall};
    use vesper_search::extract::{FILE_TIME, Fail, Group, Helpers, Kind, Outcome, Skip, Worker};
    use vesper_search::{extract_worker, pdf};

    use crate::common::TempDir;
    use crate::made::{file_of, pages, stream};

    const PROGRAM: &str = env!("CARGO_BIN_EXE_vesper-search");

    /// Whether the tests can run here. In CI they must.
    fn possible() -> bool {
        let possible = pdf::is_possible();
        assert!(
            possible || std::env::var_os("VESPER_REQUIRE_LANDLOCK").is_none(),
            "no pdftotext, or a kernel without Landlock"
        );
        possible
    }

    fn scan() -> Vec<u8> {
        file_of(
            &[
                b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
                b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>".to_vec(),
                b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents 4 0 R \
                  /Resources << /XObject << /I 5 0 R >> >> >>"
                    .to_vec(),
                stream("", b"600 0 0 800 0 0 cm /I Do"),
                stream(
                    "/Type /XObject /Subtype /Image /Width 64 /Height 64 /ColorSpace /DeviceGray /BitsPerComponent 8",
                    &[200; 64 * 64],
                ),
            ],
            "",
        )
    }

    fn read_by(mut helper: Worker, bytes: &[u8], time: Duration) -> Outcome {
        let dir = TempDir::new();
        fs::write(dir.path("a.pdf"), bytes).unwrap();
        helper.read(&File::open(dir.path("a.pdf")).unwrap(), Group::Pdf, time)
    }

    fn read(bytes: &[u8]) -> Outcome {
        read_by(
            Worker::spawn(Path::new(PROGRAM), Kind::Pdf).unwrap(),
            bytes,
            FILE_TIME,
        )
    }

    fn all(text: &str) -> Outcome {
        Outcome::Text {
            text: text.to_string(),
            partial: false,
        }
    }

    #[test]
    fn a_normal_pdf_comes_back_as_text() {
        if possible() {
            let got = read(&pages(&["An okapi\nin the rain", "Page two"], ""));
            assert_eq!(got, all("An okapi\nin the rain\nPage two"));
        }
    }

    #[test]
    fn a_scanned_pdf_has_no_text() {
        if possible() {
            assert_eq!(read(&scan()), all(""));
        }
    }

    #[test]
    fn a_damaged_or_false_pdf_is_skipped_and_a_password_is_known() {
        if !possible() {
            return;
        }
        let zeros = "0".repeat(64);
        let locked = format!(
            "/ID [<00> <00>] /Encrypt << /Filter /Standard /V 1 /R 2 /P -4 /O <{zeros}> /U <{zeros}> >>"
        );
        let normal = pages(&["An okapi"], "");
        let locked = pages(&["An okapi"], &locked);
        assert_eq!(read(&locked), Outcome::Skipped(Skip::Locked));
        for (what, bytes) in [
            ("cut off in its first page", normal[..200].to_vec()),
            ("no PDF", b"An okapi, just called a PDF".to_vec()),
            ("empty", Vec::new()),
        ] {
            assert_eq!(read(&bytes), Outcome::Skipped(Skip::Binary), "{what}");
        }
    }

    /// Without its last lines, which say where its table is, what is there is still found.
    #[test]
    fn a_pdf_that_lost_only_its_end_is_still_read() {
        if possible() {
            let whole = pages(&["An okapi"], "");
            let end = whole.windows(9).rposition(|w| w == b"startxref").unwrap();
            assert_eq!(read(&whole[..end]), all("An okapi"));
        }
    }

    #[test]
    fn of_a_very_long_pdf_the_first_pages_are_read() {
        if !possible() {
            return;
        }
        let texts: Vec<String> = (1..=MAX + 5).map(|n| format!("leaf{n}")).collect();
        let texts: Vec<&str> = texts.iter().map(String::as_str).collect();
        const MAX: usize = pdf::MAX_PAGES;
        let Outcome::Text { text, partial } = read(&pages(&texts, "")) else {
            panic!("not read")
        };
        assert!(partial);
        assert!(
            text.ends_with(&format!("leaf{MAX}")),
            "{}",
            &text[text.len() - 30..]
        );
    }

    #[test]
    fn secrets_in_a_pdf_keep_its_text_back() {
        if !possible() {
            return;
        }
        let key = ["-----BEGIN ", "PRIVATE KEY-----"].concat();
        for text in [key.as_str(), "Site User name Password Note\nbank okapi hunter2 -"] {
            assert_eq!(
                read(&pages(&[text], "")),
                Outcome::Skipped(Skip::Secret),
                "{text}"
            );
        }
        let prose = "The user forgot the password again";
        assert_eq!(read(&pages(&[prose], "")), all(prose));
    }

    /// From the file to the result: found by its words, which are shown.
    #[test]
    fn a_pdf_is_found_by_what_it_says() {
        if !possible() || !Path::new("/usr/share/mime/globs2").exists() {
            return;
        }
        let dir = TempDir::new();
        fs::create_dir(dir.path("home")).unwrap();
        fs::write(dir.path("home/a.pdf"), pages(&["An okapi in the rain"], "")).unwrap();
        fs::write(dir.path("home/scan.pdf"), scan()).unwrap();
        let run = |args: &[&str]| {
            let db = dir.path("state/index.sqlite");
            let mut command = dir.command();
            command.args([args[0], "--db"]).arg(db).args(&args[1..]);
            let out = crate::common::output_with_timeout(&mut command);
            assert!(out.status.success(), "{out:?}");
            String::from_utf8(out.stdout).unwrap() + &String::from_utf8(out.stderr).unwrap()
        };
        let home = dir.path("home");
        let said = run(&["index", "--content", home.to_str().unwrap()]);
        assert!(said.contains("read 2 documents (0 in part)"), "{said}");
        let found = run(&["query", "okapi"]);
        assert!(
            found.contains("a.pdf") && found.contains("An okapi in the rain"),
            "{found}"
        );
    }

    /// Each kind of helper reads its own files only.
    #[test]
    fn a_helper_does_not_read_the_other_kinds_files() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        fs::write(dir.path("a"), "text").unwrap();
        let file = File::open(dir.path("a")).unwrap();
        for (kind, group) in [
            (Kind::Own, Group::Pdf),
            (Kind::Pdf, Group::Text),
            (Kind::Pdf, Group::Office),
            (Kind::Pdf, Group::Html),
        ] {
            let got = Worker::spawn(Path::new(PROGRAM), kind)
                .unwrap()
                .read(&file, group, FILE_TIME);
            assert_eq!(got, Outcome::Skipped(Skip::Unknown), "{kind:?} {group:?}");
        }
    }

    // A pdftotext that was taken over

    /// This program is started twice: as the helper, with a variable set, and by that as
    /// `pdftotext`. The file's content says what to do then, as a crafted one would.
    #[used]
    #[unsafe(link_section = ".init_array")]
    static BEFORE_MAIN: extern "C" fn() = before_main;

    extern "C" fn before_main() {
        if std::env::var_os("VESPER_TEST_NO_LANDLOCK").is_some() {
            // SAFETY: there is one thread.
            unsafe { take_landlock_away() };
            print!("possible: {}. ", pdf::is_possible());
            let error = vesper_search::confine::confine_but(Path::new(pdf::PROGRAM)).err();
            println!("{error:?}");
            std::process::exit(0);
        }
        if std::env::var_os("VESPER_TEST_PDF_HELPER").is_some() {
            extract_worker::run_pdf(&std::env::current_exe().unwrap());
        }
        if std::env::args().nth(1).is_some_and(|a| a == "-enc") {
            let orders = std::io::read_to_string(std::io::stdin()).unwrap();
            let mut orders = orders.split('\n');
            let what = orders.next().unwrap();
            let rest: Vec<&str> = orders.collect();
            print!("{}", taken_over(what, &rest));
            use std::io::Write;
            std::io::stdout().flush().unwrap();
            // SAFETY: ends the process.
            unsafe { libc::_exit(0) };
        }
    }

    /// Has the kernel say that it has no Landlock, as an older one would.
    ///
    /// # Safety
    /// Changes what this whole process can do.
    unsafe fn take_landlock_away() {
        let step = |code: u32, k: u32, jt: u8, jf: u8| libc::sock_filter {
            code: code as u16,
            jt,
            jf,
            k,
        };
        let steps = [
            // The call's number.
            step(libc::BPF_LD | libc::BPF_W | libc::BPF_ABS, 0, 0, 0),
            step(
                libc::BPF_JMP | libc::BPF_JEQ | libc::BPF_K,
                libc::SYS_landlock_create_ruleset as u32,
                0,
                1,
            ),
            step(
                libc::BPF_RET | libc::BPF_K,
                libc::SECCOMP_RET_ERRNO | libc::ENOSYS as u32,
                0,
                0,
            ),
            step(libc::BPF_RET | libc::BPF_K, libc::SECCOMP_RET_ALLOW, 0, 0),
        ];
        let program = libc::sock_fprog {
            len: steps.len() as u16,
            filter: steps.as_ptr().cast_mut(),
        };
        // SAFETY: `steps` outlives the calls.
        unsafe {
            assert_eq!(libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0), 0);
            let got = libc::prctl(
                libc::PR_SET_SECCOMP,
                libc::SECCOMP_MODE_FILTER,
                &raw const program,
            );
            assert_eq!(got, 0);
        }
    }

    #[test]
    fn a_kernel_without_landlock_reads_no_pdf() {
        if !possible() {
            return;
        }
        let mut command = Command::new(std::env::current_exe().unwrap());
        command
            .args(["--exact", "this is a helper"])
            .env("VESPER_TEST_NO_LANDLOCK", "1");
        let out = crate::common::output_with_timeout(&mut command);
        let said = String::from_utf8_lossy(&out.stdout);
        assert!(
            said.starts_with("possible: false. Some(") && said.contains("no Landlock"),
            "{out:?}"
        );
    }

    fn fake() -> Worker {
        let mut command = Command::new(std::env::current_exe().unwrap());
        // Should it not start before `main`, no test has this name, and none runs.
        command
            .args(["--exact", "this is a helper"])
            .env("VESPER_TEST_PDF_HELPER", "1");
        Worker::start(command, Duration::from_secs(20)).unwrap()
    }

    fn taken_over(what: &str, rest: &[&str]) -> String {
        let said = |r: std::io::Result<()>| match r {
            Ok(()) => "done".to_string(),
            Err(e) => format!("{:?}", e.kind()),
        };
        match what {
            "reach" => {
                let [canary, folder, socket, port] = rest else {
                    panic!()
                };
                let port: u16 = port.parse().unwrap();
                [
                    said(File::open(canary).map(drop)),
                    said(fs::write(canary, "x")),
                    said(File::create(format!("{folder}/new")).map(drop)),
                    said(fs::remove_file(canary)),
                    said(fs::read_dir(folder).map(drop)),
                    said(fs::read_dir("/").map(drop)),
                    said(File::open("/etc/passwd").map(drop)),
                    said(File::open("/proc/self/environ").map(drop)),
                    // Its own input, opened again to write to it.
                    said(
                        fs::OpenOptions::new()
                            .write(true)
                            .open("/proc/self/fd/0")
                            .map(drop),
                    ),
                    said(Err(Command::new("/bin/true").exec())),
                    // What it may read, it may not change (as root, that is Landlock's doing alone).
                    said(
                        fs::OpenOptions::new()
                            .write(true)
                            .open("/etc/ld.so.cache")
                            .map(drop),
                    ),
                    // So the rest means something.
                    said(File::open("/etc/ld.so.cache").map(drop)),
                    said(fs::read_dir("/usr/lib").map(drop)),
                ]
                .into_iter()
                .chain([socket.len().min(1).to_string(), (port > 0).to_string()])
                .collect::<Vec<_>>()
                .join(" ")
            }
            "socket" => said(UnixStream::connect(rest[0]).map(drop)),
            "tcp" => said(TcpStream::connect(("127.0.0.1", rest[0].parse().unwrap())).map(drop)),
            // What the kernel says to these, as numbers of errors.
            "answers" => {
                let mut flags: libc::c_long = 0;
                let mut lock = libc::flock {
                    l_type: libc::F_RDLCK as _,
                    l_whence: 0,
                    l_start: 0,
                    l_len: 0,
                    l_pid: 0,
                };
                // SAFETY: what is pointed at outlives the calls.
                let got = unsafe {
                    let error = |r: i32| if r < 0 { *libc::__errno_location() } else { 0 };
                    [
                        error(libc::ioctl(0, libc::FS_IOC_GETFLAGS, &raw mut flags)),
                        error(libc::ioctl(0, libc::FS_IOC_SETFLAGS, &raw mut flags)),
                        error(libc::fcntl(0, libc::F_SETLK, &raw mut lock)),
                        error(libc::fcntl(0, libc::F_SETLEASE, libc::F_RDLCK)),
                        error(libc::fcntl(0, libc::F_SETOWN, 1)),
                    ]
                };
                // And this works, as the list says.
                // SAFETY: takes numbers only.
                let copy = unsafe { libc::fcntl(0, libc::F_DUPFD_CLOEXEC, 10) };
                let thread = std::thread::spawn(|| 7).join().unwrap();
                format!("{got:?} {copy} {thread}")
            }
            "a datagram" => {
                let (ours, _theirs) = UnixDatagram::pair().unwrap();
                said(ours.send_to(b"forged", rest[0]).map(drop))
            }
            "call" => {
                // SAFETY: nothing is asked for, and it isn't meant to get that far.
                let got = unsafe { syscall(rest[0].parse().unwrap(), 0, 0, 0, 0, 0, 0) };
                format!("came back with {got}")
            }
            "what it has" => {
                let open: Vec<i32> = (0..1024)
                    // SAFETY: asks for a descriptor's flags.
                    .filter(|&fd| unsafe { libc::fcntl(fd, libc::F_GETFD) } >= 0)
                    .collect();
                let mut core = libc::rlimit {
                    rlim_cur: 9,
                    rlim_max: 9,
                };
                // SAFETY: `core` outlives the call.
                unsafe { libc::getrlimit(libc::RLIMIT_CORE, &raw mut core) };
                format!(
                    "{open:?} {:?} {} {}",
                    std::env::vars_os().count(),
                    core.rlim_cur,
                    core.rlim_max
                )
            }
            "spin" => loop {
                std::hint::spin_loop();
            },
            "endless" => loop {
                println!("okapi okapi okapi okapi");
            },
            "abort" => std::process::abort(),
            "half" => {
                print!("An okapi");
                use std::io::Write;
                std::io::stdout().flush().unwrap();
                // SAFETY: ends the process.
                unsafe { libc::_exit(3) }
            }
            call => {
                // SAFETY: numbers and pointers fit the calls; none is meant to succeed.
                let got = unsafe { forbidden(call) };
                format!("came back with {got}")
            }
        }
    }

    /// Every call that ends it, whatever it asks. Written out here once more, so that one that goes
    /// missing from the filter is noticed.
    const ENDED_FOR: &[libc::c_long] = &[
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
        // fchmodat2, which `libc` has no name for on every computer.
        452,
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
        libc::SYS_socketpair,
        libc::SYS_flock,
        libc::SYS_inotify_init1,
        libc::SYS_inotify_add_watch,
        libc::SYS_fanotify_init,
        libc::SYS_fanotify_mark,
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
        #[cfg(target_arch = "x86_64")]
        libc::SYS_inotify_init,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_fork,
        #[cfg(target_arch = "x86_64")]
        libc::SYS_vfork,
    ];

    const CALLS: &[&str] = &[
        "make a socket",
        "ptrace",
        "read another's memory",
        "pidfd_open",
        "signal",
        "shared memory",
        "message queue",
        "io_uring",
        "memfd",
        "bpf",
        "keyctl",
        "namespace",
        "namespace with clone",
        "mount",
        "open by handle",
        "another process",
        "lock its input",
        "outlive its helper",
        "make a file everybody's",
        "make its input everybody's",
        "change an owner",
        "change a date",
        "mark a file",
        "limit another program",
        "slow another program",
        "pin another program",
    ];

    unsafe fn forbidden(call: &str) -> c_long {
        let mut buffer = [0u64; 64];
        let out = buffer.as_mut_ptr();
        // SAFETY: as the caller's.
        unsafe {
            match call {
                "make a socket" => syscall(libc::SYS_socket, libc::AF_UNIX, libc::SOCK_STREAM, 0),
                "ptrace" => syscall(libc::SYS_ptrace, libc::PTRACE_ATTACH, 1, 0, 0),
                "read another's memory" => syscall(libc::SYS_process_vm_readv, 1, out, 1, out, 1, 0),
                "pidfd_open" => syscall(libc::SYS_pidfd_open, 1, 0),
                "signal" => syscall(libc::SYS_kill, 1, 0),
                "shared memory" => syscall(libc::SYS_shmget, 0, 4096, 0o600),
                "message queue" => syscall(libc::SYS_mq_open, c"/x".as_ptr(), 0),
                "io_uring" => syscall(libc::SYS_io_uring_setup, 8, out),
                "memfd" => syscall(libc::SYS_memfd_create, c"x".as_ptr(), 0),
                "bpf" => syscall(libc::SYS_bpf, 0, out, 0),
                "keyctl" => syscall(libc::SYS_keyctl, 0, 0),
                "namespace" => syscall(libc::SYS_unshare, libc::CLONE_NEWUSER),
                "namespace with clone" => {
                    syscall(libc::SYS_clone, libc::CLONE_NEWUSER | libc::SIGCHLD, 0, 0, 0, 0)
                }
                "mount" => syscall(libc::SYS_mount, 0, c"/".as_ptr(), 0, 0, 0),
                "make a file everybody's" => {
                    syscall(libc::SYS_fchmodat, libc::AT_FDCWD, c"/x".as_ptr(), 0o777)
                }
                "make its input everybody's" => syscall(libc::SYS_fchmod, 0, 0o600),
                "change an owner" => syscall(libc::SYS_fchown, 0, -1, -1),
                "change a date" => syscall(libc::SYS_utimensat, 0, 0, 0, 0),
                "mark a file" => syscall(libc::SYS_fsetxattr, 0, c"user.x".as_ptr(), 0, 0, 0),
                "limit another program" => {
                    syscall(libc::SYS_prlimit64, libc::getppid(), libc::RLIMIT_CPU, 0, out)
                }
                "slow another program" => syscall(libc::SYS_setpriority, libc::PRIO_PROCESS, 0, 19),
                "pin another program" => syscall(libc::SYS_sched_setaffinity, 0, 0, out),
                "another process" => syscall(libc::SYS_clone, libc::SIGCHLD, 0, 0, 0, 0),
                "outlive its helper" => syscall(libc::SYS_prctl, libc::PR_SET_PDEATHSIG, 0),
                "lock its input" => syscall(libc::SYS_flock, 0, libc::LOCK_SH),
                "open by handle" => syscall(libc::SYS_open_by_handle_at, 0, out, 0),
                // Not refused with a kill: told that there is none.
                "clone3" | "a later call" => {
                    let number = if call == "clone3" { libc::SYS_clone3 } else { 463 };
                    let r = syscall(number, out, 88);
                    assert_eq!(r, -1);
                    c_long::from(*libc::__errno_location())
                }
                _ => panic!("{call}?"),
            }
        }
    }

    fn text_of(outcome: Outcome) -> String {
        match outcome {
            Outcome::Text { text, .. } => text,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_taken_over_pdftotext_reaches_no_file_of_the_users() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        let canary: PathBuf = dir.path("canary");
        fs::write(&canary, "canary").unwrap();
        let orders = format!("reach\n{}\n{}\nx\n1", canary.display(), dir.0.display());
        let got = text_of(read_by(fake(), orders.as_bytes(), FILE_TIME));
        let refused = ["PermissionDenied"; 11].join(" ");
        assert_eq!(got, format!("{refused} done done 1 true"));
        assert_eq!(fs::read(&canary).unwrap(), b"canary");
        assert!(!dir.path("new").exists());
    }

    #[test]
    fn a_taken_over_pdftotext_makes_no_connection_and_no_forbidden_call() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        let _unix = UnixListener::bind(dir.path("s")).unwrap();
        let tcp = TcpListener::bind("127.0.0.1:0").unwrap();
        let socket = format!("socket\n{}", dir.path("s").display());
        let tcp = format!("tcp\n{}", tcp.local_addr().unwrap().port());
        for orders in CALLS.iter().copied().chain([socket.as_str(), tcp.as_str()]) {
            let got = read_by(fake(), orders.as_bytes(), FILE_TIME);
            assert_eq!(got, Outcome::Failed(Fail::Crashed), "{orders}");
        }
        // Each one on the lists, and none that is only there.
        assert_eq!(vesper_search::confine::refused().count(), ENDED_FOR.len());
        for number in ENDED_FOR {
            let got = read_by(fake(), format!("call\n{number}").as_bytes(), FILE_TIME);
            assert_eq!(got, Outcome::Failed(Fail::Crashed), "call {number}");
        }
        // So that means something: these are answered, but do nothing.
        for call in ["clone3", "a later call"] {
            let got = text_of(read_by(fake(), call.as_bytes(), FILE_TIME));
            assert_eq!(got, format!("came back with {}", libc::ENOSYS), "{call}");
        }
    }

    /// A pair of sockets can send to any other that has a name: the journal's, or a program's.
    #[test]
    fn a_taken_over_pdftotext_sends_nothing_to_another_program() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        let listener = UnixDatagram::bind(dir.path("s")).unwrap();
        listener.set_nonblocking(true).unwrap();
        // It would arrive.
        let (ours, _theirs) = UnixDatagram::pair().unwrap();
        ours.send_to(b"x", dir.path("s")).unwrap();
        assert_eq!(listener.recv(&mut [0; 8]).unwrap(), 1);
        let orders = format!("a datagram\n{}", dir.path("s").display());
        let got = read_by(fake(), orders.as_bytes(), FILE_TIME);
        assert_eq!(got, Outcome::Failed(Fail::Crashed));
        let kind = listener.recv(&mut [0; 8]).unwrap_err().kind();
        assert_eq!(kind, std::io::ErrorKind::WouldBlock);
    }

    /// The user's file stays as it is, with no marks and no locks, though it is open.
    #[test]
    fn a_taken_over_pdftotext_can_not_mark_or_lock_its_input() {
        if possible() {
            let got = text_of(read_by(fake(), b"answers", FILE_TIME));
            let (no, not_it) = (libc::EPERM, libc::ENOTTY);
            assert_eq!(got, format!("[{not_it}, {not_it}, {no}, {no}, {no}] 10 7"));
        }
    }

    #[test]
    fn pdftotext_gets_the_file_and_nothing_else() {
        if possible() {
            let got = text_of(read_by(fake(), b"what it has", FILE_TIME));
            // 1, unless whoever runs this may not even have that (`sudo`).
            let mut core = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            // SAFETY: `core` outlives the call.
            unsafe { libc::getrlimit(libc::RLIMIT_CORE, &raw mut core) };
            let core = core.rlim_max.min(1);
            assert_eq!(
                got,
                format!("[0, 1, 2] 0 {core} {core}"),
                "descriptors, variables, dumps"
            );
        }
    }

    /// How many programs with this file as their input there still are.
    fn left(file: &Path) -> usize {
        let inputs = fs::read_dir("/proc").unwrap().flatten();
        let inputs = inputs.filter_map(|p| fs::read_link(p.path().join("fd/0")).ok());
        inputs.filter(|input| input == file).count()
    }

    #[test]
    fn a_pdf_that_takes_too_long_is_stopped_once_and_pdftotext_with_it() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        let path = fs::canonicalize(&dir.0).unwrap().join("a.pdf");
        fs::write(&path, "spin").unwrap();
        let mut started = 0;
        let begun = Instant::now();
        let outcome = {
            let mut helpers = Helpers::new(|kind| {
                assert_eq!(kind, Kind::Pdf);
                started += 1;
                Ok(fake())
            })
            .with_time(Duration::from_secs(2));
            helpers.read(&File::open(&path).unwrap(), Group::Pdf).unwrap()
        };
        assert_eq!(outcome, Outcome::Failed(Fail::Timeout));
        assert!(begun.elapsed() < Duration::from_secs(10));
        assert_eq!(started, 1, "the file is to blame, not a busy computer");
        let until = Instant::now() + Duration::from_secs(5);
        while left(&path) > 0 {
            assert!(Instant::now() < until, "pdftotext is still there");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn a_pdftotext_that_breaks_or_never_ends_does_no_harm() {
        if !possible() {
            return;
        }
        assert_eq!(
            read_by(fake(), b"abort", FILE_TIME),
            Outcome::Failed(Fail::Crashed)
        );
        let Outcome::Text { text, partial } = read_by(fake(), b"endless", FILE_TIME) else {
            panic!("not read")
        };
        assert!(partial && text.starts_with("okapi okapi") && text.len() <= 1 << 20);
        let half = Outcome::Text {
            text: "An okapi".to_string(),
            partial: true,
        };
        assert_eq!(read_by(fake(), b"half", FILE_TIME), half);
    }

    /// A helper for PDFs is new for each, and leaves the one for other files alone.
    #[test]
    fn a_pdf_does_not_use_up_the_other_helper() {
        if !possible() {
            return;
        }
        let dir = TempDir::new();
        fs::write(dir.path("a.txt"), "text").unwrap();
        fs::write(dir.path("a.pdf"), pages(&["An okapi"], "")).unwrap();
        let mut kinds = Vec::new();
        {
            let mut helpers = Helpers::new(|kind| {
                kinds.push(kind);
                Worker::spawn(Path::new(PROGRAM), kind)
            });
            for (name, group, text) in [
                ("a.txt", Group::Text, "text"),
                ("a.pdf", Group::Pdf, "An okapi"),
                ("a.txt", Group::Text, "text"),
                ("a.pdf", Group::Pdf, "An okapi"),
            ] {
                let file = File::open(dir.path(name)).unwrap();
                assert_eq!(helpers.read(&file, group).unwrap(), all(text), "{name}");
            }
        }
        assert_eq!(kinds, [Kind::Own, Kind::Pdf, Kind::Pdf]);
    }
}
