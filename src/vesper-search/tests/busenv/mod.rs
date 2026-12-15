//! A private session bus for one test, the daemon on it, a client, and stand-ins for
//! systemd and the file manager. Linux only; include with `mod busenv;` from a test
//! file that has `#![cfg(target_os = "linux")]` and `mod common;`.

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
use std::io::ErrorKind;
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
    child: Child,
    pub address: String,
}

impl Drop for Bus {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// A private bus with no activatable services (nothing outside the test can answer on
/// it), its files in `t`. None, with the reason printed, when `dbus-daemon` is not
/// installed.
pub fn start_bus(t: &TempDir) -> Option<Bus> {
    let socket = t.path("bus");
    let address = format!("unix:path={}", socket.display());
    let config = t.path("bus.conf");
    fs::write(
        &config,
        format!(
            "<!DOCTYPE busconfig PUBLIC \"-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN\" \
             \"http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd\">\n\
             <busconfig>\n  <type>session</type>\n  <listen>{address}</listen>\n  <auth>EXTERNAL</auth>\n  \
             <policy context=\"default\">\n    <allow send_destination=\"*\" eavesdrop=\"true\"/>\n    \
             <allow eavesdrop=\"true\"/>\n    <allow own=\"*\"/>\n  </policy>\n</busconfig>\n"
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
        .stderr(File::create(t.path("bus.log")).unwrap())
        .spawn()
    {
        Ok(c) => c,
        Err(e) if e.kind() == ErrorKind::NotFound => {
            // Output is captured, so a skip is invisible: on CI it is a failure.
            assert!(
                std::env::var_os("CI").is_none(),
                "dbus-daemon is not installed, and these tests must run on CI"
            );
            eprintln!("skipped: dbus-daemon is not installed");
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

pub struct Env {
    // Dropped first: the bus ends before its folder goes.
    pub bus: Bus,
    pub t: TempDir,
}

impl Env {
    /// None (with the reason printed) when `dbus-daemon` is not installed.
    pub fn new() -> Option<Env> {
        let t = TempDir::new();
        let bus = start_bus(&t)?;
        Some(Env { bus, t })
    }

    pub fn client(&self) -> Client {
        Client {
            conn: Connection::new_address(&self.bus.address).unwrap(),
        }
    }

    /// The tool, aimed at the private bus.
    pub fn command(&self) -> Command {
        let mut cmd = self.t.command();
        // English texts whatever the machine's language.
        cmd.env("DBUS_SESSION_BUS_ADDRESS", &self.bus.address)
            .env("LC_ALL", "C.UTF-8");
        cmd
    }

    pub fn home(&self) -> PathBuf {
        self.t.path("home")
    }

    pub fn db(&self) -> PathBuf {
        self.t.path("state/vesper/search/index.sqlite")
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
    pub member: String,
    pub args: Vec<V>,
}

impl Call {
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
}

/// A service on the bus that records the calls it gets and answers them.
pub struct Stub {
    calls: Arc<Mutex<Vec<Call>>>,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl Stub {
    pub fn start(address: &str, name: &'static str, answer: Answer) -> Stub {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let (ready_tx, ready_rx) = mpsc::channel();
        let (c, s, address) = (Arc::clone(&calls), Arc::clone(&stop), address.to_string());
        let handle = std::thread::spawn(move || {
            let conn = Connection::new_address(&address).unwrap();
            conn.request_name(name, false, false, true).unwrap();
            ready_tx.send(()).unwrap();
            while !s.load(Ordering::SeqCst) {
                let Ok(Some(msg)) = conn.channel().blocking_pop_message(Duration::from_millis(50)) else {
                    continue;
                };
                if msg.msg_type() != MessageType::MethodCall {
                    continue;
                }
                c.lock().unwrap().push(Call {
                    member: msg.member().map(|m| m.to_string()).unwrap_or_default(),
                    args: msg.get_items().iter().map(V::from).collect(),
                });
                let reply = match answer {
                    Answer::Path(p) => msg.method_return().append1(dbus::Path::new(p).unwrap()),
                    Answer::Nothing => msg.method_return(),
                    Answer::Error(n) => {
                        msg.error(&ErrorName::new(n).unwrap(), &CString::new("refused").unwrap())
                    }
                };
                let _ = conn.channel().send(reply);
            }
        });
        ready_rx.recv_timeout(Duration::from_secs(10)).unwrap();
        Stub {
            calls,
            stop,
            handle: Some(handle),
        }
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
