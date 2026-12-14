//! The daemon's bus thread (Linux): `org.kde.krunner1` for the launcher and KRunner,
//! `org.vesper.Search1` for Settings and `ctl`, signals, and the policy.
//!
//! Calls are dispatched by hand from one `poll` loop: the bus connection, an eventfd
//! the writer wakes, the signalfd and the mount table. Calls the daemon makes itself
//! (systemd, the file manager) are sent without waiting; their replies come back
//! through the same loop, so a slow callee never stalls a search.

use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::sync::mpsc::Receiver;
use std::time::{Duration, Instant};

use dbus::Message;
use dbus::arg::{PropMap, RefArg, Variant};
use dbus::blocking::Connection;
use dbus::message::MessageType;
use dbus::strings::ErrorName;

use crate::daemon::{self, Cmd, Counters, EventFd, Note, Options, Writer, WriterSetup, poll_fd};
use crate::i18n::tr;
use crate::live::rules_for;
use crate::mime::{MIME_DIR, MimeTable};
use crate::policy::{self, Edit, Policy, escape_path, unescape_path};
use crate::rules::Rules;
use crate::runner;
use crate::store::{self, Store};

pub const SERVICE: &str = "org.vesper.Search";
pub const RUNNER_PATH: &str = "/runner";
pub const RUNNER: &str = "org.kde.krunner1";
pub const CONTROL_PATH: &str = "/org/vesper/Search";
pub const CONTROL: &str = "org.vesper.Search1";
/// With search off (or the policy in error), the daemon ends after this long without
/// a call, so D-Bus activation by KRunner doesn't start one process per keystroke.
const IDLE_EXIT: Duration = Duration::from_secs(60);

const RUNNER_XML: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.kde.krunner1">
    <method name="Actions"><arg name="matches" type="a(sss)" direction="out"/></method>
    <method name="Match"><arg name="query" type="s" direction="in"/><arg name="matches" type="a(sssida{sv})" direction="out"/></method>
    <method name="Run"><arg name="matchId" type="s" direction="in"/><arg name="actionId" type="s" direction="in"/></method>
    <method name="Teardown"/>
    <method name="SetActivationToken"><arg name="token" type="s" direction="in"/></method>
    <method name="Config"><arg name="config" type="a{sv}" direction="out"/></method>
  </interface>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect"><arg name="xml" type="s" direction="out"/></method>
  </interface>
</node>
"#;

const CONTROL_XML: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <interface name="org.vesper.Search1">
    <method name="Status"><arg name="status" type="a{sv}" direction="out"/></method>
    <method name="Policy"><arg name="policy" type="a{sv}" direction="out"/></method>
    <method name="SetEnabled"><arg name="enabled" type="b" direction="in"/></method>
    <method name="SetHidden"><arg name="hidden" type="b" direction="in"/></method>
    <method name="AddRoot"><arg name="path" type="s" direction="in"/></method>
    <method name="RemoveRoot"><arg name="path" type="s" direction="in"/></method>
    <method name="AddExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="RemoveExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="ResetPolicy"/>
    <method name="UnwatchedFolders"><arg name="paths" type="as" direction="out"/></method>
    <method name="Pause"/>
    <method name="Resume"/>
    <method name="Reindex"/>
  </interface>
  <interface name="org.freedesktop.DBus.Introspectable">
    <method name="Introspect"><arg name="xml" type="s" direction="out"/></method>
  </interface>
</node>
"#;

const ROOT_XML: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <node name="runner"/>
  <node name="org"/>
</node>
"#;

/// The policy file, or why it can't be used.
enum PolicyState {
    Good(Policy),
    /// Doesn't parse or can't be read: the index is left alone until it is fixed or
    /// reset.
    Bad(String),
}

/// A `SetEnabled(false)` call waiting for the index to be deleted.
struct Deleting {
    ok: Message,
    failed: Message,
}

struct Bus<'a> {
    conn: Connection,
    opts: &'a Options,
    policy: PolicyState,
    /// The rules searches follow: None while search is off or the policy is bad.
    rules: Option<Rules>,
    mountinfo: Vec<u8>,
    table: MimeTable,
    /// The read connection, and the writer epoch it was opened in.
    reader: Option<(u64, Store)>,
    writer: Option<Writer>,
    setup: WriterSetup,
    notes: Receiver<Note>,
    wake: Arc<EventFd>,
    counters: Arc<Counters>,
    unwatched: Vec<i64>,
    deleting: Vec<Deleting>,
    /// `ShowItems` calls in flight, by serial: the folder to open if it fails.
    shows: HashMap<u32, PathBuf>,
    last_call: Instant,
}

pub fn serve(opts: &Options, signals: OwnedFd) -> Result<(), String> {
    // Watches on, so the connection's descriptor can join the poll loop.
    let mut channel = dbus::channel::Channel::get_private(dbus::channel::BusType::Session)
        .map_err(|e| format!("can't reach the session bus: {e}"))?;
    channel.set_watch_enabled(true);
    let conn = Connection::from(channel);
    let got = conn
        .request_name(SERVICE, false, false, true)
        .map_err(|e| format!("can't take the bus name: {e}"))?;
    if got != dbus::blocking::stdintf::org_freedesktop_dbus::RequestNameReply::PrimaryOwner {
        eprintln!("vesper-search: already running");
        return Ok(());
    }
    // Opened before the table is read, so a change in between is signalled.
    let mounts =
        fs::File::open("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
    let mountinfo =
        fs::read("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
    let policy = match Policy::load(&opts.policy) {
        Ok(Some(p)) => PolicyState::Good(p),
        Ok(None) => {
            // First start: write the default, so Settings shows what is in effect.
            let p = Policy::default_for(&opts.home, &mountinfo);
            match p.save(&opts.policy) {
                Ok(()) => PolicyState::Good(p),
                Err(e) => PolicyState::Bad(format!("can't write the search policy: {e}")),
            }
        }
        Err(e) => PolicyState::Bad(e.to_string()),
    };
    let (notes_tx, notes) = std::sync::mpsc::channel();
    let wake = Arc::new(EventFd::new().map_err(|e| e.to_string())?);
    let counters = Arc::new(Counters::default());
    let db = store::follow_link(&opts.db).unwrap_or_else(|_| opts.db.clone());
    let setup = WriterSetup {
        private: daemon::private_files(&db),
        db,
        counters: Arc::clone(&counters),
        notes: notes_tx,
        bus_wake: Arc::clone(&wake),
    };
    let mut bus = Bus {
        conn,
        opts,
        policy,
        rules: None,
        mountinfo,
        table: MimeTable::load(Path::new(MIME_DIR)),
        reader: None,
        writer: None,
        setup,
        notes,
        wake,
        counters,
        unwatched: Vec::new(),
        deleting: Vec::new(),
        shows: HashMap::new(),
        last_call: Instant::now(),
    };
    match &bus.policy {
        PolicyState::Good(p) if p.enabled => {
            let p = p.clone();
            bus.turn_on(&p);
        }
        PolicyState::Good(_) => {
            // Off really means off: no index (a delete left half done is finished).
            if let Err(e) = crate::delete_index_now(&bus.setup.db) {
                eprintln!("vesper-search: can't delete the index: {e}");
            }
            eprintln!("vesper-search: file search is off");
        }
        PolicyState::Bad(why) => eprintln!("vesper-search: {why}; the index is left as it is"),
    }
    let result = bus.run(&signals, &mounts);
    bus.shut_down();
    result
}

impl Bus<'_> {
    fn run(&mut self, signals: &OwnedFd, mounts: &fs::File) -> Result<(), String> {
        let bus_fd = self.conn.channel().watch().fd;
        loop {
            self.dispatch()?;
            self.take_notes()?;
            let timeout = if self.writer.is_none() && self.deleting.is_empty() {
                let left = IDLE_EXIT.saturating_sub(self.last_call.elapsed());
                if left.is_zero() {
                    eprintln!("vesper-search: off and idle; exiting");
                    return Ok(());
                }
                left.as_millis().min(i32::MAX as u128) as i32
            } else {
                -1
            };
            let mut fds = [
                poll_fd(bus_fd, libc::POLLIN),
                poll_fd(self.wake.raw(), libc::POLLIN),
                poll_fd(signals.as_raw_fd(), libc::POLLIN),
                poll_fd(mounts.as_raw_fd(), libc::POLLPRI),
            ];
            // SAFETY: fds is a valid array of pollfd for its length.
            let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
            if n < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                return Err(format!("poll: {}", std::io::Error::last_os_error()));
            }
            if fds[2].revents != 0 {
                return Ok(());
            }
            if fds[1].revents != 0 {
                self.wake.drain();
            }
            if fds[3].revents & (libc::POLLPRI | libc::POLLERR) != 0 {
                if let Ok(text) = fs::read("/proc/self/mountinfo") {
                    self.mountinfo = text;
                    self.update_rules();
                }
            }
        }
    }

    /// Drops the reader first (the writer closes the index), then stops the writer.
    fn shut_down(&mut self) {
        self.reader = None;
        if let Some(w) = self.writer.take() {
            w.send(Cmd::Stop);
            w.join();
        }
    }

    /// Reads from the bus and handles everything queued.
    fn dispatch(&mut self) -> Result<(), String> {
        if self.conn.channel().read_write(Some(Duration::ZERO)).is_err() {
            return Err("lost the session bus".into());
        }
        while let Some(msg) = self.conn.channel().pop_message() {
            self.handle(msg);
        }
        self.conn.channel().flush();
        Ok(())
    }

    fn send(&self, msg: Message) -> Option<u32> {
        self.conn.channel().send(msg).ok()
    }

    fn handle(&mut self, msg: Message) {
        match msg.msg_type() {
            MessageType::MethodCall => {
                self.last_call = Instant::now();
                let no_reply = msg.get_no_reply();
                if let Some(reply) = self.call(&msg) {
                    if !no_reply {
                        self.send(reply);
                    }
                }
            }
            MessageType::MethodReturn => {
                if let Some(serial) = msg.get_reply_serial() {
                    self.shows.remove(&serial);
                }
            }
            MessageType::Error => {
                let serial = msg.get_reply_serial();
                let mut msg = msg;
                let name = msg
                    .as_result()
                    .err()
                    .and_then(|e| e.name().map(str::to_string))
                    .unwrap_or_default();
                match serial.and_then(|s| self.shows.remove(&s)) {
                    // No file manager answered: open the folder instead, as KIO does.
                    Some(folder) => self.open(&folder),
                    None => eprintln!("vesper-search: a call failed ({name})"),
                }
            }
            MessageType::Signal => {}
        }
    }

    /// The reply to a method call, or None to reply later.
    fn call(&mut self, msg: &Message) -> Option<Message> {
        let path = msg.path().map(|p| p.to_string()).unwrap_or_default();
        let iface = msg.interface().map(|i| i.to_string()).unwrap_or_default();
        let member = msg.member().map(|m| m.to_string()).unwrap_or_default();
        match (path.as_str(), iface.as_str(), member.as_str()) {
            (_, "org.freedesktop.DBus.Introspectable", "Introspect") => {
                let xml = match path.as_str() {
                    RUNNER_PATH => RUNNER_XML,
                    CONTROL_PATH => CONTROL_XML,
                    "/" => ROOT_XML,
                    _ => {
                        return Some(error(
                            msg,
                            "org.freedesktop.DBus.Error.UnknownObject",
                            "no such object",
                        ));
                    }
                };
                Some(msg.method_return().append1(xml))
            }
            (_, "org.freedesktop.DBus.Peer", "Ping") => Some(msg.method_return()),
            (RUNNER_PATH, RUNNER | "", m) => Some(self.runner_call(m, msg)),
            (CONTROL_PATH, CONTROL | "", m) => self.control_call(m, msg),
            _ => Some(error(
                msg,
                "org.freedesktop.DBus.Error.UnknownMethod",
                "no such method",
            )),
        }
    }

    fn runner_call(&mut self, member: &str, msg: &Message) -> Message {
        match member {
            "Match" => match msg.read1::<&str>() {
                Ok(query) => match self.matches(query) {
                    Ok(items) => msg.method_return().append1(items),
                    // A fixed text: KRunner logs errors, and they must not hold the query.
                    Err(()) => error(msg, "org.vesper.Search1.Error.Failed", "search failed"),
                },
                Err(_) => invalid(msg),
            },
            "Actions" => {
                let (id, text, icon) = runner::OPEN_FOLDER;
                msg.method_return()
                    .append1(vec![(id.to_string(), tr(None, text), icon.to_string())])
            }
            "Run" => match msg.read2::<&str, &str>() {
                Ok((id, action)) => {
                    self.run_match(id, action);
                    msg.method_return()
                }
                Err(_) => invalid(msg),
            },
            "Config" => msg.method_return().append1(PropMap::new()),
            // Nothing is kept between queries; KRunner 6.13 sends no token.
            "Teardown" | "SetActivationToken" => msg.method_return(),
            _ => error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "no such method"),
        }
    }

    fn control_call(&mut self, member: &str, msg: &Message) -> Option<Message> {
        let path_arg = || msg.read1::<&str>().ok().map(str::to_string);
        Some(match member {
            "Status" => msg.method_return().append1(self.status()),
            "Policy" => match &self.policy {
                PolicyState::Good(p) => msg.method_return().append1(policy_map(p)),
                PolicyState::Bad(why) => error(msg, "org.vesper.Search1.Error.PolicyError", why),
            },
            "SetEnabled" | "SetHidden" => match msg.read1::<bool>() {
                Ok(on) if member == "SetEnabled" => return self.edit(Edit::Enabled(on), msg),
                Ok(on) => return self.edit(Edit::Hidden(on), msg),
                Err(_) => invalid(msg),
            },
            "AddRoot" | "AddExclude" => match path_arg() {
                Some(p) => {
                    let p = PathBuf::from(p);
                    let e = if member == "AddRoot" {
                        Edit::AddRoot(p)
                    } else {
                        Edit::AddExclude(p)
                    };
                    return self.edit(e, msg);
                }
                None => invalid(msg),
            },
            "RemoveRoot" | "RemoveExclude" => match path_arg().as_deref().and_then(unescape_path) {
                Some(p) => {
                    let e = if member == "RemoveRoot" {
                        Edit::RemoveRoot(p)
                    } else {
                        Edit::RemoveExclude(p)
                    };
                    return self.edit(e, msg);
                }
                None => invalid(msg),
            },
            "ResetPolicy" => {
                let p = Policy::default_for(&self.opts.home, &self.mountinfo);
                return self.set_policy(p, msg);
            }
            "UnwatchedFolders" => {
                self.ensure_reader();
                let mut cache = HashMap::new();
                let paths: Vec<String> = match &self.reader {
                    Some((_, store)) => self
                        .unwatched
                        .iter()
                        .filter_map(|&id| store.path_of(id, &mut cache).ok().flatten())
                        .map(|p| escape_path(&p))
                        .collect(),
                    None => Vec::new(),
                };
                msg.method_return().append1(paths)
            }
            "Pause" | "Resume" | "Reindex" => match &self.writer {
                Some(w) => {
                    w.send(match member {
                        "Pause" => Cmd::Pause,
                        "Resume" => Cmd::Resume,
                        _ => Cmd::Reindex,
                    });
                    msg.method_return()
                }
                None => error(msg, "org.vesper.Search1.Error.NotRunning", "file search is off"),
            },
            _ => error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "no such method"),
        })
    }

    fn edit(&mut self, edit: Edit, msg: &Message) -> Option<Message> {
        let PolicyState::Good(current) = &self.policy else {
            return Some(error(
                msg,
                "org.vesper.Search1.Error.PolicyError",
                "the search policy has an error; reset it first",
            ));
        };
        let mut p = current.clone();
        match p.edit(edit) {
            Err(e) => Some(error(
                msg,
                &format!("org.vesper.Search1.Error.{}", e.name()),
                &e.to_string(),
            )),
            Ok(false) => Some(msg.method_return()),
            Ok(true) => self.set_policy(p, msg),
        }
    }

    /// Writes `p` to the file, then makes it the policy searches follow, then tells the
    /// writer. Turning search off replies once the index is deleted.
    fn set_policy(&mut self, p: Policy, msg: &Message) -> Option<Message> {
        if p.save(&self.opts.policy).is_err() {
            return Some(error(
                msg,
                "org.vesper.Search1.Error.Failed",
                "can't write the search policy",
            ));
        }
        self.policy = PolicyState::Good(p.clone());
        if p.enabled {
            self.update_rules();
            match &self.writer {
                Some(w) => w.send(Cmd::Policy(daemon::resolved(&p))),
                None => self.turn_on(&p),
            }
            return Some(msg.method_return());
        }
        self.rules = None;
        match self.writer.as_ref() {
            Some(w) => {
                // The reader goes first: the writer deletes the index next.
                self.reader = None;
                w.send(Cmd::Off);
                self.deleting.push(Deleting {
                    ok: msg.method_return(),
                    failed: error(msg, "org.vesper.Search1.Error.Failed", "can't delete the index"),
                });
                None
            }
            None => Some(match crate::delete_index_now(&self.setup.db) {
                Ok(()) => msg.method_return(),
                Err(_) => error(msg, "org.vesper.Search1.Error.Failed", "can't delete the index"),
            }),
        }
    }

    fn turn_on(&mut self, p: &Policy) {
        self.update_rules();
        match daemon::spawn_writer(self.setup.clone(), daemon::resolved(p)) {
            Ok(w) => self.writer = Some(w),
            Err(e) => eprintln!("vesper-search: can't start indexing: {e}"),
        }
    }

    /// The rules searches follow, from the policy and the mount table.
    fn update_rules(&mut self) {
        self.rules = match &self.policy {
            PolicyState::Good(p) if p.enabled => Some(rules_for(
                &daemon::resolved(p),
                &self.mountinfo,
                &self.setup.private,
            )),
            _ => None,
        };
    }

    fn take_notes(&mut self) -> Result<(), String> {
        while let Ok(note) = self.notes.try_recv() {
            match note {
                Note::DropReader => {
                    self.reader = None;
                    if let Some(w) = &self.writer {
                        w.send(Cmd::ReaderDropped);
                    }
                }
                Note::Ready => {}
                Note::Unwatched(ids) => self.unwatched = ids,
                Note::Deleted(result) => {
                    if let Some(w) = self.writer.take() {
                        w.join();
                    }
                    self.unwatched.clear();
                    if let Err(e) = &result {
                        eprintln!("vesper-search: can't delete the index: {e}");
                    }
                    for d in std::mem::take(&mut self.deleting) {
                        self.send(if result.is_ok() { d.ok } else { d.failed });
                    }
                    eprintln!("vesper-search: file search is off");
                }
                Note::Fatal(e) => {
                    self.reader = None;
                    if let Some(w) = self.writer.take() {
                        w.join();
                    }
                    return Err(e);
                }
            }
        }
        Ok(())
    }

    /// Opens the read connection if the writer has the index open and it isn't open
    /// already (in this epoch).
    fn ensure_reader(&mut self) {
        let epoch = self.counters.epoch.load(Ordering::Acquire);
        if epoch == 0 {
            self.reader = None;
            return;
        }
        if self.reader.as_ref().is_some_and(|(e, _)| *e == epoch) {
            return;
        }
        self.reader = Store::open_beside_writer(&self.setup.db).ok().map(|s| (epoch, s));
    }

    fn matches(&mut self, query: &str) -> Result<Vec<MatchTuple>, ()> {
        if self.rules.is_none() {
            return Ok(Vec::new());
        }
        self.ensure_reader();
        let (Some((_, store)), Some(rules)) = (&self.reader, &self.rules) else {
            return Ok(Vec::new());
        };
        let items = runner::matches(store, query, rules, &self.table, &self.opts.home).map_err(|_| {
            eprintln!("vesper-search: a search failed");
        })?;
        Ok(items
            .into_iter()
            .map(|i| {
                let mut props = PropMap::new();
                props.insert("urls".into(), Variant(Box::new(vec![i.url]) as Box<dyn RefArg>));
                props.insert("subtext".into(), Variant(Box::new(i.subtext) as Box<dyn RefArg>));
                props.insert(
                    "category".into(),
                    Variant(Box::new(i.category) as Box<dyn RefArg>),
                );
                (i.id, i.text, i.icon, i.category_relevance, i.relevance, props)
            })
            .collect())
    }

    fn run_match(&mut self, id: &str, action: &str) {
        if self.rules.is_none() {
            return;
        }
        self.ensure_reader();
        let (Some((_, store)), Some(rules)) = (&self.reader, &self.rules) else {
            return;
        };
        let path = match runner::target(store, id, rules) {
            Ok(Ok(path)) => path,
            Ok(Err(why)) => {
                eprintln!("vesper-search: not opened ({why:?})");
                return;
            }
            Err(_) => {
                eprintln!("vesper-search: not opened (index error)");
                return;
            }
        };
        match action {
            "" => self.open(&path),
            a if a == runner::OPEN_FOLDER.0 => self.show(&path),
            _ => {}
        }
    }

    /// Opens `path` with `kde-open`, in a transient service of the user's systemd
    /// manager (not a child of the daemon, which will run sandboxed).
    fn open(&mut self, path: &Path) {
        let Some(path) = path.to_str() else {
            eprintln!("vesper-search: not opened (name not UTF-8)");
            return;
        };
        let mut random = [0u8; 8];
        // SAFETY: fills a valid buffer of its length.
        unsafe { libc::getrandom(random.as_mut_ptr().cast(), random.len(), 0) };
        let unit = format!(
            "app-org.vesper.Search@{:016x}.service",
            u64::from_ne_bytes(random)
        );
        let exec: Vec<(String, Vec<String>, bool)> = vec![(
            "/usr/bin/kde-open".into(),
            vec!["kde-open".into(), "--".into(), path.into()],
            false,
        )];
        let props: Props = vec![
            (
                "Description".into(),
                Variant(Box::new("Opened from search".to_string())),
            ),
            ("ExecStart".into(), Variant(Box::new(exec))),
            ("Type".into(), Variant(Box::new("exec".to_string()))),
            // The app kde-open starts must not end when kde-open does.
            ("KillMode".into(), Variant(Box::new("process".to_string()))),
            (
                "CollectMode".into(),
                Variant(Box::new("inactive-or-failed".to_string())),
            ),
        ];
        let aux: Vec<(String, Props)> = Vec::new();
        match Message::new_method_call(
            "org.freedesktop.systemd1",
            "/org/freedesktop/systemd1",
            "org.freedesktop.systemd1.Manager",
            "StartTransientUnit",
        ) {
            Ok(m) => {
                self.send(m.append3(unit, "fail", props).append1(aux));
            }
            Err(_) => eprintln!("vesper-search: not opened"),
        }
    }

    /// Shows `path` selected in the file manager (D-Bus may start it); if that fails,
    /// opens its folder.
    fn show(&mut self, path: &Path) {
        let folder = path.parent().unwrap_or(Path::new("/")).to_path_buf();
        let Ok(m) = Message::new_method_call(
            "org.freedesktop.FileManager1",
            "/org/freedesktop/FileManager1",
            "org.freedesktop.FileManager1",
            "ShowItems",
        ) else {
            return;
        };
        if let Some(serial) = self.send(m.append2(vec![runner::file_url(path)], "")) {
            self.shows.insert(serial, folder);
        }
    }

    fn status(&mut self) -> PropMap {
        let (state, reason) = if !self.deleting.is_empty() {
            ("deleting", None)
        } else {
            match &self.policy {
                PolicyState::Bad(why) => ("error", Some(why.clone())),
                PolicyState::Good(p) if !p.enabled => (
                    "off",
                    policy::home_on_skipped_mount(&self.opts.home, &self.mountinfo)
                        .then(|| "the home folder is on a network filesystem".to_string()),
                ),
                PolicyState::Good(_) => match &self.writer {
                    Some(_) => (self.counters.state().name(), None),
                    None => ("error", Some("indexing could not start".to_string())),
                },
            }
        };
        self.ensure_reader();
        let (entries, folders) = match &self.reader {
            Some((_, s)) => (s.entry_count().unwrap_or(0), s.folder_count().unwrap_or(0)),
            None => (0, 0),
        };
        let c = &self.counters;
        let mut map = PropMap::new();
        let mut values: Vec<(&str, Box<dyn RefArg>)> = vec![
            ("state", Box::new(state.to_string())),
            ("entries", Box::new(entries)),
            ("folders", Box::new(folders)),
            ("unwatched", Box::new(c.unwatched.load(Ordering::Relaxed))),
            ("unreadable", Box::new(c.unreadable.load(Ordering::Relaxed))),
            ("walks", Box::new(c.walks.load(Ordering::Relaxed))),
            ("overflows", Box::new(c.overflows.load(Ordering::Relaxed))),
        ];
        if let Some(r) = reason {
            values.push(("reason", Box::new(r)));
        }
        for (k, v) in values {
            map.insert(k.to_string(), Variant(v));
        }
        map
    }
}

type MatchTuple = (String, String, String, i32, f64, PropMap);
/// systemd's `a(sv)` unit properties.
type Props = Vec<(String, Variant<Box<dyn RefArg>>)>;

fn policy_map(p: &Policy) -> PropMap {
    let mut map = PropMap::new();
    let paths = |list: &[PathBuf]| list.iter().map(|p| escape_path(p)).collect::<Vec<String>>();
    map.insert("enabled".into(), Variant(Box::new(p.enabled) as Box<dyn RefArg>));
    map.insert("hidden".into(), Variant(Box::new(p.hidden) as Box<dyn RefArg>));
    map.insert(
        "roots".into(),
        Variant(Box::new(paths(&p.roots)) as Box<dyn RefArg>),
    );
    map.insert(
        "excludes".into(),
        Variant(Box::new(paths(&p.excludes)) as Box<dyn RefArg>),
    );
    map
}

fn error(msg: &Message, name: &str, text: &str) -> Message {
    let name = ErrorName::new(name.to_string())
        .unwrap_or_else(|_| ErrorName::from("org.vesper.Search1.Error.Failed"));
    let text = CString::new(text).unwrap_or_default();
    msg.error(&name, &text)
}

fn invalid(msg: &Message) -> Message {
    error(msg, "org.freedesktop.DBus.Error.InvalidArgs", "invalid arguments")
}
