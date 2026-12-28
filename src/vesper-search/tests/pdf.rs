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
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::time::{Duration, Instant};

    use libc::{c_long, syscall};
    use vesper_search::extract::{FILE_TIME, Fail, Group, Helpers, Kind, Outcome, Skip, Worker};
    use vesper_search::{extract_worker, pdf};

    use crate::common::TempDir;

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

    // PDFs, written by hand

    /// A PDF of these objects, numbered from 1, the first of them its catalog. `more` goes into
    /// the trailer.
    fn file_of(objects: &[Vec<u8>], more: &str) -> Vec<u8> {
        let mut out = b"%PDF-1.4\n".to_vec();
        let mut places = Vec::new();
        for (i, object) in objects.iter().enumerate() {
            places.push(out.len());
            out.extend(format!("{} 0 obj\n", i + 1).bytes());
            out.extend(object);
            out.extend(b"\nendobj\n");
        }
        let table = out.len();
        out.extend(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).bytes());
        for at in places {
            out.extend(format!("{at:010} 00000 n \n").bytes());
        }
        let size = objects.len() + 1;
        out.extend(
            format!("trailer\n<< /Size {size} /Root 1 0 R {more} >>\nstartxref\n{table}\n%%EOF\n").bytes(),
        );
        out
    }

    fn stream(entries: &str, data: &[u8]) -> Vec<u8> {
        let mut out = format!("<< {entries} /Length {} >>\nstream\n", data.len()).into_bytes();
        out.extend(data);
        out.extend(b"\nendstream");
        out
    }

    /// One page for each of these, a line of text for each of its lines.
    fn pages(texts: &[&str], more: &str) -> Vec<u8> {
        let kids: String = (0..texts.len()).map(|i| format!("{} 0 R ", 4 + 2 * i)).collect();
        let mut objects = vec![
            b"<< /Type /Catalog /Pages 2 0 R >>".to_vec(),
            format!("<< /Type /Pages /Kids [{kids}] /Count {} >>", texts.len()).into_bytes(),
            b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>".to_vec(),
        ];
        for (i, text) in texts.iter().enumerate() {
            let content = 5 + 2 * i;
            objects.push(
                format!(
                    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 800] /Contents {content} 0 R \
                     /Resources << /Font << /F 3 0 R >> >> >>"
                )
                .into_bytes(),
            );
            let lines: String = text.lines().map(|l| format!("({l}) Tj T* ")).collect();
            objects.push(stream(
                "",
                format!("BT /F 12 Tf 14 TL 50 700 Td {lines}ET").as_bytes(),
            ));
        }
        file_of(&objects, more)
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
    fn a_locked_damaged_or_false_pdf_is_skipped() {
        if !possible() {
            return;
        }
        let zeros = "0".repeat(64);
        let locked = format!(
            "/ID [<00> <00>] /Encrypt << /Filter /Standard /V 1 /R 2 /P -4 /O <{zeros}> /U <{zeros}> >>"
        );
        let normal = pages(&["An okapi"], "");
        for (what, bytes) in [
            ("locked with a password", pages(&["An okapi"], &locked)),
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
                    said(Command::new("/bin/sh").arg("-c").arg("true").status().map(drop)),
                    // What it may read, it may not change.
                    said(File::create("/usr/lib/vesper-test").map(drop)),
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
                "open by handle" => syscall(libc::SYS_open_by_handle_at, 0, out, 0),
                // Not refused with a kill: told that there is none.
                "clone3" => {
                    let r = syscall(libc::SYS_clone3, out, 88);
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
        // So that means something: another way to ask is answered.
        let got = text_of(read_by(fake(), b"clone3", FILE_TIME));
        assert_eq!(got, format!("came back with {}", libc::ENOSYS));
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
