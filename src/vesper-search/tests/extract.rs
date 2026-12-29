//! extract.rs
//!
//! The helper that reads documents, and the side that asks it: what comes back for real
//! files from the real program, and what happens when a helper breaks or lies. (What it
//! can't do once it is locked in is in `extract_locked.rs`.)
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

mod common;

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
#[cfg(target_os = "linux")]
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use common::{TempDir, output_with_timeout};
use vesper_search::extract::{
    End, FILE_TIME, FILES, Fail, Group, Helpers, Kind, MAX_FILE, MAX_READ, MAX_TEXT, Outcome, Skip, Worker,
};
use vesper_search::extract_worker;

const PROGRAM: &str = env!("CARGO_BIN_EXE_vesper-search");

fn real() -> Worker {
    Worker::spawn(Path::new(PROGRAM), Kind::Own).unwrap()
}

fn read(file: &File) -> Outcome {
    real().read(file, Group::Text, FILE_TIME)
}

fn read_bytes(bytes: &[u8]) -> Outcome {
    let dir = TempDir::new();
    let path = dir.file("a.txt");
    fs::write(&path, bytes).unwrap();
    read(&File::open(path).unwrap())
}

fn all(text: &str) -> Outcome {
    Outcome::Text {
        text: text.to_string(),
        partial: false,
    }
}

// The real program

#[test]
fn a_text_file_comes_back_as_text() {
    let text = "Grüße, 日本語 🦊\r\nsecond line\n";
    assert_eq!(read_bytes(text.as_bytes()), all(text));
    assert_eq!(read_bytes(b""), all(""));
    let utf16: Vec<u8> = "\u{feff}wide".encode_utf16().flat_map(u16::to_be_bytes).collect();
    assert_eq!(read_bytes(&utf16), all("wide"));
    let marks = "e".to_string() + &"\u{301}".repeat(100_000);
    assert!(read_bytes(marks.as_bytes()) == all(&marks));
}

#[test]
fn a_file_that_is_not_text_is_skipped() {
    assert_eq!(read_bytes(b"\x7fELF\0\0\0"), Outcome::Skipped(Skip::Binary));
    assert_eq!(read_bytes(b"caf\xe9 ol\xe9"), Outcome::Skipped(Skip::Encoding));
}

#[test]
fn long_files_are_read_in_part_and_huge_ones_not_at_all() {
    let exact = "a".repeat(MAX_TEXT);
    assert!(read_bytes(exact.as_bytes()) == all(&exact));

    let words = "word ".repeat(MAX_READ / 5 + 100);
    let Outcome::Text { text, partial } = read_bytes(words.as_bytes()) else {
        panic!("no text")
    };
    assert!(partial && text.len() <= MAX_TEXT && text.len() > MAX_TEXT - 10);
    assert!(
        text.ends_with(" word"),
        "cut between words: {:?}",
        &text[text.len() - 10..]
    );

    // One line of 5 MiB: no space to cut at.
    let Outcome::Text { text, partial } = read_bytes(&vec![b'x'; 5 << 20]) else {
        panic!("no text")
    };
    assert!(partial && text.len() == MAX_TEXT);

    // Wide text is twice as long in the file: less than MAX_TEXT comes of MAX_READ, and it
    // is still only a part.
    let wide: Vec<u8> = "\u{feff}"
        .encode_utf16()
        .chain("ab cd ".encode_utf16().cycle().take(MAX_READ))
        .flat_map(u16::to_le_bytes)
        .collect();
    let Outcome::Text { text, partial } = read_bytes(&wide) else {
        panic!("no text")
    };
    assert!(partial && text.len() < MAX_READ / 2 && text.len() > MAX_READ / 2 - 20);
    assert!(
        text.ends_with(" ab") || text.ends_with(" cd"),
        "cut between words"
    );

    // Sparse, so nothing is written: the size decides, before the helper gets it.
    let dir = TempDir::new();
    let file = File::create_new(dir.path("big")).unwrap();
    file.set_len(MAX_FILE + 1).unwrap();
    let mut helper = real();
    let file = File::open(dir.path("big")).unwrap();
    assert_eq!(
        helper.read(&file, Group::Text, FILE_TIME),
        Outcome::Skipped(Skip::TooBig)
    );
    OpenOptions::new()
        .write(true)
        .open(dir.path("big"))
        .unwrap()
        .set_len(MAX_FILE)
        .unwrap();
    assert_eq!(
        helper.read(&file, Group::Text, FILE_TIME),
        Outcome::Skipped(Skip::Binary)
    );
}

#[test]
fn a_secret_anywhere_in_what_is_read_keeps_the_whole_text_back() {
    // Put together here, so that no scanner takes this file for a leak.
    let key = &format!("{}BEGIN OPENSSH PRIVATE KEY-----\nbm90IGEga2V5\n", "-----");
    assert_eq!(read_bytes(key.as_bytes()), Outcome::Skipped(Skip::Secret));
    // After the part that is kept, and near the end of what is read.
    let late = "word ".repeat((MAX_READ - 1000) / 5) + "\n" + key;
    assert!(late.len() < MAX_READ && late.len() > MAX_TEXT + 100_000);
    assert_eq!(read_bytes(late.as_bytes()), Outcome::Skipped(Skip::Secret));
    let wide: Vec<u8> = format!("\u{feff}{key}")
        .encode_utf16()
        .flat_map(u16::to_le_bytes)
        .collect();
    assert_eq!(read_bytes(&wide), Outcome::Skipped(Skip::Secret));
    let about = "how to make a PRIVATE KEY";
    assert_eq!(read_bytes(about.as_bytes()), all(about));
}

#[test]
fn only_regular_files_are_sent() {
    let dir = TempDir::new();
    let pipe = dir.path("pipe.txt");
    assert!(Command::new("mkfifo").arg(&pipe).status().unwrap().success());
    let pipe = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(pipe)
        .unwrap();
    let mut helper = real();
    for (what, file) in [
        ("pipe", pipe),
        ("folder", File::open(&dir.0).unwrap()),
        ("device", File::open("/dev/zero").unwrap()),
    ] {
        let got = helper.read(&file, Group::Text, FILE_TIME);
        assert_eq!(got, Outcome::Skipped(Skip::NotAFile), "{what}");
    }
    // An open file that can't be read from stands for a disk error.
    let path = dir.file("a.txt");
    let file = OpenOptions::new().write(true).open(path).unwrap();
    assert_eq!(
        helper.read(&file, Group::Text, FILE_TIME),
        Outcome::Skipped(Skip::Unreadable)
    );
}

#[test]
fn one_helper_reads_many_files_and_then_no_more() {
    let dir = TempDir::new();
    let mut helper = real();
    for i in 0..FILES {
        assert!(!helper.is_done(), "after {i}");
        let path = dir.path(&format!("{i}.txt"));
        // Long and short, text and not, so that a mix-up would show.
        let text = format!("file {i} ").repeat(if i % 7 == 0 { 20_000 } else { 1 });
        let binary = i % 5 == 0;
        fs::write(&path, if binary { "\0" } else { &text }).unwrap();
        let want = if binary {
            Outcome::Skipped(Skip::Binary)
        } else {
            all(&text)
        };
        assert!(
            helper.read(&File::open(path).unwrap(), Group::Text, FILE_TIME) == want,
            "file {i}"
        );
    }
    assert!(helper.is_done());
    let file = File::open(dir.file("more.txt")).unwrap();
    assert_eq!(helper.read(&file, Group::Text, FILE_TIME), Outcome::NotTried);
    assert!(helper.end().is_some());
}

#[test]
fn a_helper_that_ended_is_not_the_file_s_fault() {
    let mut helper = real();
    assert!(helper.end().is_some());
    let dir = TempDir::new();
    let file = File::open(dir.file("a.txt")).unwrap();
    assert_eq!(helper.read(&file, Group::Text, FILE_TIME), Outcome::NotTried);
}

#[test]
fn the_helper_ends_when_nobody_needs_it() {
    let dir = TempDir::new();
    let (ours, theirs) = UnixStream::pair().unwrap();
    let mut child = Command::new(PROGRAM)
        .arg("extract-worker")
        .current_dir(&dir.0)
        .stdin(std::os::fd::OwnedFd::from(theirs))
        .spawn()
        .unwrap();
    drop(ours);
    let until = Instant::now() + Duration::from_secs(10);
    let status = loop {
        if let Some(s) = child.try_wait().unwrap() {
            break s;
        }
        assert!(Instant::now() < until, "still there");
        std::thread::sleep(Duration::from_millis(5));
    };
    assert_ne!(status.code(), None, "it ended by itself: {status}");
}

#[test]
fn started_by_hand_it_says_so_and_ends() {
    let mut cmd = Command::new(PROGRAM);
    cmd.arg("extract-worker").stdin(Stdio::null());
    let out = output_with_timeout(&mut cmd);
    assert_eq!(out.status.code(), Some(1));
    assert!(out.stdout.is_empty());
    assert!(String::from_utf8_lossy(&out.stderr).contains("not by hand"));
}

#[test]
fn a_program_that_is_not_there_is_an_error() {
    assert!(Worker::spawn(Path::new("/nonexistent/vesper-search"), Kind::Own).is_err());
}

// Helpers that break or lie: this test program itself, started again as one

/// Writes to the other end past the helper's own code, as one taken over could.
fn say(bytes: &[u8]) {
    // SAFETY: standard input is the socket, and stays open.
    let mut socket = std::mem::ManuallyDrop::new(unsafe { File::from_raw_fd(0) });
    socket.write_all(bytes).unwrap();
}

fn frame(kind: u8, len: u32, data: &[u8]) -> Vec<u8> {
    [&[kind][..], &len.to_le_bytes(), data].concat()
}

fn spin() -> ! {
    loop {
        std::hint::spin_loop();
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
    let Some(mode) = std::env::var_os("VESPER_TEST_HELPER") else {
        return;
    };
    let mode = mode.into_string().unwrap();
    let hello = |seccomp: u8, version: u8| [b'V', b'S', b'X', version, seccomp, 0, 0, 0];
    match mode.as_str() {
        "no hello" => spin(),
        "ends" => std::process::exit(0),
        "half a hello" => {
            say(b"VSX");
            spin()
        }
        "wrong hello" => {
            say(b"HTTP/1.1");
            spin()
        }
        "other version" => {
            say(&hello(1, 2));
            spin()
        }
        "not locked in" => {
            say(&hello(0, 1));
            spin()
        }
        _ => {}
    }
    #[cfg(target_os = "linux")]
    if mode == "spin on three" {
        // Less time than the helper would give itself, and that stays.
        let little = libc::rlimit {
            rlim_cur: 1,
            rlim_max: 5,
        };
        // SAFETY: `little` outlives the call.
        assert_eq!(unsafe { libc::setrlimit(libc::RLIMIT_CPU, &little) }, 0);
    }
    // A shell has what it starts in the background ignore Ctrl+C.
    // `nohup` has it ignore the end of the session.
    for signal in [libc::SIGINT, libc::SIGHUP, libc::SIGTERM] {
        // SAFETY: sets the default back, before there is another thread.
        unsafe { libc::signal(signal, libc::SIG_DFL) };
    }
    let mut long = vec![];
    for _ in 0..17 {
        long.extend(frame(b'T', 64 << 10, &[b'a'; 64 << 10]));
    }
    extract_worker::run(&mut move |_, file, text| {
        match mode.as_str() {
            "crash on three" => {
                // By hand: the usual way asks for the file's size first, which isn't allowed.
                let mut byte = [0];
                assert_eq!({ file }.read(&mut byte).unwrap(), 1);
                *text = (byte[0] as char).to_string();
                if text == "3" {
                    // SAFETY: a crash is what is wanted.
                    unsafe { std::ptr::null_mut::<u8>().write_volatile(1) };
                }
            }
            "panic" => panic!("on purpose"),
            "all memory" => loop {
                std::mem::forget(std::hint::black_box(Vec::<u8>::with_capacity(64 << 20)));
            },
            "spin" => {
                // The test that ends this sees by the file's position that it has got here.
                let _ = { file }.read(&mut [0]);
                spin()
            }
            // As if the computer were too busy for it: no processor time goes by.
            #[cfg(target_os = "linux")]
            "wait" => loop {
                let zero = 0u32;
                // SAFETY: `zero` outlives the call, which waits for good.
                unsafe {
                    libc::syscall(
                        libc::SYS_futex,
                        &raw const zero,
                        libc::FUTEX_WAIT,
                        0,
                        std::ptr::null::<libc::timespec>(),
                    )
                };
            },
            "spin on three" => {
                let mut byte = [0];
                assert_eq!({ file }.read(&mut byte).unwrap(), 1);
                if &byte == b"3" {
                    spin()
                }
            }
            "spin in a frame" => {
                say(&frame(b'T', 10, b"abc"));
                spin()
            }
            "trickle" => {
                say(&frame(b'T', 60_000, b""));
                loop {
                    let next = Instant::now() + Duration::from_millis(20);
                    while Instant::now() < next {}
                    say(b"x");
                }
            }
            "not a frame" => say(b"HTTP/1.1 200 OK\r\n"),
            "too long a frame" => say(&frame(b'T', (64 << 10) + 1, &[b'a'; (64 << 10) + 1])),
            "a huge length" => say(&frame(b'T', u32::MAX, b"abc")),
            "an empty frame" => say(&frame(b'T', 0, b"")),
            "too much text" => say(&long),
            "a long end" => say(&frame(b'E', 2, &[0, 0])),
            "an unknown end" => say(&frame(b'E', 1, &[99])),
            "not UTF-8" => {
                say(&frame(b'T', 2, b"\xff\xfe"));
                say(&frame(b'E', 1, &[0]));
            }
            "text and a skip" => {
                say(&frame(b'T', 2, b"ab"));
                say(&frame(b'E', 1, &[2]));
            }
            "one more reply" => {
                // In one piece: with the end of the first, the start of the second is there too.
                let first = [frame(b'T', 2, b"ab"), frame(b'E', 1, &[0])].concat();
                say(&[first, frame(b'T', 17, b"for the next file")].concat());
            }
            other => panic!("no such mode: {other}"),
        }
        End::All
    })
}

fn start(mode: &str) -> std::io::Result<Worker> {
    let mut cmd = Command::new(std::env::current_exe().unwrap());
    // Should the helper not start before `main`, no test has this name, and none runs.
    cmd.args(["--exact", "this is a helper"])
        .env("VESPER_TEST_HELPER", mode);
    Worker::start(
        cmd,
        Duration::from_secs(if mode.ends_with("hello") { 1 } else { 20 }),
    )
}

fn some_file(dir: &TempDir, text: &str) -> File {
    let path: PathBuf = dir.file("some.txt");
    fs::write(&path, text).unwrap();
    File::open(path).unwrap()
}

#[test]
fn a_helper_without_a_right_hello_is_refused() {
    for mode in ["no hello", "half a hello", "wrong hello", "ends", "other version"] {
        let started = Instant::now();
        assert!(start(mode).is_err(), "{mode}");
        assert!(started.elapsed() < Duration::from_secs(15), "{mode}");
    }
    assert_eq!(start("not locked in").is_err(), cfg!(target_os = "linux"));
}

#[test]
fn a_crash_is_blamed_on_the_file_in_hand_only() {
    let dir = TempDir::new();
    let mut helper = start("crash on three").unwrap();
    let mut got = vec![];
    for n in ["1", "2", "3", "4"] {
        got.push(helper.read(&some_file(&dir, n), Group::Text, FILE_TIME));
    }
    assert_eq!(
        got,
        [
            all("1"),
            all("2"),
            Outcome::Failed(Fail::Crashed),
            Outcome::NotTried
        ]
    );
    assert!(helper.is_done());
    let mut next = start("crash on three").unwrap();
    assert_eq!(next.read(&some_file(&dir, "4"), Group::Text, FILE_TIME), all("4"));
}

#[test]
fn a_helper_that_breaks_or_lies_is_ended() {
    let dir = TempDir::new();
    let soon = Duration::from_secs(1);
    for (mode, time, why) in [
        ("panic", FILE_TIME, Fail::Crashed),
        ("spin", soon, Fail::Timeout),
        ("spin in a frame", soon, Fail::Timeout),
        ("trickle", soon, Fail::Timeout),
        ("not a frame", FILE_TIME, Fail::BadReply),
        ("too long a frame", FILE_TIME, Fail::BadReply),
        ("a huge length", FILE_TIME, Fail::BadReply),
        ("an empty frame", FILE_TIME, Fail::BadReply),
        ("too much text", FILE_TIME, Fail::BadReply),
        ("a long end", FILE_TIME, Fail::BadReply),
        ("an unknown end", FILE_TIME, Fail::BadReply),
        ("not UTF-8", FILE_TIME, Fail::BadReply),
        ("text and a skip", FILE_TIME, Fail::BadReply),
    ] {
        let mut helper = start(mode).unwrap();
        let started = Instant::now();
        let got = helper.read(&some_file(&dir, "a"), Group::Text, time);
        assert_eq!(got, Outcome::Failed(why), "{mode}");
        assert!(
            started.elapsed() < Duration::from_secs(10),
            "{mode}: {:?}",
            started.elapsed()
        );
        assert!(helper.is_done(), "{mode}");
        // Gone, not only given up on.
        // SAFETY: signal 0 only asks; the child has been waited for.
        assert_eq!(unsafe { libc::kill(helper.pid() as i32, 0) }, -1, "{mode}");
    }
}

/// macOS has no limit on memory to end it.
#[cfg(target_os = "linux")]
#[test]
fn a_helper_that_wants_all_memory_ends_itself() {
    let dir = TempDir::new();
    let got = start("all memory")
        .unwrap()
        .read(&some_file(&dir, "a"), Group::Text, FILE_TIME);
    assert_eq!(got, Outcome::Failed(Fail::Crashed));
}

/// Every file shares the helper's processor time: the one in hand when it runs out isn't to
/// blame, unless it had the helper to itself.
#[cfg(target_os = "linux")]
#[test]
fn running_out_of_processor_time_is_blamed_on_a_first_file_only() {
    let dir = TempDir::new();
    let mut helper = start("spin on three").unwrap();
    assert_eq!(
        helper.read(&some_file(&dir, "1"), Group::Text, FILE_TIME),
        all("")
    );
    let got = helper.read(&some_file(&dir, "3"), Group::Text, FILE_TIME);
    assert_eq!(got, Outcome::NotTried);
    let mut helper = start("spin on three").unwrap();
    let got = helper.read(&some_file(&dir, "3"), Group::Text, FILE_TIME);
    assert_eq!(got, Outcome::Failed(Fail::Crashed));
    assert_eq!(helper.end().and_then(|s| s.signal()), Some(libc::SIGXCPU));
}

#[test]
fn a_file_is_not_blamed_when_somebody_ends_the_helper() {
    let dir = TempDir::new();
    for (signal, want) in [
        (libc::SIGTERM, Outcome::NotTried),
        (libc::SIGINT, Outcome::NotTried),
        (libc::SIGHUP, Outcome::NotTried),
        (libc::SIGKILL, Outcome::Failed(Fail::Killed)),
        (libc::SIGSEGV, Outcome::Failed(Fail::Crashed)),
    ] {
        let mut helper = start("spin").unwrap();
        let file = some_file(&dir, "a");
        let ended = end_when_read(&helper, &file, signal);
        let got = helper.read(&file, Group::Text, FILE_TIME);
        ended.join().unwrap();
        assert_eq!(got, want, "signal {signal}");
    }
}

#[test]
fn the_helper_gets_nothing_of_the_environment() {
    let dir = TempDir::new();
    // Stands for the program, writes down what it got, and ends without a hello.
    let program = dir.path("program");
    let told = dir.path("told");
    let script = format!(
        "#!/bin/sh\nexec >'{}'\necho \"$@\"\npwd\n/usr/bin/env\n",
        told.display()
    );
    fs::write(&program, script).unwrap();
    fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
    // Now and then the file is still open for writing in a child another test starts.
    let until = Instant::now() + Duration::from_secs(5);
    while !told.exists() && Instant::now() < until {
        assert!(Worker::spawn(&program, Kind::Own).is_err());
    }
    let told = fs::read_to_string(told).unwrap();
    assert!(std::env::var_os("HOME").is_some() && std::env::var_os("PATH").is_some());
    let mut lines = told.lines();
    assert_eq!((lines.next(), lines.next()), (Some("extract-worker"), Some("/")));
    // The shell sets a few itself.
    let more: Vec<_> = lines
        .filter(|l| {
            !["PWD=", "OLDPWD=", "SHLVL=", "_=", "PATH="]
                .iter()
                .any(|own| l.starts_with(own))
        })
        .collect();
    assert!(
        more.is_empty() && !told.contains(&*std::env::var("PATH").unwrap()),
        "{told}"
    );
}

#[test]
fn a_reply_sent_before_it_was_asked_for_is_not_taken_for_the_next_file_s() {
    let dir = TempDir::new();
    let mut helper = start("one more reply").unwrap();
    let file = some_file(&dir, "a");
    assert_eq!(helper.read(&file, Group::Text, FILE_TIME), all("ab"));
    // Its second reply came with the first.
    assert_eq!(helper.read(&file, Group::Text, FILE_TIME), Outcome::NotTried);
    assert!(helper.is_done());
}

#[test]
fn dropping_a_helper_ends_it() {
    let helper = real();
    let pid = helper.pid() as i32;
    // SAFETY: signal 0 only asks.
    assert_eq!(unsafe { libc::kill(pid, 0) }, 0);
    drop(helper);
    // SAFETY: as above.
    assert_eq!(unsafe { libc::kill(pid, 0) }, -1);
}

#[test]
fn the_file_stays_open_and_usable_here() {
    let dir = TempDir::new();
    let file = some_file(&dir, "a");
    assert_eq!(read(&file), all("a"));
    assert!(file.metadata().is_ok() && file.as_raw_fd() > 2);
}

// One helper after the other

/// Ends `helper` when it has read from `file`, which it will be given. Joining fails if it never did.
fn end_when_read(helper: &Worker, file: &File, signal: i32) -> JoinHandle<()> {
    let pid = helper.pid() as i32;
    // The helper gets this same open file, so its reading moves the position here too. The one
    // before may have moved it.
    let mut same = file.try_clone().unwrap();
    same.rewind().unwrap();
    std::thread::spawn(move || {
        let until = Instant::now() + FILE_TIME;
        while same.stream_position().unwrap() == 0 && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(5));
        }
        let has_read = same.stream_position().unwrap() > 0;
        // SAFETY: the child is this test's, and not waited for until it is gone.
        let sent = unsafe { libc::kill(pid, signal) };
        assert!(has_read, "the helper never read the file");
        assert_eq!(sent, 0);
    })
}

#[test]
fn helpers_are_started_when_needed_and_used_up() {
    let dir = TempDir::new();
    let mut started = 0;
    {
        let mut helpers = Helpers::new(|_| {
            started += 1;
            Worker::spawn(Path::new(PROGRAM), Kind::Own)
        });
        for i in 0..=FILES {
            let text = i.to_string();
            let got = helpers.read(&some_file(&dir, &text), Group::Text).unwrap();
            assert_eq!(got, all(&text));
        }
    }
    assert_eq!(started, 2);
    let mut never = 0;
    drop(Helpers::new(|_| {
        never += 1;
        Worker::spawn(Path::new(PROGRAM), Kind::Own)
    }));
    assert_eq!(never, 0);
}

#[test]
fn a_file_whose_helper_was_killed_is_read_once_more_from_its_start() {
    let dir = TempDir::new();
    let mut started = 0;
    let mut ended = vec![];
    let file = some_file(&dir, "3 herons");
    let mut helpers = Helpers::new(|_| {
        started += 1;
        if started > 1 {
            return Worker::spawn(Path::new(PROGRAM), Kind::Own);
        }
        // Reads the first letter, and hangs.
        let helper = start("spin on three")?;
        ended.push(end_when_read(&helper, &file, libc::SIGKILL));
        Ok(helper)
    });
    let got = helpers.read(&file, Group::Text).unwrap();
    assert_eq!(got, all("3 herons"));
    drop(helpers);
    assert_eq!(started, 2);

    let file = some_file(&dir, "a");
    let mut helpers = Helpers::new(|_| {
        let helper = start("spin")?;
        ended.push(end_when_read(&helper, &file, libc::SIGKILL));
        Ok(helper)
    });
    let got = helpers.read(&file, Group::Text).unwrap();
    assert_eq!(got, Outcome::Failed(Fail::Killed));
    drop(helpers);
    assert_eq!(ended.len(), 1 + 2);
    ended.into_iter().for_each(|e| e.join().unwrap());
}

#[test]
fn a_crash_is_not_tried_again_and_the_next_file_gets_a_new_helper() {
    let dir = TempDir::new();
    let mut started = 0;
    let mut helpers = Helpers::new(|_| {
        started += 1;
        start("crash on three")
    });
    let mut read = |text: &str| helpers.read(&some_file(&dir, text), Group::Text).unwrap();
    assert_eq!(read("3"), Outcome::Failed(Fail::Crashed));
    assert_eq!(read("4"), all("4"));
    drop(helpers);
    assert_eq!(started, 2);
}

#[test]
fn when_every_helper_is_told_to_stop_reading_stops_and_no_file_is_blamed() {
    let dir = TempDir::new();
    let mut ended = vec![];
    let file = some_file(&dir, "a");
    let mut helpers = Helpers::new(|_| {
        let helper = start("spin")?;
        ended.push(end_when_read(&helper, &file, libc::SIGTERM));
        Ok(helper)
    });
    assert!(helpers.read(&file, Group::Text).is_err());
    drop(helpers);
    assert_eq!(ended.len(), 4);
    ended.into_iter().for_each(|e| e.join().unwrap());
    let mut helpers = Helpers::new(|_| Worker::spawn(Path::new("/nonexistent/vesper-search"), Kind::Own));
    assert!(helpers.read(&some_file(&dir, "a"), Group::Text).is_err());
}

/// A computer too busy for the helper is not the file's fault, or not at once.
#[cfg(target_os = "linux")]
#[test]
fn a_file_whose_helper_hardly_got_to_work_is_tried_once_more() {
    let dir = TempDir::new();
    let file = some_file(&dir, "x");
    let tries = |mode| {
        let mut started = 0;
        let outcome = Helpers::new(|_| {
            started += 1;
            start(mode)
        })
        .with_time(Duration::from_secs(1))
        .read(&file, Group::Text)
        .unwrap();
        assert_eq!(outcome, Outcome::Failed(Fail::Timeout), "{mode}");
        started
    };
    assert_eq!(tries("wait"), 2);
    // Where the tests run it may really be that busy: once in a few it gets to work.
    assert!((0..5).any(|_| tries("spin") == 1));
}

#[test]
fn a_helper_that_is_old_gets_no_more_files() {
    let dir = TempDir::new();
    let path = dir.file("a.txt");
    fs::write(&path, "text").unwrap();
    for (age, want) in [(Duration::ZERO, 3), (Duration::from_secs(60), 1)] {
        let mut started = 0;
        let mut helpers = Helpers::new(|_| {
            started += 1;
            Worker::spawn(Path::new(PROGRAM), Kind::Own)
        })
        .with_age(age);
        for _ in 0..3 {
            let file = File::open(&path).unwrap();
            assert_eq!(helpers.read(&file, Group::Text).unwrap(), all("text"));
        }
        drop(helpers);
        assert_eq!(started, want, "{age:?}");
    }
}
