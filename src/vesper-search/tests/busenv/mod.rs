//! mod.rs
//!
//! A private session bus for one test, the daemon on it, a client, and stand-ins for
//! systemd and the file manager. Linux only; include with `mod busenv;` from a test
//! file that has `#![cfg(target_os = "linux")]` and `mod common;`.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

#![allow(dead_code)]

use crate::common::TempDir;
use dbus::Message;
use dbus::arg::messageitem::MessageItem;
use dbus::arg::{ArgType, PropMap, RefArg};
use dbus::blocking::Connection;
use dbus::message::MessageType;
use dbus::strings::ErrorName;
use std::collections::HashSet;
use std::ffi::CString;
use std::fs::{self, File};
use std::io::{ErrorKind, Write};
use std::os::unix::process::ExitStatusExt;
use std::path::PathBuf;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

pub const SERVICE: &str = "org.vesper.Search";
pub const RUNNER_PATH: &str = "/runner";
pub const RUNNER: &str = "org.kde.krunner1";
pub const CONTROL_PATH: &str = "/org/vesper/Search";
pub const CONTROL: &str = "org.vesper.Search1";
pub const ERR: &str = "org.vesper.Search1.Error";

/// Polls `ready` for up to `secs` seconds.
pub fn wait(description: &str, secs: u64, mut ready: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(secs);
    while !ready() {
        assert!(Instant::now() < deadline, "timed out waiting for {description}");
        std::thread::sleep(Duration::from_millis(25));
    }
}

/// The `dbus-daemon` of one test, killed when dropped.
pub struct Bus {
    pub child: Child,
    pub address: String,
}

impl Drop for Bus {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A private bus with no activatable services (nothing outside the test can answer on
/// it), its files in `t`. Messages may be as large as on Debian's session
/// bus. A missing daemon can be skipped explicitly outside CI.
pub fn start_bus(t: &TempDir) -> Option<Bus> {
    start_bus_named(t, "bus", "")
}

/// A second private bus (standing in for the system bus), files named after `name`,
/// with `extra` added to its configuration.
pub fn start_bus_named(t: &TempDir, name: &str, extra: &str) -> Option<Bus> {
    let socket = t.path(name);
    let address = format!("unix:path={}", socket.display());
    let config = t.path(&format!("{name}.conf"));
    fs::write(
        &config,
        format!(
            "<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN\" \
             \"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd\">\n\
             <busconfig>\n  <type>session</type>\n  <listen>{address}</listen>\n  <auth>EXTERNAL</auth>\n  \
             <policy context=\"default\">\n    <allow send_destination=\"*\" eavesdrop=\"true\"/>\n    \
             <allow eavesdrop=\"true\"/>\n    <allow own=\"*\"/>\n  </policy>\n  \
             <limit name=\"max_incoming_bytes\">1000000000</limit>\n  \
             <limit name=\"max_outgoing_bytes\">1000000000</limit>\n  \
             <limit name=\"max_message_size\">1000000000</limit>\n  {extra}\n</busconfig>\n"
        ),
    )
    .unwrap();
    let child = match Command::new("dbus-daemon")
        .env("LC_ALL", "C.UTF-8")
        .arg("--config-file")
        .arg(&config)
        .args(["--nofork", "--nopidfile"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(File::create(t.path(&format!("{name}.log"))).unwrap())
        .spawn()
    {
        Ok(c) => c,
        Err(e) if e.kind() == ErrorKind::NotFound => {
            assert!(
                std::env::var_os("CI").is_none(),
                "dbus-daemon is not installed, and these tests must run on CI"
            );
            assert!(
                std::env::var("VESPER_SKIP_BUS_TESTS").as_deref() == Ok("1"),
                "dbus-daemon is required (set VESPER_SKIP_BUS_TESTS=1 to skip locally)"
            );
            // Direct stderr keeps the explicit skip visible under libtest capture.
            writeln!(
                std::io::stderr().lock(),
                "skipped: dbus-daemon is not installed and VESPER_SKIP_BUS_TESTS=1"
            )
            .unwrap();
            return None;
        }
        Err(e) => panic!("can't start dbus-daemon: {e}"),
    };
    let bus = Bus { child, address };
    wait("the private bus", 10, || {
        Connection::new_address(&bus.address).is_ok()
    });
    Some(bus)
}

/// Build a test interposer in the fixture and load it only into this child.
pub fn preload(t: &TempDir, source: &str, cmd: &mut Command) {
    let lib = t.path("hook.so");
    let source = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/busenv")
        .join(source);
    let output = Command::new("cc")
        .current_dir(&t.0)
        .env("TMPDIR", &t.0)
        .args(["-shared", "-fPIC", "-o"])
        .arg(&lib)
        .arg(source)
        .output()
        .expect("cc is required to build the daemon test hook");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    // ld.so splits LD_PRELOAD on spaces and colons.
    let text = lib.to_str().expect("a UTF-8 temp path");
    assert!(!text.contains([' ', ':']), "LD_PRELOAD can't hold {text:?}");
    cmd.env("LD_PRELOAD", lib);
}

pub struct Env {
    // Dropped first: the buses end before their folder goes.
    pub bus: Bus,
    /// Stands in for the system bus (UPower).
    pub system: Bus,
    pub t: TempDir,
}

impl Env {
    /// None only for an explicitly skipped missing bus daemon.
    pub fn new() -> Option<Env> {
        Env::with_session_config("")
    }

    /// As `new`, with `extra` added to the session bus's configuration (limits, say).
    pub fn with_session_config(extra: &str) -> Option<Env> {
        let t = TempDir::new();
        let bus = start_bus_named(&t, "bus", extra)?;
        let system = start_bus_named(&t, "system-bus", "")?;
        Some(Env { bus, system, t })
    }

    pub fn client(&self) -> Client {
        Client {
            conn: Connection::new_address(&self.bus.address).unwrap(),
        }
    }

    /// Something that sees every message on the bus from now on.
    pub fn monitor(&self) -> Monitor {
        let Client { conn } = self.client();
        let (bus, path) = ("org.freedesktop.DBus", "/org/freedesktop/DBus");
        let m = Message::new_method_call(bus, path, "org.freedesktop.DBus.Monitoring", "BecomeMonitor");
        let m = m.unwrap().append2(Vec::<&str>::new(), 0u32);
        conn.channel()
            .send_with_reply_and_block(m, Duration::from_secs(5))
            .unwrap();
        Monitor { conn, seen: vec![] }
    }

    /// A client of the stand-in system bus.
    pub fn system_client(&self) -> Client {
        Client {
            conn: Connection::new_address(&self.system.address).unwrap(),
        }
    }

    /// The tool, aimed at the private bus.
    pub fn command(&self) -> Command {
        let mut cmd = self.t.command();
        // English texts whatever the machine's language.
        cmd.env("DBUS_SESSION_BUS_ADDRESS", &self.bus.address)
            .env("LC_ALL", "C.UTF-8")
            // A private system bus too (UPower), and no compositor unless a test brings
            // one: the machine's own never leak in.
            .env("DBUS_SYSTEM_BUS_ADDRESS", &self.system.address)
            .env_remove("WAYLAND_DISPLAY");
        cmd
    }

    pub fn home(&self) -> PathBuf {
        self.t.path("home")
    }

    pub fn db(&self) -> PathBuf {
        self.t.path("state/vesper/search/index.sqlite")
    }

    /// Whether the index itself has a row called `name`. `Match` doesn't tell: it checks each
    /// result on disk, so a deleted file's row that stayed is never shown.
    pub fn indexed(&self, name: &str) -> bool {
        let db = rusqlite::Connection::open_with_flags(self.db(), rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .unwrap();
        let sql = "SELECT EXISTS(SELECT 1 FROM entries WHERE raw = ?1)";
        db.query_row(sql, [name.as_bytes()], |r| r.get(0)).unwrap()
    }

    pub fn wait_unindexed(&self, name: &str) {
        wait(&format!("{name} to leave the index"), 20, || !self.indexed(name));
    }

    pub fn policy_file(&self) -> PathBuf {
        self.t.path("config/vesper/search.conf")
    }

    /// Starts the daemon and waits until it owns its name.
    pub fn daemon(&self, log: &str) -> Daemon {
        let mut d = self.spawn_daemon(log);
        let client = self.client();
        wait("the daemon's bus name", 20, || {
            d.alive();
            client.has_owner(SERVICE)
        });
        d
    }

    /// Starts the daemon and returns at once.
    pub fn spawn_daemon(&self, log: &str) -> Daemon {
        self.spawn_logged(log, self.command().arg("daemon"))
    }

    pub fn spawn_logged(&self, log: &str, cmd: &mut Command) -> Daemon {
        let log = self.t.path(log);
        let child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(File::create(&log).unwrap())
            .spawn()
            .unwrap();
        Daemon { child, log }
    }

    /// The daemon running on a fresh home folder holding `files` (a name ending in `/`
    /// is a folder), indexed: the first of `files` is found by `Match`.
    pub fn running(&self, files: &[&str]) -> (Daemon, Client) {
        self.t.dir("home");
        for f in files {
            match f.strip_suffix('/') {
                Some(dir) => {
                    self.t.dir(&format!("home/{dir}"));
                }
                None => {
                    self.t.file(&format!("home/{f}"));
                }
            }
        }
        let d = self.daemon("daemon.log");
        let c = self.client();
        if let Some(first) = files.iter().find(|f| !f.ends_with('/')) {
            let name = first.rsplit('/').next().unwrap();
            c.wait_match(name.trim_start_matches('='), name);
        }
        (d, c)
    }
}

/// See [`Env::monitor`].
pub struct Monitor {
    conn: Connection,
    seen: Vec<String>,
}

impl Monitor {
    /// How many calls of `member` have come by so far, whoever they were for.
    pub fn calls(&mut self, member: &str) -> usize {
        self.conn.channel().read_write(Some(Duration::ZERO)).unwrap();
        while let Some(m) = self.conn.channel().pop_message() {
            if m.msg_type() == MessageType::MethodCall {
                self.seen.extend(m.member().map(|m| m.to_string()));
            }
        }
        self.seen.iter().filter(|m| *m == member).count()
    }
}

pub struct Daemon {
    pub child: Child,
    log: PathBuf,
}

impl Daemon {
    pub fn logs(&self) -> String {
        fs::read_to_string(&self.log).unwrap_or_default()
    }

    /// How many times the log says the index became current.
    pub fn current_lines(&self) -> usize {
        self.logs().matches("index current").count()
    }

    /// Nothing the user searched for or opened is in the log: not the query texts, and
    /// no path under the test's folder.
    pub fn assert_private(&self, env: &Env, queries: &[&str]) {
        let log = self.logs();
        let root = env.t.0.to_str().unwrap();
        assert!(!log.contains(root), "a path is in the log: {log}");
        for q in queries {
            assert!(!log.contains(q), "{q:?} is in the log: {log}");
        }
    }

    pub fn alive(&mut self) {
        assert!(
            self.child.try_wait().unwrap().is_none(),
            "the daemon exited: {}",
            self.logs()
        );
    }

    pub fn exit(&mut self) -> ExitStatus {
        let mut status = None;
        wait("the daemon to exit", 20, || {
            status = self.child.try_wait().unwrap();
            status.is_some()
        });
        status.unwrap()
    }

    /// Sends it a signal that doesn't end it.
    pub fn signal_only(&self, signal: i32) {
        // SAFETY: the pid belongs to our unreaped child.
        assert_eq!(unsafe { libc::kill(self.child.id() as libc::pid_t, signal) }, 0);
    }

    pub fn signal(&mut self, signal: i32) -> ExitStatus {
        self.alive();
        // SAFETY: the pid belongs to our unreaped child.
        assert_eq!(unsafe { libc::kill(self.child.id() as libc::pid_t, signal) }, 0);
        self.exit()
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

/// Waits until nobody owns the daemon's name on `bus` (a daemon that was stopped has
/// closed its connection, but the bus notices a moment later).
pub fn wait_name_free(bus: &Bus) {
    let client = Client {
        conn: Connection::new_address(&bus.address).unwrap(),
    };
    wait("the daemon's name to be released", 10, || {
        !client.has_owner(SERVICE)
    });
}

/// How a call ended: the error name, if any.
pub fn error_name(e: &dbus::Error) -> String {
    e.name().unwrap_or("(no name)").to_string()
}

/// One result of `org.kde.krunner1.Match`.
#[derive(Debug, Clone)]
pub struct Item {
    pub id: String,
    pub text: String,
    pub icon: String,
    pub category_relevance: i32,
    pub relevance: f64,
    pub urls: Vec<String>,
    pub subtext: String,
    pub category: String,
}

type Raw = Vec<(String, String, String, i32, f64, PropMap)>;

pub struct Client {
    pub conn: Connection,
}

impl Client {
    pub fn call(
        &self,
        path: &str,
        iface: &str,
        member: &str,
        args: impl FnOnce(Message) -> Message,
    ) -> Result<Message, dbus::Error> {
        self.call_to(SERVICE, path, iface, member, Duration::from_secs(60), args)
    }

    pub fn call_to(
        &self,
        dest: &str,
        path: &str,
        iface: &str,
        member: &str,
        timeout: Duration,
        args: impl FnOnce(Message) -> Message,
    ) -> Result<Message, dbus::Error> {
        let msg = Message::new_method_call(dest, path, iface, member).unwrap();
        self.conn.channel().send_with_reply_and_block(args(msg), timeout)
    }

    pub fn has_owner(&self, name: &str) -> bool {
        self.call_to(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "NameHasOwner",
            Duration::from_secs(5),
            |m| m.append1(name),
        )
        .ok()
        .and_then(|r| r.read1::<bool>().ok())
        .unwrap_or(false)
    }

    /// The unique name that owns `name`, if any.
    pub fn owner(&self, name: &str) -> Option<String> {
        self.call_to(
            "org.freedesktop.DBus",
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "GetNameOwner",
            Duration::from_secs(5),
            |m| m.append1(name),
        )
        .ok()
        .and_then(|r| r.read1::<String>().ok())
    }

    /// Every unique name on the bus but this client's own.
    pub fn others(&self) -> Vec<String> {
        let names: Vec<String> = self
            .call_to(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "ListNames",
                Duration::from_secs(5),
                |m| m,
            )
            .unwrap()
            .read1()
            .unwrap();
        let me = self.conn.unique_name().to_string();
        names
            .into_iter()
            .filter(|n| n.starts_with(':') && *n != me)
            .collect()
    }

    pub fn control(&self, member: &str) -> Result<Message, dbus::Error> {
        self.call(CONTROL_PATH, CONTROL, member, |m| m)
    }

    /// Queue a control call on this connection without waiting for its reply.
    pub fn send_control(&self, member: &str, args: impl FnOnce(Message) -> Message) -> u32 {
        let msg = Message::new_method_call(SERVICE, CONTROL_PATH, CONTROL, member).unwrap();
        self.conn.channel().send(args(msg)).unwrap()
    }

    /// The next call or reply, skipping bus signals such as NameAcquired.
    pub fn next_message(&self) -> Message {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let left = deadline
                .checked_duration_since(Instant::now())
                .expect("timed out waiting for a bus message");
            if let Some(msg) = self.conn.channel().blocking_pop_message(left).unwrap() {
                if msg.msg_type() != MessageType::Signal {
                    return msg;
                }
            }
        }
    }

    /// Check each reply as it arrives. A later request can finish first.
    pub fn replies<const N: usize>(&self, serials: [u32; N], mut received: impl FnMut(u32, Message)) {
        let mut pending = HashSet::from(serials);
        while !pending.is_empty() {
            let msg = self.next_message();
            assert_eq!(msg.msg_type(), MessageType::MethodReturn, "{msg:?}");
            let serial = msg.get_reply_serial().unwrap();
            assert!(pending.remove(&serial), "unexpected reply to {serial}");
            received(serial, msg);
        }
    }

    pub fn control_with<A: dbus::arg::Append>(&self, member: &str, arg: A) -> Result<Message, dbus::Error> {
        self.call(CONTROL_PATH, CONTROL, member, |m| m.append1(arg))
    }

    /// Calls a control method and expects an empty reply.
    pub fn ok<A: dbus::arg::Append>(&self, member: &str, arg: A) {
        if let Err(e) = self.control_with(member, arg) {
            panic!("{member} failed: {e:?}");
        }
    }

    /// The error name of a control call that must fail.
    pub fn refused<A: dbus::arg::Append>(&self, member: &str, arg: A) -> String {
        match self.control_with(member, arg) {
            Err(e) => error_name(&e),
            Ok(_) => panic!("{member} should have been refused"),
        }
    }

    /// The error name of an argument-less control call that must fail.
    pub fn refused0(&self, member: &str) -> String {
        match self.control(member) {
            Err(e) => error_name(&e),
            Ok(_) => panic!("{member} should have been refused"),
        }
    }

    /// The error name and text of a control call that must fail.
    pub fn refused_text<A: dbus::arg::Append>(&self, member: &str, arg: A) -> (String, String) {
        match self.control_with(member, arg) {
            Err(e) => (error_name(&e), e.message().unwrap_or_default().to_string()),
            Ok(_) => panic!("{member} should have been refused"),
        }
    }

    pub fn status(&self) -> PropMap {
        self.control("Status").unwrap().read1().unwrap()
    }

    pub fn state(&self) -> String {
        self.status()["state"].0.as_str().unwrap().to_string()
    }

    pub fn wait_state(&self, state: &str) {
        wait(&format!("state {state}"), 20, || self.state() == state);
    }

    pub fn policy(&self) -> PropMap {
        self.control("Policy").unwrap().read1().unwrap()
    }

    pub fn strings(map: &PropMap, key: &str) -> Vec<String> {
        map[key]
            .0
            .as_iter()
            .unwrap()
            .map(|v| v.as_str().unwrap().to_string())
            .collect()
    }

    pub fn raw_match(&self, query: &str) -> Result<Raw, dbus::Error> {
        self.call(RUNNER_PATH, RUNNER, "Match", |m| m.append1(query))?
            .read1()
            .map_err(|e| dbus::Error::new_failed(&e.to_string()))
    }

    pub fn find(&self, query: &str) -> Vec<Item> {
        self.raw_match(query)
            .unwrap_or_else(|e| panic!("Match failed: {e:?}"))
            .into_iter()
            .map(|(id, text, icon, category_relevance, relevance, props)| Item {
                id,
                text,
                icon,
                category_relevance,
                relevance,
                urls: Client::strings(&props, "urls"),
                subtext: props["subtext"].0.as_str().unwrap().to_string(),
                category: props["category"].0.as_str().unwrap().to_string(),
            })
            .collect()
    }

    /// The names of the results for `query`.
    pub fn names(&self, query: &str) -> Vec<String> {
        let mut names: Vec<String> = self.find(query).into_iter().map(|i| i.text).collect();
        names.sort();
        names
    }

    pub fn wait_match(&self, query: &str, name: &str) {
        wait(&format!("{name} to be found"), 20, || {
            self.names(query).iter().any(|n| n == name)
        });
    }

    pub fn wait_gone(&self, query: &str, name: &str) {
        wait(&format!("{name} to go"), 20, || {
            !self.names(query).iter().any(|n| n == name)
        });
    }

    /// The match id of the file called `name`.
    pub fn id_of(&self, name: &str) -> String {
        self.find(name)
            .into_iter()
            .find(|i| i.text == name)
            .unwrap_or_else(|| panic!("{name} is not found"))
            .id
    }

    pub fn run(&self, id: &str, action: &str) {
        self.call(RUNNER_PATH, RUNNER, "Run", |m| m.append2(id, action))
            .unwrap_or_else(|e| panic!("Run failed: {e:?}"));
    }
}

/// Whether a status value has D-Bus type `want`.
pub fn is_type(map: &PropMap, key: &str, want: ArgType) -> bool {
    map.get(key).is_some_and(|v| v.0.arg_type() == want)
}

/// A call's arguments, in plain values.
#[derive(Debug, Clone, PartialEq)]
pub enum V {
    S(String),
    B(bool),
    A(Vec<V>),
    T(Vec<V>),
    Var(Box<V>),
    Other(String),
}

impl V {
    pub fn s(text: &str) -> V {
        V::S(text.to_string())
    }

    pub fn strs(items: &[&str]) -> V {
        V::A(items.iter().map(|s| V::s(s)).collect())
    }

    pub fn from(item: &MessageItem) -> V {
        match item {
            MessageItem::Str(s) => V::S(s.clone()),
            MessageItem::Bool(b) => V::B(*b),
            MessageItem::Array(a) => V::A(a.clone().into_vec().iter().map(V::from).collect()),
            MessageItem::Struct(v) => V::T(v.iter().map(V::from).collect()),
            MessageItem::Variant(b) => V::Var(Box::new(V::from(b))),
            other => V::Other(format!("{other:?}")),
        }
    }
}

#[derive(Debug, Clone)]
pub struct Call {
    path: String,
    interface: String,
    signature: String,
    pub member: String,
    pub args: Vec<V>,
}

impl Call {
    pub fn from_message(msg: &Message) -> Self {
        let mut signature = String::new();
        let mut args = msg.iter_init();
        while args.arg_type() != ArgType::Invalid {
            signature.push_str(&args.signature());
            args.next();
        }
        Self {
            path: msg.path().map(|p| p.to_string()).unwrap_or_default(),
            interface: msg.interface().map(|i| i.to_string()).unwrap_or_default(),
            member: msg.member().map(|m| m.to_string()).unwrap_or_default(),
            signature,
            args: msg.get_items().iter().map(V::from).collect(),
        }
    }

    pub fn assert_method(&self, path: &str, interface: &str, member: &str, signature: &str) {
        assert_eq!(self.path, path);
        assert_eq!(self.interface, interface);
        assert_eq!(self.member, member);
        assert_eq!(self.signature, signature);
    }

    /// A systemd unit property (the value inside its variant).
    pub fn property(&self, name: &str) -> Option<V> {
        let V::A(props) = self.args.get(2)? else {
            return None;
        };
        props.iter().find_map(|p| match p {
            V::T(kv) if kv.first() == Some(&V::s(name)) => match kv.get(1) {
                Some(V::Var(v)) => Some((**v).clone()),
                _ => None,
            },
            _ => None,
        })
    }
}

#[derive(Clone, Copy)]
pub enum Answer {
    /// A method return holding an object path (systemd's job).
    Path(&'static str),
    /// An empty method return.
    Nothing,
    /// An error of this name.
    Error(&'static str),
    /// A method return holding a boolean (the screen locker's `GetActive`).
    Bool(bool),
    /// A method return holding a variant boolean (a property's `Get`).
    VariantBool(bool),
    /// No reply at all.
    Silent,
}

/// A service on the bus that records the calls it gets and answers them.
pub struct Stub {
    calls: Arc<Mutex<Vec<Call>>>,
    answer: Arc<Mutex<Answer>>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
    /// Signals for the stub to send from its own connection (so they carry its name).
    signals: mpsc::Sender<Message>,
}

impl Stub {
    pub fn start(address: &str, name: &'static str, answer: Answer) -> Stub {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready_rx) = mpsc::channel();
        let (signals, to_send) = mpsc::channel::<Message>();
        let answer = Arc::new(Mutex::new(answer));
        let (c, s, address) = (Arc::clone(&calls), Arc::clone(&stop), address.to_string());
        let current = Arc::clone(&answer);
        let handle = std::thread::spawn(move || {
            let conn = Connection::new_address(&address).unwrap();
            conn.request_name(name, false, false, true).unwrap();
            ready_tx.send(()).unwrap();
            while !s.load(Ordering::SeqCst) {
                while let Ok(signal) = to_send.try_recv() {
                    let _ = conn.channel().send(signal);
                    conn.channel().flush();
                }
                let Ok(Some(msg)) = conn.channel().blocking_pop_message(Duration::from_millis(50)) else {
                    continue;
                };
                if msg.msg_type() != MessageType::MethodCall {
                    continue;
                }
                c.lock().unwrap().push(Call::from_message(&msg));
                let reply = match *current.lock().unwrap() {
                    Answer::Path(p) => msg.method_return().append1(dbus::Path::new(p).unwrap()),
                    Answer::Nothing => msg.method_return(),
                    Answer::Error(n) => {
                        msg.error(&ErrorName::new(n).unwrap(), &CString::new("refused").unwrap())
                    }
                    Answer::Bool(b) => msg.method_return().append1(b),
                    Answer::VariantBool(b) => msg.method_return().append1(dbus::arg::Variant(b)),
                    Answer::Silent => continue,
                };
                let _ = conn.channel().send(reply);
            }
        });
        ready_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        Stub {
            calls,
            answer,
            stop,
            handle: Some(handle),
            signals,
        }
    }

    /// How later calls are answered.
    pub fn set_answer(&self, answer: Answer) {
        *self.answer.lock().unwrap() = answer;
    }

    /// Sends `signal` from the stub's connection.
    pub fn emit(&self, signal: Message) {
        self.signals.send(signal).unwrap();
    }

    pub fn calls(&self) -> Vec<Call> {
        self.calls.lock().unwrap().clone()
    }

    pub fn wait_calls(&self, n: usize) -> Vec<Call> {
        wait(&format!("{n} calls"), 20, || self.calls().len() >= n);
        self.calls()
    }
}

impl Drop for Stub {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

/// A clean exit status: code 0, not a signal.
pub fn exited_cleanly(s: ExitStatus) -> bool {
    s.code() == Some(0) && s.signal().is_none()
}

/// What the stand-in compositor is told to do.
enum Do {
    Idled,
    Resumed,
    Close,
    RemoveGlobal(u32),
}

/// A request to the stand-in compositor's registry: wl_registry.bind.
#[derive(Clone, Debug, PartialEq)]
pub struct Bind {
    pub name: u32,
    pub interface: String,
    pub version: u32,
    pub id: u32,
}

/// What the stand-in compositor offers a new connection.
struct Offer {
    seat: bool,
    notifier: bool,
    /// Closes each new connection at once, before anything is set up.
    hang_up: bool,
}

#[derive(Default)]
struct Seen {
    connections: usize,
    binds: Vec<Bind>,
    /// get_idle_notification: (new id, timeout ms, seat).
    asks: Vec<(u32, u32, u32)>,
}

/// A stand-in compositor on a socket in the test's folder: announces a seat (name 7)
/// and the idle notifier (name 9), records what clients ask, and sends idled or
/// resumed, closes the connection or removes a global when told. Takes a new
/// connection after one closes.
pub struct Compositor {
    pub path: PathBuf,
    seen: Arc<Mutex<Seen>>,
    offer: Arc<Mutex<Offer>>,
    tell: mpsc::Sender<Do>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl Compositor {
    pub fn start(t: &TempDir) -> Compositor {
        use std::os::unix::net::UnixListener;
        let path = t.path("wayland-test");
        let listener = UnixListener::bind(&path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let seen = Arc::new(Mutex::new(Seen::default()));
        let (tell, told) = mpsc::channel::<Do>();
        let stop = Arc::new(AtomicBool::new(false));
        let offer = Arc::new(Mutex::new(Offer {
            seat: true,
            notifier: true,
            hang_up: false,
        }));
        let (seen2, stop2, offer2) = (Arc::clone(&seen), Arc::clone(&stop), Arc::clone(&offer));
        let handle = std::thread::spawn(move || {
            while !stop2.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        seen2.lock().unwrap().connections += 1;
                        if offer2.lock().unwrap().hang_up {
                            continue;
                        }
                        serve(stream, &seen2, &offer2, &told, &stop2);
                    }
                    Err(_) => std::thread::sleep(Duration::from_millis(10)),
                }
            }
        });
        Compositor {
            path,
            seen,
            offer,
            tell,
            stop,
            handle: Some(handle),
        }
    }

    pub fn connections(&self) -> usize {
        self.seen.lock().unwrap().connections
    }

    /// Whether new connections are offered a seat and the idle notifier.
    pub fn offer(&self, seat: bool, notifier: bool) {
        let mut o = self.offer.lock().unwrap();
        (o.seat, o.notifier) = (seat, notifier);
    }

    /// Whether new connections are closed at once, before anything is set up.
    pub fn hang_up(&self, on: bool) {
        self.offer.lock().unwrap().hang_up = on;
    }

    /// Waits until `n` connections have been made in all.
    pub fn wait_connections(&self, n: usize, secs: u64) {
        wait(&format!("{n} connections"), secs, || self.connections() >= n);
    }

    pub fn binds(&self) -> Vec<Bind> {
        self.seen.lock().unwrap().binds.clone()
    }

    /// Waits until clients have asked for `n` notifications in all; returns the last.
    pub fn wait_asks(&self, n: usize) -> (u32, u32, u32) {
        wait(&format!("{n} idle notification requests"), 20, || {
            self.seen.lock().unwrap().asks.len() >= n
        });
        *self.seen.lock().unwrap().asks.last().unwrap()
    }

    pub fn idled(&self) {
        self.tell.send(Do::Idled).unwrap();
    }

    pub fn resumed(&self) {
        self.tell.send(Do::Resumed).unwrap();
    }

    /// Closes the connection, as a compositor that exits.
    pub fn close(&self) {
        self.tell.send(Do::Close).unwrap();
    }

    /// Announces that global `name` (7 is the seat) is gone.
    pub fn remove_global(&self, name: u32) {
        self.tell.send(Do::RemoveGlobal(name)).unwrap();
    }
}

impl Drop for Compositor {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.take() {
            let _ = h.join();
        }
    }
}

/// Serves one client until it closes, or until told to close.
fn serve(
    mut stream: std::os::unix::net::UnixStream,
    seen: &Mutex<Seen>,
    offer: &Mutex<Offer>,
    told: &mpsc::Receiver<Do>,
    stop: &AtomicBool,
) {
    use std::io::{Read, Write};
    use vesper_search::idle::{Arg, encode};
    stream.set_read_timeout(Some(Duration::from_millis(20))).unwrap();
    let mut buf: Vec<u8> = Vec::new();
    let mut notification = None;
    while !stop.load(Ordering::SeqCst) {
        let mut chunk = [0u8; 1024];
        match stream.read(&mut chunk) {
            Ok(0) => return,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
            Err(_) => {}
        }
        while buf.len() >= 8 {
            let object = u32::from_ne_bytes(buf[0..4].try_into().unwrap());
            let word = u32::from_ne_bytes(buf[4..8].try_into().unwrap());
            let (size, opcode) = ((word >> 16) as usize, word & 0xffff);
            assert!(size >= 8 && size % 4 == 0, "a malformed request");
            if buf.len() < size {
                break;
            }
            let body: Vec<u8> = buf[8..size].to_vec();
            buf.drain(..size);
            let word_at = |i: usize| u32::from_ne_bytes(body[i..i + 4].try_into().unwrap());
            match (object, opcode) {
                // wl_display.sync(callback): announce, then done.
                (1, 0) => {
                    let callback = word_at(0);
                    let (seat, notifier) = {
                        let o = offer.lock().unwrap();
                        (o.seat, o.notifier)
                    };
                    let globals = [
                        (3, "wl_compositor", true),
                        (7, "wl_seat", seat),
                        (9, "ext_idle_notifier_v1", notifier),
                    ];
                    for (name, iface, _) in globals.into_iter().filter(|g| g.2) {
                        let _ = stream.write_all(&encode(
                            2,
                            0,
                            &[Arg::Uint(name), Arg::Str(iface), Arg::Uint(1)],
                        ));
                    }
                    let _ = stream.write_all(&encode(callback, 0, &[Arg::Uint(0)]));
                }
                // wl_registry.bind(name, interface, version, id): the string's length
                // counts its NUL, padded to 4 bytes with zeros.
                (2, 0) => {
                    let len = word_at(4) as usize;
                    let padded = len.div_ceil(4) * 4;
                    let text = &body[8..8 + padded];
                    assert_eq!(text[len - 1], 0, "the interface name ends in NUL");
                    assert!(text[len..].iter().all(|b| *b == 0), "padding is zeros");
                    seen.lock().unwrap().binds.push(Bind {
                        name: word_at(0),
                        interface: String::from_utf8(text[..len - 1].to_vec()).unwrap(),
                        version: word_at(8 + padded),
                        id: word_at(12 + padded),
                    });
                }
                // ext_idle_notifier_v1.get_idle_notification(id, timeout, seat), on the
                // object the client bound the notifier to.
                (o, 1)
                    if seen
                        .lock()
                        .unwrap()
                        .binds
                        .iter()
                        .any(|b| b.id == o && b.interface == "ext_idle_notifier_v1") =>
                {
                    notification = Some(word_at(0));
                    seen.lock()
                        .unwrap()
                        .asks
                        .push((word_at(0), word_at(4), word_at(8)));
                }
                _ => {}
            }
        }
        while let Ok(what) = told.try_recv() {
            match what {
                Do::Close => return,
                Do::RemoveGlobal(name) => {
                    let _ = stream.write_all(&encode(2, 1, &[Arg::Uint(name)]));
                }
                Do::Idled | Do::Resumed => {
                    if let Some(id) = notification {
                        let opcode = if matches!(what, Do::Idled) { 0 } else { 1 };
                        let _ = stream.write_all(&encode(id, opcode, &[]));
                    }
                }
            }
        }
    }
}
