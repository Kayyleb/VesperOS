//! extract_unit.rs
//!
//! The reading helper as systemd starts it: the real units, in the user's own service manager.
//! What a helper can reach before it locks itself in, what happens to one that never finishes,
//! and that the session goes on.
//!
//! It puts copies of the units into the runtime folder for a moment, so it only runs when asked:
//! `VESPER_TEST_UNITS=1 cargo test --test extract_unit`, on Debian 13, as a user who is logged in.
//! `tests/units/extract_unit.sh` does that in a container, in CI too.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later
#![cfg(target_os = "linux")]

mod common;
#[path = "common/pdf.rs"]
mod made;

use std::ffi::CString;
use std::fs::{self, File};
use std::io::{self, Read};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use common::TempDir;
use vesper_search::extract::{End, FILE_TIME, Fail, Group, Helpers, Kind, Outcome, Skip, Worker};
use vesper_search::extract_worker;

/// The name of a kind of helper's units, its service and its socket.
fn units(kind: Kind) -> (&'static str, &'static str, &'static str) {
    match kind {
        Kind::Own => (
            "vesper-search-extract",
            include_str!("../data/vesper-search-extract@.service"),
            include_str!("../data/vesper-search-extract.socket"),
        ),
        Kind::Pdf => (
            "vesper-search-extract-pdf",
            include_str!("../data/vesper-search-extract-pdf@.service"),
            include_str!("../data/vesper-search-extract-pdf.socket"),
        ),
    }
}

const DAEMON: &str = include_str!("../data/vesper-search.service");
const PATIENCE: Duration = Duration::from_secs(5);

// ---- This program as a helper, and as the daemon ----

/// Before `main`, as the helper has one thread (see `extract_locked.rs`).
#[used]
#[unsafe(link_section = ".init_array")]
static BEFORE_MAIN: extern "C" fn() = other_roles;

extern "C" fn other_roles() {
    if let Some(canary) = std::env::var_os("VESPER_TEST_CANARY") {
        let report = look_around(Path::new(&canary));
        extract_worker::run(&mut move |_, file, text| {
            let mut what = [0; 1];
            // By hand: the usual way asks for the file's size first, which isn't allowed.
            assert_eq!({ file }.read(&mut what).unwrap(), 1);
            match &what {
                b"r" => text.push_str(&report),
                b"s" => loop {
                    std::hint::spin_loop();
                },
                // SAFETY: a crash is what is wanted.
                b"c" => unsafe { std::ptr::null_mut::<u8>().write_volatile(1) },
                b"m" => loop {
                    // Written to, so that it is really used.
                    std::mem::forget(std::hint::black_box(vec![1u8; 32 << 20]));
                },
                _ => text.push_str("nothing"),
            }
            End::All
        })
    }
    // The helper for PDFs, and then as the `pdftotext` that it starts.
    if std::env::var_os("VESPER_TEST_PDF_HELPER").is_some() {
        extract_worker::run_pdf(&std::env::current_exe().unwrap());
    }
    if std::env::args().nth(1).is_some_and(|a| a == "-enc") {
        let orders = io::read_to_string(io::stdin()).unwrap();
        print!("{}", as_pdftotext(orders.trim()));
        io::Write::flush(&mut io::stdout()).unwrap();
        std::process::exit(0);
    }
    if let Some(file) = std::env::var_os("VESPER_TEST_AS_DAEMON") {
        let mut worker = Worker::connect(&socket(Kind::Own), Kind::Own, PATIENCE).unwrap();
        let outcome = worker.read(&File::open(file).unwrap(), Group::Text, FILE_TIME);
        let pid = worker.pid();
        worker.end();
        println!("{outcome:?}, gone: {}", is_gone(pid));
        std::process::exit(0);
    }
}

/// What a taken-over `pdftotext` tries.
fn as_pdftotext(orders: &str) -> String {
    if let Some(name) = orders.strip_prefix("send ") {
        // Ended here, by the filter.
        let (ours, _theirs) = std::os::unix::net::UnixDatagram::pair().unwrap();
        return format!("{:?}", ours.send_to(b"forged by a test", name));
    }
    let seen: Vec<bool> = orders.lines().map(|path| Path::new(path).exists()).collect();
    format!("{seen:?}")
}

/// Whether a process is gone, or only its number is left, until systemd has asked how it ended.
fn is_gone(pid: u32) -> bool {
    match fs::read_to_string(format!("/proc/{pid}/stat")) {
        Ok(stat) => stat.rsplit(") ").next().is_some_and(|rest| rest.starts_with('Z')),
        Err(_) => true,
    }
}

/// What the unit alone leaves in reach, a line for each try.
fn look_around(canary: &Path) -> String {
    let mut report = String::new();
    let mut note = |what: &str, got: String| report.push_str(&format!("{what}: {got}\n"));
    let open = |path: &Path| match File::open(path) {
        Ok(_) => "open".to_string(),
        Err(_) => "no".to_string(),
    };
    note("home", open(canary));
    let outside: u32 = std::env::var("VESPER_TEST_PID").unwrap().parse().unwrap();
    let inside = canary.strip_prefix("/").unwrap();
    // Closed by PrivateUsers and PrivatePIDs, and in this test by BindReadOnlyPaths too, which `Units` adds.
    for pid in [1, outside] {
        let through = PathBuf::from(format!("/proc/{pid}/root")).join(inside);
        note("home through a process", open(&through));
    }
    for folder in ["/media", "/mnt", "/srv"] {
        let got = fs::read_dir(folder).is_ok();
        note(folder, if got { "open" } else { "no" }.into());
    }
    note("/tmp", open(&shared_tmp(outside)));
    note(
        "/dev",
        if Path::new("/dev/kmsg").exists() {
            "all of it"
        } else {
            "no"
        }
        .into(),
    );
    // SAFETY: a valid name, and `system` outlives the call.
    let read_only = unsafe {
        let mut system: libc::statvfs = std::mem::zeroed();
        libc::statvfs(c"/usr".as_ptr(), &mut system) == 0 && system.f_flag & libc::ST_RDONLY != 0
    };
    note("system", if read_only { "read-only" } else { "writable" }.into());
    // SAFETY: takes nothing.
    let user = unsafe { libc::getuid() };
    for bus in [
        format!("/run/user/{user}/bus"),
        "/run/dbus/system_bus_socket".into(),
    ] {
        note(
            "bus",
            if Path::new(&bus).exists() { "there" } else { "no" }.into(),
        );
    }
    for (name, family, kind) in [
        ("unix", libc::AF_UNIX, libc::SOCK_STREAM),
        ("inet", libc::AF_INET, libc::SOCK_STREAM),
        ("netlink", libc::AF_NETLINK, libc::SOCK_RAW),
    ] {
        // SAFETY: takes numbers only.
        let got = unsafe { libc::socket(family, kind, 0) };
        note(
            &format!("{name} socket"),
            if got < 0 { "no" } else { "open" }.into(),
        );
    }
    let interfaces = fs::read_to_string("/proc/net/dev").unwrap_or_default();
    note(
        "network",
        if interfaces.lines().skip(2).all(|l| l.trim().starts_with("lo:")) {
            "no"
        } else {
            "there"
        }
        .into(),
    );
    let c = CString::new("/var/tmp/vesper-test").unwrap();
    // SAFETY: a valid name; nothing is written.
    let made = unsafe { libc::open(c.as_ptr(), libc::O_CREAT | libc::O_WRONLY, 0o600) };
    // SAFETY: one byte that is there. The signal for too large a file is ignored for this.
    let wrote = unsafe {
        libc::signal(libc::SIGXFSZ, libc::SIG_IGN);
        libc::write(made, b"x".as_ptr().cast(), 1)
    };
    note("writing", if wrote < 0 { "no" } else { "done" }.into());
    note(
        "io_uring",
        ended_by(|| {
            let mut parameters = [0u64; 32];
            // SAFETY: room for more than the structure it fills.
            unsafe { libc::syscall(libc::SYS_io_uring_setup, 1, parameters.as_mut_ptr()) };
        }),
    );
    // Two ways to end another program without a call for signals: having the kernel send one when
    // a file is ready, and a limit on its processor time. Only asked for here, not done.
    // SAFETY: standard input is open, and the limit is only read, into what outlives the call.
    let (owner, limit) = unsafe {
        let outside = outside as libc::pid_t;
        let mut now: libc::rlimit = std::mem::zeroed();
        let limit = libc::prlimit(outside, libc::RLIMIT_CPU, std::ptr::null(), &mut now);
        let owner = libc::fcntl(0, libc::F_SETOWN, outside);
        libc::fcntl(0, libc::F_SETOWN, 0);
        (owner, limit)
    };
    let other = if owner < 0 && limit < 0 { "no" } else { "in reach" };
    note("another program", other.into());
    // To itself, and none at all: only whether it may ask.
    note(
        "signals",
        ended_by(|| {
            // SAFETY: takes numbers only.
            unsafe { libc::kill(libc::getpid(), 0) };
        }),
    );
    // A call that no reader needs, with an address that is none: without the filter, only an error.
    note(
        "other calls",
        ended_by(|| {
            // SAFETY: nothing is done with an address that is none.
            unsafe { libc::syscall(libc::SYS_swapoff, 0) };
        }),
    );
    // Each in a child, as it would stay so.
    // SAFETY: an anonymous page, which nothing uses.
    let code = works(|| unsafe {
        let how = libc::PROT_READ | libc::PROT_WRITE | libc::PROT_EXEC;
        let flags = libc::MAP_PRIVATE | libc::MAP_ANONYMOUS;
        libc::mmap(std::ptr::null_mut(), 4096, how, flags, -1, 0) != libc::MAP_FAILED
    });
    note("memory to write and run", code);
    // SAFETY: takes numbers only, here and below.
    let namespace = works(|| unsafe { libc::unshare(libc::CLONE_NEWUSER) == 0 });
    note("new namespace", namespace);
    let personality = works(|| unsafe { libc::personality(libc::ADDR_NO_RANDOMIZE as _) >= 0 });
    note("personality", personality);
    for (name, which) in [
        ("processor time", libc::RLIMIT_CPU),
        ("address space", libc::RLIMIT_AS),
        ("open files", libc::RLIMIT_NOFILE),
        ("file size", libc::RLIMIT_FSIZE),
    ] {
        let mut limit = libc::rlimit {
            rlim_cur: 0,
            rlim_max: 0,
        };
        // SAFETY: `limit` outlives the call.
        unsafe { libc::getrlimit(which, &mut limit) };
        note(name, format!("{}:{}", limit.rlim_cur, limit.rlim_max));
    }
    // SAFETY: takes numbers only.
    let nice = unsafe { libc::getpriority(libc::PRIO_PROCESS, 0) };
    note("priority", nice.to_string());
    let score = fs::read_to_string("/proc/self/oom_score_adj").unwrap_or_default();
    note("ended first", score.trim().into());
    report
}

/// A file in the `/tmp` that all programs share.
fn shared_tmp(test: u32) -> PathBuf {
    format!("/tmp/vesper-test-{test}").into()
}

/// The signal that ends a child which does this, or 0.
fn ended_by(what: impl FnOnce()) -> String {
    // SAFETY: there is one thread, and the child ends without coming back here.
    unsafe {
        let child = libc::fork();
        if child == 0 {
            what();
            libc::_exit(0);
        }
        let mut status = 0;
        if child < 0 || libc::waitpid(child, &mut status, 0) != child {
            return "not tried".into();
        }
        std::process::ExitStatus::from_raw(status)
            .signal()
            .unwrap_or(0)
            .to_string()
    }
}

/// Whether a child gets this done, or how it ended. "no" is only what isn't allowed, not another error.
fn works(what: impl FnOnce() -> bool) -> String {
    // SAFETY: there is one thread, and the child ends without coming back here.
    unsafe {
        let child = libc::fork();
        if child == 0 {
            let done = what();
            // The kernel's numbers for errors fit.
            libc::_exit(if done { 0 } else { *libc::__errno_location() });
        }
        let mut status = 0;
        if child < 0 || libc::waitpid(child, &mut status, 0) != child {
            return "not tried".into();
        }
        match std::process::ExitStatus::from_raw(status).code() {
            Some(0) => "yes".into(),
            Some(libc::EPERM | libc::EACCES) => "no".into(),
            Some(error) => format!("error {error}"),
            None => "ended".into(),
        }
    }
}

// ---- The units ----

fn runtime() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR")
        .expect("XDG_RUNTIME_DIR: log in first")
        .into()
}

fn socket(kind: Kind) -> PathBuf {
    runtime().join(vesper_search::extract_unit::socket(kind))
}

fn systemctl(args: &[&str]) -> String {
    let out = Command::new("systemctl")
        .arg("--user")
        .args(args)
        .output()
        .unwrap();
    assert!(out.status.success(), "systemctl {args:?}: {out:?}");
    String::from_utf8(out.stdout).unwrap()
}

/// One kind's units, with this program or the real one in the place of the installed one.
struct Units(&'static str);

impl Units {
    fn start(kind: Kind, program: &Path, more: &str) -> Units {
        let folder = runtime().join("systemd/user");
        fs::create_dir_all(&folder).unwrap();
        let (name, unit, socket) = units(kind);
        // Programs in home can't be started with ProtectHome: it is shown to the unit elsewhere.
        let service = unit.replace("ExecStart=/usr/bin/vesper-search", "ExecStart=/tmp/helper");
        assert_ne!(service, unit);
        let service = format!(
            "{service}\nBindReadOnlyPaths={}:/tmp/helper\n{more}\n",
            program.display()
        );
        let units = Units(name);
        fs::write(folder.join(format!("{name}@.service")), service).unwrap();
        fs::write(folder.join(format!("{name}.socket")), socket).unwrap();
        systemctl(&["daemon-reload"]);
        systemctl(&["restart", &format!("{name}.socket")]);
        units
    }

    fn list(&self) -> String {
        let all = format!("{}@*", self.0);
        systemctl(&["list-units", "--no-legend", "--plain", "--all", &all])
    }

    /// Waits for systemd to have cleared up after all of them.
    fn none_left(&self) {
        let until = Instant::now() + PATIENCE;
        while self.list().lines().count() > 0 {
            assert!(Instant::now() < until, "a helper's unit stays: {}", self.list());
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

impl Drop for Units {
    fn drop(&mut self) {
        let user = |args: &[&str]| drop(Command::new("systemctl").arg("--user").args(args).output());
        let (socket, services) = (format!("{}.socket", self.0), format!("{}@*.service", self.0));
        user(&["stop", &socket, &services]);
        for unit in [socket, format!("{}@.service", self.0)] {
            let _ = fs::remove_file(runtime().join("systemd/user").join(unit));
        }
        user(&["daemon-reload"]);
    }
}

/// The group of a helper's unit, which has the unit's name.
fn group_of(worker: &Worker) -> PathBuf {
    let group = fs::read_to_string(format!("/proc/{}/cgroup", worker.pid())).unwrap();
    Path::new("/sys/fs/cgroup").join(group.trim().strip_prefix("0::/").unwrap())
}

/// The unit's own limits hold for it, in the user's manager too.
fn has_its_limits(group: &Path) {
    for (limit, value) in [
        ("memory.max", "805306368"),
        ("memory.swap.max", "0"),
        ("pids.max", "4"),
    ] {
        let is = fs::read_to_string(group.join(limit)).unwrap();
        assert_eq!(is.trim(), value, "{limit}");
    }
}

/// One that did its work ends well, and leaves nothing in the journal.
fn left_no_word(group: &Path) {
    let unit = group.file_name().unwrap().to_str().unwrap();
    let journal = Command::new("journalctl")
        .args(["--user", "-b", "-q", "-o", "cat", "-u", unit])
        .output()
        .unwrap();
    let journal = String::from_utf8_lossy(&journal.stdout).into_owned();
    assert!(journal.is_empty(), "{journal}");
}

fn connect() -> io::Result<Worker> {
    Worker::connect(&socket(Kind::Own), Kind::Own, PATIENCE)
}

/// A file whose first letter tells this program, as a helper, what to do.
fn file(dir: &TempDir, text: &str) -> File {
    let path = dir.file("some.txt");
    fs::write(&path, text).unwrap();
    File::open(path).unwrap()
}

fn text(outcome: Outcome) -> String {
    match outcome {
        Outcome::Text { text, .. } => text,
        other => panic!("{other:?}"),
    }
}

/// One test, as there is one set of units.
#[test]
fn helpers_of_systemd_are_locked_in_and_ended() {
    if std::env::var_os("VESPER_TEST_UNITS").is_none() {
        eprintln!("skipped: VESPER_TEST_UNITS isn't set");
        return;
    }
    // In home, so not in the temporary folder.
    let home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let canary = home.join(format!(".vesper-test-canary-{}", std::process::id()));
    fs::write(&canary, "canary").unwrap();
    let tmp = shared_tmp(std::process::id());
    fs::write(&tmp, "canary").unwrap();
    let result = std::panic::catch_unwind(|| {
        the_real_helper();
        the_real_helper_for_pdfs();
        a_helper_taken_over(&canary);
    });
    fs::remove_file(&canary).unwrap();
    fs::remove_file(&tmp).unwrap();
    result.unwrap();
}

fn the_real_helper() {
    let units = Units::start(Kind::Own, Path::new(env!("CARGO_BIN_EXE_vesper-search")), "");
    let dir = TempDir::new();

    let began = Instant::now();
    let mut worker = connect().unwrap();
    println!("a helper starts in {} ms", began.elapsed().as_millis());
    let locks = worker.confined();
    assert!(locks.seccomp && locks.landlock >= 6, "{locks:?}");
    for words in ["first file", "second file"] {
        assert_eq!(
            text(worker.read(&file(&dir, words), Group::Text, FILE_TIME)),
            words
        );
    }

    let group = group_of(&worker);
    has_its_limits(&group);
    drop(worker);
    units.none_left();
    left_no_word(&group);
    let worker = connect().unwrap();

    // Two at a time, and a third when one is done.
    let second = connect().unwrap();
    assert!(connect().is_err());
    drop((worker, second));
    units.none_left();
    connect().unwrap();
    units.none_left();

    // From inside the daemon's own sandbox.
    let words = home_file();
    let mut run = Command::new("systemd-run");
    run.args(["--user", "--pipe", "--wait", "--quiet", "--collect"]);
    let own = [
        "Type=",
        "BusName=",
        "ExecStart=",
        "Restart",
        "Environment=",
        "WantedBy=",
    ];
    let sandbox = DAEMON.split("[Service]").nth(1).unwrap().lines();
    for line in
        sandbox.filter(|l| l.contains('=') && !l.starts_with('#') && !own.iter().any(|o| l.starts_with(o)))
    {
        // Those two make folders.
        if !line.starts_with("StateDirectory") && !line.starts_with("ConfigurationDirectory") {
            run.args(["-p", line]);
        }
    }
    let out = run
        .arg(format!("--setenv=VESPER_TEST_AS_DAEMON={}", words.display()))
        .arg(std::env::current_exe().unwrap())
        .output()
        .unwrap();
    fs::remove_file(words).unwrap();
    let said = String::from_utf8_lossy(&out.stdout);
    assert!(
        said.contains("text: \"from the daemon\"") && said.contains("gone: true"),
        "{out:?}"
    );
    units.none_left();
}

/// `pdftotext` can do its work with all that the unit takes from it.
fn the_real_helper_for_pdfs() {
    let units = Units::start(Kind::Pdf, Path::new(env!("CARGO_BIN_EXE_vesper-search")), "");
    let connect = || Worker::connect(&socket(Kind::Pdf), Kind::Pdf, PATIENCE);
    let dir = TempDir::new();
    let path = dir.path("a.pdf");
    let read = |bytes: &[u8]| {
        fs::write(&path, bytes).unwrap();
        let mut worker = connect().unwrap();
        let outcome = worker.read(&File::open(&path).unwrap(), Group::Pdf, FILE_TIME);
        assert!(worker.is_done(), "it reads one");
        outcome
    };
    assert_eq!(
        text(read(&made::pages(&["An okapi", "Page two"], ""))),
        "An okapi\nPage two"
    );
    assert_eq!(read(b"no PDF"), Outcome::Skipped(Skip::Binary));
    units.none_left();

    let worker = connect().unwrap();
    let locks = worker.confined();
    assert!(locks.seccomp && locks.landlock >= 6, "{locks:?}");
    let group = group_of(&worker);
    assert!(
        group.to_str().unwrap().contains("/vesper-search-extract-pdf@"),
        "{group:?}"
    );
    has_its_limits(&group);
    let limits = fs::read_to_string(format!("/proc/{}/limits", worker.pid())).unwrap();
    let dumps = limits
        .lines()
        .find(|l| l.starts_with("Max core file size"))
        .unwrap();
    assert_eq!(
        dumps.split_whitespace().skip(4).take(2).collect::<Vec<_>>(),
        ["1", "1"]
    );
    drop(worker);
    units.none_left();
    left_no_word(&group);

    drop(units);
    a_pdftotext_taken_over();
    let _units = Units::start(Kind::Pdf, Path::new(env!("CARGO_BIN_EXE_vesper-search")), "");

    // One kind isn't taken for the other.
    let error = Worker::connect(&socket(Kind::Pdf), Kind::Own, PATIENCE)
        .err()
        .unwrap();
    assert!(error.to_string().contains("isn't the helper"), "{error}");
}

/// The unit's walls and the helper's together, around a `pdftotext` that does what it likes.
fn a_pdftotext_taken_over() {
    let more = "Environment=VESPER_TEST_PDF_HELPER=1";
    let units = Units::start(Kind::Pdf, &std::env::current_exe().unwrap(), more);
    let dir = TempDir::new();
    let read = |orders: &str| {
        let mut worker = Worker::connect(&socket(Kind::Pdf), Kind::Pdf, PATIENCE).unwrap();
        worker.read(&file(&dir, orders), Group::Pdf, FILE_TIME)
    };
    // Not even whether a file is there, but for the system's.
    let words = home_file();
    let orders = format!("{}\n/run/user\n/usr/lib", words.display());
    let seen = text(read(&orders));
    fs::remove_file(words).unwrap();
    assert!(seen.starts_with("[false, ") && seen.ends_with("true]"), "{seen}");
    for name in ["/run/systemd/journal/socket", "/run/systemd/journal/dev-log"] {
        let got = read(&format!("send {name}"));
        // How it ended is known to systemd only.
        assert_eq!(got, Outcome::Failed(Fail::Killed), "{name}");
    }
    units.none_left();
}

/// A file that a service with a `/tmp` of its own finds too.
fn home_file() -> PathBuf {
    let home = PathBuf::from(std::env::var_os("HOME").unwrap());
    let path = home.join(format!(".vesper-test-words-{}", std::process::id()));
    fs::write(&path, "from the daemon").unwrap();
    path
}

fn a_helper_taken_over(canary: &Path) {
    let more = format!(
        "Environment=VESPER_TEST_CANARY={} VESPER_TEST_PID={}",
        canary.display(),
        std::process::id()
    );
    let dir = TempDir::new();
    let manager = systemctl(&["show", "-P", "UserspaceTimestampMonotonic"]);

    // Before it locks itself in: what the unit's options do alone. The unit for PDFs too, though
    // what it starts here is this same program.
    let report = |kind, group| {
        let units = Units::start(kind, &std::env::current_exe().unwrap(), &more);
        let mut worker = Worker::connect(&socket(kind), kind, PATIENCE).unwrap();
        let report = text(worker.read(&file(&dir, "report"), group, FILE_TIME));
        drop(worker);
        units.none_left();
        report
    };
    let expected = format!(
        "home: no\nhome through a process: no\nhome through a process: no\n/media: no\n/mnt: no\n/srv: no\n\
         /tmp: no\n/dev: no\nsystem: read-only\nbus: no\nbus: no\n\
         unix socket: no\ninet socket: no\nnetlink socket: no\nnetwork: no\nwriting: no\n\
         io_uring: {0}\nanother program: no\nsignals: {0}\nother calls: {0}\n\
         memory to write and run: no\nnew namespace: no\npersonality: no\n\
         processor time: 60:61\naddress space: 1073741824:1073741824\nopen files: 32:32\nfile size: 0:0\n\
         priority: 19\nended first: 1000\n",
        libc::SIGSYS
    );
    assert_eq!(report(Kind::Own, Group::Text), expected);
    assert_eq!(report(Kind::Pdf, Group::Pdf), expected, "the unit for PDFs");
    let units = Units::start(Kind::Own, &std::env::current_exe().unwrap(), &more);

    // One that never finishes is ended, and is really gone.
    let mut worker = connect().unwrap();
    let outcome = worker.read(&file(&dir, "spin"), Group::Text, Duration::from_secs(1));
    assert_eq!(outcome, Outcome::Failed(Fail::Timeout));
    assert!(worker.is_done());
    assert!(is_gone(worker.pid()));

    // How one ended isn't known here, so a file gets a second helper before it is blamed.
    for what in ["crash", "memory"] {
        let mut started = 0;
        let outcome = Helpers::new(|_| {
            started += 1;
            connect()
        })
        .read(&file(&dir, what), Group::Text)
        .unwrap();
        assert_eq!((outcome, started), (Outcome::Failed(Fail::Killed), 2), "{what}");
    }

    // Nothing of it stays, the next file is read, and the user's manager is the same as before.
    units.none_left();
    assert_eq!(
        text(connect().unwrap().read(&file(&dir, "x"), Group::Text, FILE_TIME)),
        "nothing"
    );
    assert_eq!(systemctl(&["show", "-P", "UserspaceTimestampMonotonic"]), manager);
}

/// Without the units there is no helper, and an error says so.
#[test]
fn no_socket_and_a_wrong_answer_are_errors() {
    let dir = TempDir::new();
    let path = dir.path("socket");
    let error = Worker::connect(&path, Kind::Own, PATIENCE).err().unwrap();
    assert_eq!(error.kind(), io::ErrorKind::NotFound);
    let long = dir.path(&"x".repeat(200));
    assert_eq!(
        Worker::connect(&long, Kind::Own, PATIENCE).err().unwrap().kind(),
        io::ErrorKind::InvalidInput
    );

    // Nobody answers.
    let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
    let error = Worker::connect(&path, Kind::Own, Duration::from_millis(200))
        .err()
        .unwrap();
    assert_eq!(error.kind(), io::ErrorKind::TimedOut);

    // Something answers that is no helper, with a hello that would do: this program must not
    // take itself for one, or it would end itself.
    drop(listener.accept().unwrap());
    let answer = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        io::Write::write_all(&mut stream, &[b'V', b'S', b'X', 1, 1, 6, 0, 0]).unwrap();
        listener
    });
    let error = Worker::connect(&path, Kind::Own, PATIENCE)
        .err()
        .unwrap()
        .to_string();
    assert!(error.contains("isn't the helper"), "{error}");
    drop(answer.join().unwrap());
}
