//! bus.rs
//!
//! The daemon's bus thread (Linux): `org.kde.krunner1` for the launcher and KRunner,
//! `org.vesper.Search1` for Settings and `ctl`, signals, and the policy.
//!
//! Calls are dispatched by hand from one `poll` loop: the bus connection, an eventfd
//! the writer wakes, the signalfd and the mount table. Calls the daemon makes itself
//! (systemd, the file manager) are sent without waiting; their replies come back
//! through the same loop, so a slow callee never stalls a search.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::collections::{HashMap, VecDeque};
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

use crate::caller;
use crate::content;
use crate::daemon::{self, Cmd, Counters, EventFd, Note, Options, Writer, WriterSetup, poll_fd};
use crate::i18n::tr;
use crate::live::rules_for;
use crate::mime::{MIME_DIR, MimeTable};
use crate::never_read::{Choice, NeverRead};
use crate::policy::{self, Edit, Policy, escape_path, unescape_path};
use crate::query::Query;
use crate::reading::{self, Reason};
use crate::rules::Rules;
use crate::runner;
use crate::sources::Sources;
use crate::store::{self, Store};
use crate::text_search::{Asked, Gate, TextSearch};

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
    <method name="SetRememberOpens"><arg name="remember" type="b" direction="in"/></method>
    <method name="ForgetOpens"/>
    <method name="AddRoot"><arg name="path" type="s" direction="in"/></method>
    <method name="RemoveRoot"><arg name="path" type="s" direction="in"/></method>
    <method name="AddExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="RemoveExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="AddContentExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="RemoveContentExclude"><arg name="path" type="s" direction="in"/></method>
    <method name="ResetPolicy"/>
    <method name="UnwatchedFolders"><arg name="paths" type="as" direction="out"/></method>
    <method name="Pause"/>
    <method name="Resume"/>
    <method name="Reindex"/>
    <method name="SetContent"><arg name="content" type="b" direction="in"/></method>
    <method name="SetContentMaxMb"><arg name="mb" type="u" direction="in"/></method>
    <method name="SetContentTypes"><arg name="types" type="as" direction="in"/></method>
    <method name="SetContentSnippets"><arg name="shown" type="b" direction="in"/></method>
    <method name="ReadContentNow"/>
    <method name="UnreadDocuments"><arg name="documents" type="a{sv}" direction="out"/></method>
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

const ORG_XML: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <node name="vesper"/>
</node>
"#;

const VESPER_XML: &str = r#"<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
<node>
  <node name="Search"/>
</node>
"#;

/// How long a file manager has to answer `ShowItems` before its failure no longer
/// opens the folder instead.
const SHOW_WAIT: Duration = Duration::from_secs(30);

/// How long systemd has to accept a unit for its open to count.
const OPEN_WAIT: Duration = Duration::from_secs(120);

/// How long the bus has to say which process a caller is, before its call is refused.
const CALLER_WAIT: Duration = Duration::from_secs(2);

/// The same when there is still something to read: the answer may be in it. Not for ever, as
/// libdbus reads nothing more while the calls that wait hold about 63 MB.
const CALLER_LIMIT: Duration = Duration::from_secs(10);

const BUS: &str = "org.freedesktop.DBus";

/// Files that `UnreadDocuments` names at most: a list for people.
const UNREAD_MOST: usize = 500;

/// A call that waits for its turn (`Bus::queue`).
struct Queued {
    msg: Message,
    sent: Instant,
    caller: Caller,
}

/// Whether the program that made a call may make it.
enum Caller {
    /// The bus was asked for its process, by the call with this serial.
    Asked(u32),
    May,
    Sandboxed,
    /// It has left the bus.
    Gone,
    /// The bus didn't say.
    Unknown,
}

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
    rules: Option<Arc<Rules>>,
    /// The folders whose text isn't to be read or shown.
    choice: Arc<Choice>,
    /// Searches the text of documents, from the first query on for which that is on.
    texts: Option<TextSearch>,
    mountinfo: Vec<u8>,
    table: Arc<MimeTable>,
    /// The read connection, and the writer epoch it was opened in.
    reader: Option<(u64, Store)>,
    /// Why the index can't be opened for searches, though the writer has it open (no names
    /// or paths). None once it can.
    reader_error: Option<String>,
    writer: Option<Writer>,
    setup: WriterSetup,
    notes: Receiver<Note>,
    wake: Arc<EventFd>,
    counters: Arc<Counters>,
    unwatched: Vec<i64>,
    /// The writer was told to delete the index and hasn't said it did: no reader may
    /// be opened, and no writer started.
    off_sent: bool,
    /// Calls waiting for the index to be deleted.
    deleting: Vec<Deleting>,
    /// Control calls that wait until it is known who calls, and all that came after them: "off"
    /// must not be done before the "on" that was asked for first.
    queue: VecDeque<Queued>,
    /// `ShowItems` calls in flight, by serial: the match, checked again before its
    /// folder is opened instead.
    shows: HashMap<u32, (String, Instant)>,
    /// `StartTransientUnit` calls for files opened from search, by serial: the open to
    /// count once systemd accepts the unit.
    opens: HashMap<u32, PendingOpen>,
    /// `ForgetOpens` calls waiting for the writer, in the order sent (None: no reply
    /// wanted).
    forgetting: VecDeque<Option<Deleting>>,
    /// The same for calls that turn search inside documents off, until their text is deleted.
    texts_going: VecDeque<Option<Deleting>>,
    /// False while the mount table can't be read: searches then find nothing.
    mounts_ok: bool,
    last_call: Instant,
    _policy_lock: Option<fs::File>,
    /// Power and away, for when rescans may run. Started once the bus is set up.
    sources: Option<Sources>,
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
    // Held for the daemon's life, so `ctl` never edits the file behind its back; a
    // `ctl` holding it now finishes first, and its change is loaded below.
    let policy_lock = match policy::lock(&opts.policy, Duration::from_secs(5)) {
        Ok(Some(lock)) => Some(lock),
        Ok(None) => return Err("another vesper-search daemon holds the search policy".into()),
        Err(e) => {
            eprintln!("vesper-search: can't lock the search policy ({:?})", e.kind());
            None
        }
    };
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
    let mut private = daemon::private_files(&db);
    if !private.contains(&opts.db) {
        private.push(opts.db.clone());
    }
    // One table for the daemon's life: the writer stores kinds with it and the runner
    // labels results with it, so they always agree. A changed globs2 counts at the
    // next start.
    let table = Arc::new(MimeTable::load(Path::new(MIME_DIR)));
    let setup = WriterSetup {
        gate: Gate::new(&db),
        mime: Arc::clone(&table),
        private,
        db,
        counters: Arc::clone(&counters),
        notes: notes_tx,
        bus_wake: Arc::clone(&wake),
        helpers: if opts.own_helpers {
            daemon::HelpersFrom::Here
        } else {
            daemon::HelpersFrom::units()
        },
    };
    let mut bus = Bus {
        conn,
        opts,
        policy,
        rules: None,
        choice: Arc::default(),
        texts: None,
        mountinfo,
        table,
        reader: None,
        reader_error: None,
        writer: None,
        setup,
        notes,
        wake,
        counters,
        unwatched: Vec::new(),
        off_sent: false,
        deleting: Vec::new(),
        queue: VecDeque::new(),
        shows: HashMap::new(),
        opens: HashMap::new(),
        forgetting: VecDeque::new(),
        texts_going: VecDeque::new(),
        mounts_ok: true,
        last_call: Instant::now(),
        _policy_lock: policy_lock,
        sources: None,
    };
    bus.sources = Some(Sources::start(&bus.conn, Arc::clone(&bus.wake)));
    bus.apply_conditions();
    match &bus.policy {
        PolicyState::Good(p) if p.enabled => {
            let p = p.clone();
            bus.turn_on(&p);
        }
        PolicyState::Good(_) => {
            // Off really means off: no index (a delete left half done is finished).
            let deleted = crate::delete_index_now(&bus.setup.db);
            bus.say_texts_left(deleted.is_ok());
            if let Err(e) = deleted {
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
            let mut timeout = if self.writer.is_none() && !self.off_sent {
                let left = IDLE_EXIT.saturating_sub(self.last_call.elapsed());
                if left.is_zero() {
                    eprintln!("vesper-search: off and idle; exiting");
                    return Ok(());
                }
                left.as_millis().min(i32::MAX as u128) as i32
            } else {
                -1
            };
            if let Some(first) = self.queue.front() {
                let left = CALLER_WAIT.saturating_sub(first.sent.elapsed()).as_millis() as i32 + 1;
                timeout = if timeout < 0 { left } else { timeout.min(left) };
            }
            if !self.mounts_ok {
                timeout = if timeout < 0 { 1000 } else { timeout.min(1000) };
            }
            if let Some(t) = self.sources.as_ref().map(Sources::timeout_ms).filter(|t| *t >= 0) {
                timeout = if timeout < 0 { t } else { timeout.min(t) };
            }
            // Replies not yet written go out when the socket takes them, without
            // blocking this thread.
            let out = if self.conn.channel().has_messages_to_send() {
                libc::POLLOUT
            } else {
                0
            };
            let (system_fd, system_events) = self.sources.as_ref().map_or((-1, 0), Sources::system_fd);
            let (wayland_fd, wayland_events) = self.sources.as_ref().map_or((-1, 0), Sources::wayland_fd);
            // A negative descriptor is skipped by poll.
            let mut fds = [
                poll_fd(bus_fd, libc::POLLIN | out),
                poll_fd(self.wake.raw(), libc::POLLIN),
                poll_fd(signals.as_raw_fd(), libc::POLLIN),
                poll_fd(mounts.as_raw_fd(), libc::POLLPRI),
                poll_fd(system_fd, system_events),
                poll_fd(wayland_fd, wayland_events),
            ];
            // SAFETY: fds is a valid array of pollfd for its length.
            let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
            if n < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
                return Err(format!("poll: {}", std::io::Error::last_os_error()));
            }
            if fds[2].revents != 0 {
                return Ok(());
            }
            // Not by the clock alone: this thread may have been held up while the answer came.
            if n >= 0 {
                let quiet = fds[0].revents & libc::POLLIN == 0;
                self.give_up_asking(if quiet { CALLER_WAIT } else { CALLER_LIMIT });
            }
            if fds[1].revents != 0 {
                self.wake.drain();
            }
            if fds[3].revents & (libc::POLLPRI | libc::POLLERR) != 0 || !self.mounts_ok {
                self.refresh_mounts();
            }
            let mut changed = false;
            if let Some(src) = &mut self.sources {
                if fds[4].revents != 0 {
                    changed |= src.system_ready();
                }
                if fds[5].revents != 0 {
                    changed |= src.wayland_ready();
                }
                // The system bus once connected, and reconnecting to the compositor.
                changed |= src.tick();
            }
            if changed {
                self.apply_conditions();
            }
        }
    }

    /// Publishes power and away for the writer's gate, and has it look again.
    fn apply_conditions(&mut self) {
        let Some(src) = &self.sources else {
            return;
        };
        let (ac, away) = (src.on_ac(), src.away());
        let c = &self.counters;
        let before = (
            c.on_ac.swap(ac, Ordering::AcqRel),
            c.idle.swap(away, Ordering::AcqRel),
        );
        if before != (ac, away) {
            if let Some(w) = &self.writer {
                w.send(Cmd::Conditions);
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
        Ok(())
    }

    /// Reads the mount table again. If that fails, searches find nothing until it
    /// can be read: a new mount might be one that must not be searched.
    fn refresh_mounts(&mut self) {
        match fs::read("/proc/self/mountinfo") {
            Ok(text) => {
                self.mountinfo = text;
                self.mounts_ok = true;
            }
            Err(_) => {
                if self.mounts_ok {
                    eprintln!("vesper-search: can't read the mount table; searches wait");
                }
                self.mounts_ok = false;
            }
        }
        self.update_rules();
    }

    fn send(&self, msg: Message) -> Option<u32> {
        self.conn.channel().send(msg).ok()
    }

    fn handle(&mut self, mut msg: Message) {
        let conn = &self.conn;
        if let Some(changed) = self.sources.as_mut().and_then(|s| s.session_message(conn, &msg)) {
            if changed {
                self.apply_conditions();
            }
            return;
        }
        match msg.msg_type() {
            MessageType::MethodCall => {
                self.last_call = Instant::now();
                let control = is_control(&msg);
                let member = msg.member().map(|m| m.to_string()).unwrap_or_default();
                if control && widens(&member, &msg) {
                    let caller = self.ask_caller(&msg);
                    self.queue.push_back(Queued {
                        msg,
                        sent: Instant::now(),
                        caller,
                    });
                    self.answer_queued();
                } else if control && !self.queue.is_empty() {
                    self.queue.push_back(Queued {
                        msg,
                        sent: Instant::now(),
                        caller: Caller::May,
                    });
                } else {
                    self.answer(&msg);
                }
            }
            MessageType::MethodReturn | MessageType::Error if self.told_caller(&mut msg) => {
                self.answer_queued();
            }
            MessageType::MethodReturn => {
                if let Some(serial) = msg.get_reply_serial() {
                    self.shows.remove(&serial);
                    if let Some(open) = self.opens.remove(&serial) {
                        self.count_open(open);
                    }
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
                // A unit systemd refused: the file wasn't opened, so it isn't counted.
                if serial.and_then(|s| self.opens.remove(&s)).is_some() {
                    eprintln!("vesper-search: not opened ({name})");
                    return;
                }
                match serial.and_then(|s| self.shows.remove(&s)) {
                    // No file manager answered: open the folder instead, as KIO does,
                    // if the match may still be opened under the policy as it is now.
                    Some((id, sent)) if sent.elapsed() < SHOW_WAIT => {
                        if let Some(path) = self.authorized(&id) {
                            self.open(path.parent().unwrap_or(Path::new("/")));
                        }
                    }
                    Some(_) => {}
                    None => eprintln!("vesper-search: a call failed ({name})"),
                }
            }
            MessageType::Signal => {}
        }
    }

    fn answer(&mut self, msg: &Message) {
        let no_reply = msg.get_no_reply();
        if let Some(reply) = self.call(msg) {
            if !no_reply {
                self.send(reply);
            }
        }
    }

    /// Asks the bus which process sent `msg`.
    fn ask_caller(&mut self, msg: &Message) -> Caller {
        let Some(name) = msg.sender() else {
            return Caller::Unknown;
        };
        Message::new_method_call(BUS, "/org/freedesktop/DBus", BUS, "GetConnectionUnixProcessID")
            .ok()
            .and_then(|ask| self.send(ask.append1(name.to_string())))
            .map_or(Caller::Unknown, Caller::Asked)
    }

    /// Whether `msg` is the bus's reply about a caller. Any program can send a message that claims
    /// to be a reply; only the bus's own counts.
    fn told_caller(&mut self, msg: &mut Message) -> bool {
        let Some(serial) = msg.get_reply_serial() else {
            return false;
        };
        let asked = |q: &&mut Queued| matches!(q.caller, Caller::Asked(s) if s == serial);
        let Some(call) = self.queue.iter_mut().find(asked) else {
            return false;
        };
        if msg.sender().is_none_or(|s| &*s != BUS) {
            return true;
        }
        let pid = msg.as_result().and_then(|m| Ok(m.read1::<u32>()?));
        call.caller = match pid {
            Ok(pid) if caller::is_sandboxed(&self.opts.proc, pid) => Caller::Sandboxed,
            Ok(_) => Caller::May,
            Err(e) if e.name() == Some("org.freedesktop.DBus.Error.NameHasNoOwner") => Caller::Gone,
            Err(_) => Caller::Unknown,
        };
        true
    }

    /// Refuses the calls whose callers the bus has said nothing about for `wait`.
    fn give_up_asking(&mut self, wait: Duration) {
        for call in &mut self.queue {
            if matches!(call.caller, Caller::Asked(_)) && call.sent.elapsed() >= wait {
                call.caller = Caller::Unknown;
            }
        }
        self.answer_queued();
    }

    /// Does the queued calls whose turn it is, up to one whose caller isn't known yet.
    fn answer_queued(&mut self) {
        while let Some(first) = self.queue.front() {
            if matches!(first.caller, Caller::Asked(_)) {
                return;
            }
            let Some(Queued { msg, caller, .. }) = self.queue.pop_front() else {
                return;
            };
            let (name, text) = match caller {
                Caller::May => {
                    self.answer(&msg);
                    continue;
                }
                // Nobody waits for the answer, and nobody can say whether it was allowed.
                Caller::Gone => continue,
                Caller::Sandboxed => (
                    "org.freedesktop.DBus.Error.AccessDenied",
                    "a sandboxed app can't do that",
                ),
                Caller::Asked(_) | Caller::Unknown => {
                    ("org.vesper.Search1.Error.Failed", "can't tell which program asks")
                }
            };
            if !msg.get_no_reply() {
                self.send(error(&msg, name, text));
            }
        }
    }

    /// The reply to a method call, or None to reply later.
    fn call(&mut self, msg: &Message) -> Option<Message> {
        let path = msg.path().map(|p| p.to_string()).unwrap_or_default();
        let iface = msg.interface().map(|i| i.to_string()).unwrap_or_default();
        let member = msg.member().map(|m| m.to_string()).unwrap_or_default();
        if let Some(want) = in_signature(&path, &iface, &member) {
            if signature(msg) != want {
                return Some(invalid(msg));
            }
        }
        match (path.as_str(), iface.as_str(), member.as_str()) {
            (_, "org.freedesktop.DBus.Introspectable", "Introspect") => {
                let xml = match path.as_str() {
                    RUNNER_PATH => RUNNER_XML,
                    CONTROL_PATH => CONTROL_XML,
                    "/" => ROOT_XML,
                    "/org" => ORG_XML,
                    "/org/vesper" => VESPER_XML,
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
            "SetEnabled" | "SetHidden" | "SetRememberOpens" | "SetContent" | "SetContentSnippets" => {
                match msg.read1::<bool>() {
                    Ok(on) => {
                        let e = match member {
                            "SetEnabled" => Edit::Enabled(on),
                            "SetHidden" => Edit::Hidden(on),
                            "SetContent" => Edit::Content(on),
                            "SetContentSnippets" => Edit::ContentSnippets(on),
                            _ => Edit::RememberOpens(on),
                        };
                        return self.edit(e, msg);
                    }
                    Err(_) => invalid(msg),
                }
            }
            "SetContentMaxMb" => match msg.read1::<u32>() {
                Ok(mb) => return self.edit(Edit::ContentMaxMb(mb), msg),
                Err(_) => invalid(msg),
            },
            "SetContentTypes" => match msg.read1::<Vec<String>>() {
                Ok(types) => return self.edit(Edit::ContentTypes(types), msg),
                Err(_) => invalid(msg),
            },
            "ForgetOpens" => return self.forget_opens(msg),
            "AddRoot" | "AddExclude" | "AddContentExclude" => match path_arg() {
                Some(p) => {
                    let p = PathBuf::from(p);
                    let e = match member {
                        "AddRoot" => Edit::AddRoot(p),
                        "AddExclude" => Edit::AddExclude(p),
                        _ => Edit::AddContentExclude(p),
                    };
                    return self.edit(e, msg);
                }
                None => invalid(msg),
            },
            "RemoveRoot" | "RemoveExclude" | "RemoveContentExclude" => {
                match path_arg().as_deref().and_then(unescape_path) {
                    Some(p) => {
                        let e = match member {
                            "RemoveRoot" => Edit::RemoveRoot(p),
                            "RemoveExclude" => Edit::RemoveExclude(p),
                            _ => Edit::RemoveContentExclude(p),
                        };
                        return self.edit(e, msg);
                    }
                    None => invalid(msg),
                }
            }
            "ResetPolicy" => {
                let p = Policy::default_for(&self.opts.home, &self.mountinfo);
                return self.set_policy(p, msg);
            }
            "UnwatchedFolders" => {
                self.ensure_reader();
                let mut cache = HashMap::new();
                // Only what the policy allows now: the writer purges newly excluded
                // folders later.
                let paths: Vec<String> = match (&self.reader, &self.rules) {
                    (Some((_, store)), Some(rules)) => self
                        .unwatched
                        .iter()
                        .filter_map(|&id| store.path_of(id, &mut cache).ok().flatten())
                        .filter(|p| rules.allows(p))
                        .map(|p| escape_path(&p))
                        .collect(),
                    _ => Vec::new(),
                };
                msg.method_return().append1(paths)
            }
            "UnreadDocuments" => match self.unread_documents() {
                None => error(
                    msg,
                    "org.vesper.Search1.Error.NotRunning",
                    "search inside documents is off",
                ),
                Some(Ok(documents)) => msg.method_return().append1(documents),
                Some(Err(why)) => {
                    eprintln!("vesper-search: listing the documents that aren't read: {why}");
                    error(msg, "org.vesper.Search1.Error.Failed", "can't list the documents")
                }
            },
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
            "ReadContentNow" => match (&self.writer, &self.policy) {
                (Some(w), PolicyState::Good(p)) if p.enabled && p.content => {
                    w.send(Cmd::ReadContent);
                    msg.method_return()
                }
                _ => error(
                    msg,
                    "org.vesper.Search1.Error.NotRunning",
                    "search inside documents is off",
                ),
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
        let off = edit == Edit::Enabled(false);
        let no_texts = edit == Edit::Content(false);
        match p.edit(edit) {
            Err(e) => Some(error(
                msg,
                &format!("org.vesper.Search1.Error.{}", e.name()),
                &e.to_string(),
            )),
            // Off again: the index may still be there (a delete that failed or is under
            // way), and off means no index.
            Ok(false) if off => self.go_off(msg),
            Ok(false) if no_texts => self.delete_texts(msg),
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
        // Turned off (or from a policy that may have had it on): opens counted before
        // now are dropped, and the writer is told to delete the rest.
        let was_off = matches!(&self.policy, PolicyState::Good(old) if !old.remember_opens);
        let forget = !p.remember_opens && !was_off;
        if !p.remember_opens {
            self.drop_pending_opens();
        }
        // Nor may the text of documents stay, if it could be there. Turning it off waits for that,
        // and so does a reset; another change only has it tried again.
        let was_on = !matches!(&self.policy, PolicyState::Good(old) if !old.content);
        let left = self.content_reason() == Reason::NotDeleted;
        let reset = msg.member().is_some_and(|m| &*m == "ResetPolicy");
        self.policy = PolicyState::Good(p.clone());
        self.update_rules();
        if !p.enabled {
            return self.go_off(msg);
        }
        if self.off_sent {
            // The writer is deleting the index; a new one starts once it has.
        } else {
            match &self.writer {
                Some(w) => {
                    w.send(Cmd::Policy(daemon::resolved(&p)));
                    if forget {
                        w.send(Cmd::ForgetOpens);
                        self.forgetting.push_back(None);
                    }
                }
                // A new writer starting with remembering off deletes them.
                None => self.turn_on(&p),
            }
        }
        if !p.content && (was_on || (left && reset)) {
            return self.delete_texts(msg);
        }
        if let (false, true, false, Some(w)) = (p.content, left, self.off_sent, &self.writer) {
            w.send(Cmd::DeleteTexts);
            self.texts_going.push_back(None);
        }
        Some(msg.method_return())
    }

    /// Deletes the text of documents: through the writer when it runs (the reply waits for it), else
    /// here under the writer lock. While the whole index is being deleted, the reply waits for that.
    fn delete_texts(&mut self, msg: &Message) -> Option<Message> {
        let failed = || {
            error(
                msg,
                "org.vesper.Search1.Error.Failed",
                "can't delete the text of documents",
            )
        };
        let waiter = (!msg.get_no_reply()).then(|| Deleting {
            ok: msg.method_return(),
            failed: failed(),
        });
        if self.off_sent {
            self.deleting.extend(waiter);
            return None;
        }
        match &self.writer {
            Some(w) => {
                w.send(Cmd::DeleteTexts);
                self.texts_going.push_back(waiter);
                None
            }
            None => {
                let deleted = crate::delete_texts_now(&self.setup.db);
                self.say_texts_left(deleted.is_ok());
                Some(match deleted {
                    Ok(()) => msg.method_return(),
                    Err(e) => {
                        eprintln!("vesper-search: can't delete the text index: {}", e.private());
                        failed()
                    }
                })
            }
        }
    }

    /// After a delete without the writer, or its last: whether the status has to say that texts are
    /// still there.
    fn say_texts_left(&self, deleted: bool) {
        let reason = if !deleted && content::is_left(&self.setup.db) {
            Reason::NotDeleted
        } else {
            Reason::None
        };
        let c = &self.counters;
        c.content_reason.store(reason as u8, Ordering::Relaxed);
    }

    fn content_reason(&self) -> Reason {
        Reason::from_number(self.counters.content_reason.load(Ordering::Relaxed))
    }

    /// Deletes the index (through the writer, if one runs). The reply waits for it.
    fn go_off(&mut self, msg: &Message) -> Option<Message> {
        let failed = || error(msg, "org.vesper.Search1.Error.Failed", "can't delete the index");
        if !self.off_sent {
            match self.writer.as_ref() {
                Some(w) => {
                    // The reader goes first, and no other opens: the writer deletes
                    // the index next.
                    self.reader = None;
                    self.off_sent = true;
                    w.send(Cmd::Off);
                }
                None => {
                    let deleted = crate::delete_index_now(&self.setup.db).is_ok();
                    self.say_texts_left(deleted);
                    return Some(if deleted { msg.method_return() } else { failed() });
                }
            }
        }
        if !msg.get_no_reply() {
            self.deleting.push(Deleting {
                ok: msg.method_return(),
                failed: failed(),
            });
        }
        None
    }

    /// Opens counted but not yet recorded are dropped, wherever they are.
    fn drop_pending_opens(&mut self) {
        self.opens.clear();
        self.counters.opens_epoch.fetch_add(1, Ordering::AcqRel);
    }

    /// Sends an open systemd accepted to the writer, if it may still be counted.
    fn count_open(&mut self, open: PendingOpen) {
        let on = matches!(&self.policy, PolicyState::Good(p) if p.remember_opens);
        if !on
            || self.off_sent
            || open.sent.elapsed() >= OPEN_WAIT
            || open.epoch != self.counters.opens_epoch.load(Ordering::Acquire)
        {
            return;
        }
        // The policy may have changed since `Run`: count only what it allows now.
        if self.authorized(&open.id).is_none() {
            return;
        }
        if let Some(w) = &self.writer {
            w.send(Cmd::Opened {
                incarnation: open.incarnation,
                row: open.row,
                epoch: open.epoch,
            });
        }
    }

    /// Deletes every remembered open: through the writer when it runs (the reply waits
    /// for it), else here under the writer lock. While the index is being deleted, the
    /// reply waits for that instead.
    fn forget_opens(&mut self, msg: &Message) -> Option<Message> {
        self.drop_pending_opens();
        let failed = || {
            error(
                msg,
                "org.vesper.Search1.Error.Failed",
                "can't forget the opened files",
            )
        };
        let waiter = (!msg.get_no_reply()).then(|| Deleting {
            ok: msg.method_return(),
            failed: failed(),
        });
        if self.off_sent {
            self.deleting.extend(waiter);
            return None;
        }
        match &self.writer {
            Some(w) => {
                w.send(Cmd::ForgetOpens);
                self.forgetting.push_back(waiter);
                None
            }
            None => Some(match crate::forget_opens_now(&self.setup.db) {
                Ok(()) => msg.method_return(),
                Err(e) => {
                    eprintln!("vesper-search: can't forget the opened files: {}", e.private());
                    failed()
                }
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
        self.rules = None;
        if let PolicyState::Good(p) = &self.policy {
            if p.enabled && self.mounts_ok {
                let p = daemon::resolved(p);
                let rules = rules_for(&p, &self.mountinfo, &self.setup.private);
                self.rules = Some(Arc::new(rules));
                self.choice = Arc::new(p.choice());
            }
        }
    }

    /// The documents that can't be found by their text, if those are searched. The text search
    /// waits for this, so the disk is asked about each folder once, not for each file.
    fn unread_documents(&self) -> Option<Result<PropMap, String>> {
        let rules = match (&self.policy, &self.rules) {
            (PolicyState::Good(p), Some(rules)) if p.enabled && p.content => rules,
            _ => return None,
        };
        // Asked now: a folder may have been hidden since its files were looked at.
        let never = match NeverRead::system() {
            Ok(never) => never.with(&self.choice, &self.table),
            Err(e) => return Some(Err(format!("can't tell what is private: {:?}", e.kind()))),
        };
        let mut folders: HashMap<PathBuf, bool> = HashMap::new();
        let mut shown = |path: &Path| {
            let Some(folder) = path
                .parent()
                .filter(|_| rules.allows(path) && never.by_path(path).is_none())
            else {
                return false;
            };
            if let Some(&may) = folders.get(folder) {
                return may;
            }
            let may = never.folder(folder).is_none();
            folders.insert(folder.to_path_buf(), may);
            may
        };
        // None while the texts aren't open, as when they are being deleted: there is nothing.
        let found = match self
            .setup
            .gate
            .with(|s| s.unread_documents(UNREAD_MOST, &mut shown))
        {
            Some(Ok(found)) => found,
            Some(Err(why)) => return Some(Err(why)),
            None => Default::default(),
        };
        let paths: Vec<String> = found.files.iter().map(|(path, _)| escape_path(path)).collect();
        let reasons: Vec<String> = found.files.iter().map(|(_, why)| why.name().into()).collect();
        let mut documents = PropMap::new();
        documents.insert("paths".into(), Variant(Box::new(paths)));
        documents.insert("reasons".into(), Variant(Box::new(reasons)));
        documents.insert("more".into(), Variant(Box::new(found.more)));
        documents.insert("unnamed".into(), Variant(Box::new(found.unnamed)));
        Some(Ok(documents))
    }

    /// The search of documents' text for `query`, which arrived at `came`, if that is on.
    fn ask_texts(&mut self, query: &Query, came: Instant) -> Option<Asked> {
        let snippets = match &self.policy {
            PolicyState::Good(p) if p.content => p.content_snippets,
            _ => return None,
        };
        let rules = self.rules.as_ref()?;
        if self.texts.as_ref().is_none_or(TextSearch::has_ended) {
            self.texts = None;
            let table = Arc::clone(&self.table);
            let never = move |choice: &Choice| Ok(NeverRead::system()?.with(choice, &table));
            match TextSearch::start(Arc::clone(&self.setup.gate), Box::new(never)) {
                Ok(texts) => self.texts = Some(texts),
                Err(e) => eprintln!(
                    "vesper-search: can't search the text of documents: {:?}",
                    e.kind()
                ),
            }
        }
        let texts = self.texts.as_ref()?;
        Some(texts.ask(query, (runner::MATCHES, snippets), rules, &self.choice, came))
    }

    fn take_notes(&mut self) -> Result<(), String> {
        while let Ok(note) = self.notes.try_recv() {
            match note {
                Note::DropReader => {
                    self.reader = None;
                    // Rows of the index that goes: in the next they are other folders.
                    self.unwatched.clear();
                    if let Some(w) = &self.writer {
                        w.send(Cmd::ReaderDropped);
                    }
                }
                Note::Ready => {}
                Note::NeedHelpers => self.listen_for_helpers(),
                Note::Unwatched(ids) => self.unwatched = ids,
                Note::Forgot(result) => {
                    if let Err(e) = &result {
                        eprintln!("vesper-search: can't forget the opened files: {e}");
                    }
                    if let Some(Some(d)) = self.forgetting.pop_front() {
                        self.send(if result.is_ok() { d.ok } else { d.failed });
                    }
                }
                Note::TextsDeleted(result) => {
                    if let Err(e) = &result {
                        eprintln!("vesper-search: can't delete the text index: {e}");
                    }
                    if let Some(Some(d)) = self.texts_going.pop_front() {
                        self.send(if result.is_ok() { d.ok } else { d.failed });
                    }
                }
                Note::Deleted(result) => {
                    if let Some(w) = self.writer.take() {
                        w.join();
                    }
                    self.off_sent = false;
                    self.reader = None;
                    self.unwatched.clear();
                    self.counters.reset();
                    self.say_texts_left(result.is_ok());
                    if let Err(e) = &result {
                        eprintln!("vesper-search: can't delete the index: {e}");
                    }
                    // What the writer didn't reach went with the index.
                    let forgets = std::mem::take(&mut self.forgetting).into_iter().flatten();
                    let texts = std::mem::take(&mut self.texts_going).into_iter().flatten();
                    let all = std::mem::take(&mut self.deleting).into_iter().chain(forgets);
                    for d in all.chain(texts) {
                        self.send(if result.is_ok() { d.ok } else { d.failed });
                    }
                    match &self.policy {
                        // Turned on again while the index was being deleted.
                        PolicyState::Good(p) if p.enabled => {
                            let p = p.clone();
                            self.turn_on(&p);
                        }
                        _ => eprintln!("vesper-search: file search is off"),
                    }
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
    /// already (in this epoch). A failure is logged once, not at every search that tries
    /// again, until the reason changes or it opens.
    fn ensure_reader(&mut self) {
        let epoch = self.counters.epoch.load(Ordering::Acquire);
        if epoch == 0 || self.off_sent {
            self.reader = None;
            self.reader_error = None;
            return;
        }
        if self.reader.as_ref().is_some_and(|(e, _)| *e == epoch) {
            return;
        }
        match Store::open_beside_writer(&self.setup.db) {
            Ok(s) => {
                self.reader = Some((epoch, s));
                self.reader_error = None;
            }
            Err(e) => {
                self.reader = None;
                let why = e.private();
                if self.reader_error.as_ref() != Some(&why) {
                    eprintln!("vesper-search: searches can't open the index: {why}");
                    self.reader_error = Some(why);
                }
            }
        }
    }

    fn matches(&mut self, query: &str) -> Result<Vec<MatchTuple>, ()> {
        let came = Instant::now();
        let Some(query) = runner::asked(query).filter(|_| self.rules.is_some()) else {
            return Ok(Vec::new());
        };
        self.ensure_reader();
        // At the same time as the names below, which don't wait for it.
        let texts = self.ask_texts(&query, came);
        let (Some((_, store)), Some(rules)) = (&self.reader, &self.rules) else {
            return Ok(Vec::new());
        };
        let opens = matches!(&self.policy, PolicyState::Good(p) if p.remember_opens);
        let items = runner::by_name(store, &query, rules, opens)
            .and_then(|names| {
                let shown = match texts {
                    Some(texts) => texts.merge(names, runner::MATCHES),
                    None => content::merge(names, &[], runner::MATCHES),
                };
                runner::items(store, &query, shown, &self.table, &self.opts.home)
            })
            .map_err(|_| {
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
        let Some(path) = self.authorized(id) else {
            return;
        };
        match action {
            // A desktop entry that is a link would open its target, which the policy
            // may exclude: it is shown in its folder instead.
            "" if path.extension().is_some_and(|e| e == "desktop") => self.show(id, &path),
            "" => {
                let serial = self.open(&path);
                let remember = matches!(&self.policy, PolicyState::Good(p) if p.remember_opens);
                if let (Some(serial), Some((incarnation, row)), true) =
                    (serial, runner::parse_id(id), remember)
                {
                    self.opens.retain(|_, o| o.sent.elapsed() < OPEN_WAIT);
                    self.opens.insert(
                        serial,
                        PendingOpen {
                            id: id.to_string(),
                            incarnation,
                            row,
                            epoch: self.counters.opens_epoch.load(Ordering::Acquire),
                            sent: Instant::now(),
                        },
                    );
                }
            }
            a if a == runner::OPEN_FOLDER.0 => self.show(id, &path),
            _ => {}
        }
    }

    /// The path of match `id`, if the policy as it is now lets it be opened.
    fn authorized(&mut self, id: &str) -> Option<PathBuf> {
        // Search off, or the mount table unreadable: nothing is opened.
        self.rules.as_ref()?;
        self.ensure_reader();
        let (Some((_, store)), Some(rules)) = (&self.reader, &self.rules) else {
            return None;
        };
        match runner::target(store, id, rules) {
            Ok(Ok(path)) => Some(path),
            Ok(Err(why)) => {
                eprintln!("vesper-search: not opened ({why:?})");
                None
            }
            Err(_) => {
                eprintln!("vesper-search: not opened (index error)");
                None
            }
        }
    }

    /// Opens `path` with `kde-open`, in a transient service of the user's systemd
    /// manager (not a child of the daemon, which will run sandboxed). The call's serial,
    /// if it was sent.
    fn open(&mut self, path: &Path) -> Option<u32> {
        let Some(path) = path.to_str() else {
            eprintln!("vesper-search: not opened (name not UTF-8)");
            return None;
        };
        let mut random = [0u8; 8];
        // SAFETY: fills a valid buffer of its length.
        unsafe { libc::getrandom(random.as_mut_ptr().cast(), random.len(), 0) };
        let unit = format!(
            "app-org.vesper.Search@{:016x}.service",
            u64::from_ne_bytes(random)
        );
        // ExecStartEx with no-env-expand: plain ExecStart would expand `${...}` in a
        // file name before kde-open saw it.
        let exec: Vec<(String, Vec<String>, Vec<String>)> = vec![(
            "/usr/bin/kde-open".into(),
            vec!["kde-open".into(), "--".into(), path.into()],
            vec!["no-env-expand".into()],
        )];
        let props: Props = vec![
            (
                "Description".into(),
                Variant(Box::new("Opened from search".to_string())),
            ),
            ("ExecStartEx".into(), Variant(Box::new(exec))),
            ("Type".into(), Variant(Box::new("exec".to_string()))),
            // kde-open's messages can name the file: keep them out of the journal.
            ("StandardOutput".into(), Variant(Box::new("null".to_string()))),
            ("StandardError".into(), Variant(Box::new("null".to_string()))),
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
            Ok(m) => self.send(m.append3(unit, "fail", props).append1(aux)),
            Err(_) => {
                eprintln!("vesper-search: not opened");
                None
            }
        }
    }

    /// Shows `path` selected in the file manager (D-Bus may start it); if that fails,
    /// opens its folder.
    fn show(&mut self, id: &str, path: &Path) {
        self.shows.retain(|_, (_, sent)| sent.elapsed() < SHOW_WAIT);
        let Ok(m) = Message::new_method_call(
            "org.freedesktop.FileManager1",
            "/org/freedesktop/FileManager1",
            "org.freedesktop.FileManager1",
            "ShowItems",
        ) else {
            return;
        };
        if let Some(serial) = self.send(m.append2(vec![runner::file_url(path)], "")) {
            self.shows.insert(serial, (id.to_string(), Instant::now()));
        }
    }

    /// Has systemd listen for the daemon's calls for helpers that read documents. Harmless if it
    /// does already. Nobody waits for the answer: the thread that needs them tries again.
    fn listen_for_helpers(&self) {
        for unit in ["vesper-search-extract.socket", "vesper-search-extract-pdf.socket"] {
            if let Ok(m) = Message::new_method_call(
                "org.freedesktop.systemd1",
                "/org/freedesktop/systemd1",
                "org.freedesktop.systemd1.Manager",
                "StartUnit",
            ) {
                self.send(m.append2(unit, "replace"));
            }
        }
    }

    /// Search inside documents, for `Status`: what it is doing and, unless it is off, the numbers
    /// that go with it.
    fn content_status(&self) -> Vec<(&'static str, Box<dyn RefArg>)> {
        let c = &self.counters;
        let on = matches!(&self.policy, PolicyState::Good(p) if p.enabled && p.content);
        // Read first: with "current" the numbers are the last ones.
        let state = reading::State::from_number(c.content.load(Ordering::Acquire));
        let left = self.content_reason() == Reason::NotDeleted;
        let state = match state {
            _ if self.off_sent || (!on && !self.texts_going.is_empty()) => "deleting",
            _ if !on && left => "error",
            _ if !on => "off",
            // The writer hasn't begun with it, or not since it was turned on again.
            reading::State::Off => "waiting",
            _ if left => "waiting",
            state => state.name(),
        };
        let mut values: Vec<(&'static str, Box<dyn RefArg>)> = vec![("content", Box::new(state.to_string()))];
        let reason = self.content_reason();
        if let Some(text) = reason.text().filter(|_| if left { !on } else { on }) {
            values.push(("content_reason", Box::new(text.to_string())));
        }
        if !on {
            return values;
        }
        for (key, n) in [
            ("content_docs", &c.content_docs),
            ("content_pending", &c.content_pending),
            ("content_failed", &c.content_failed),
            ("content_unread", &c.content_unread),
            ("content_bytes", &c.content_bytes),
        ] {
            values.push((key, Box::new(n.load(Ordering::Relaxed))));
        }
        if let PolicyState::Good(p) = &self.policy {
            values.push(("content_max_bytes", Box::new(p.content_max_bytes())));
        }
        values
    }

    fn status(&mut self) -> PropMap {
        // Read before the reader is opened: with "current" the index is there to be opened.
        let writer_state = self.counters.state();
        self.ensure_reader();
        let (state, reason) = if self.off_sent {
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
                    // Whatever the writer does, searches find nothing.
                    Some(_) if self.reader_error.is_some() => (
                        "error",
                        self.reader_error
                            .as_ref()
                            .map(|why| format!("searches can't open the index: {why}")),
                    ),
                    Some(_) => (writer_state.name(), None),
                    None => ("error", Some("indexing could not start".to_string())),
                },
            }
        };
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
            // Why walks wait: rescans run on AC power with the user away.
            ("on_ac", Box::new(c.on_ac.load(Ordering::Relaxed))),
            ("idle", Box::new(c.idle.load(Ordering::Relaxed))),
        ];
        if let Some(r) = reason {
            values.push(("reason", Box::new(r)));
        }
        values.extend(self.content_status());
        for (k, v) in values {
            map.insert(k.to_string(), Variant(v));
        }
        map
    }
}

type MatchTuple = (String, String, String, i32, f64, PropMap);

/// A file opened from search, waiting for systemd to accept its unit.
struct PendingOpen {
    /// The match id, checked again against the policy when systemd accepts.
    id: String,
    incarnation: i64,
    row: i64,
    /// `Counters::opens_epoch` when it was opened.
    epoch: u64,
    sent: Instant,
}
/// systemd's `a(sv)` unit properties.
type Props = Vec<(String, Variant<Box<dyn RefArg>>)>;

fn policy_map(p: &Policy) -> PropMap {
    let mut map = PropMap::new();
    let paths = |list: &[PathBuf]| list.iter().map(|p| escape_path(p)).collect::<Vec<String>>();
    map.insert("enabled".into(), Variant(Box::new(p.enabled) as Box<dyn RefArg>));
    map.insert("hidden".into(), Variant(Box::new(p.hidden) as Box<dyn RefArg>));
    map.insert(
        "remember_opens".into(),
        Variant(Box::new(p.remember_opens) as Box<dyn RefArg>),
    );
    map.insert("content".into(), Variant(Box::new(p.content) as Box<dyn RefArg>));
    map.insert(
        "content_max_mb".into(),
        Variant(Box::new(p.content_max_mb) as Box<dyn RefArg>),
    );
    let types = p.content_type_names().into_iter().map(String::from);
    map.insert(
        "content_types".into(),
        Variant(Box::new(types.collect::<Vec<String>>()) as Box<dyn RefArg>),
    );
    map.insert(
        "content_snippets".into(),
        Variant(Box::new(p.content_snippets) as Box<dyn RefArg>),
    );
    map.insert(
        "roots".into(),
        Variant(Box::new(paths(&p.roots)) as Box<dyn RefArg>),
    );
    map.insert(
        "excludes".into(),
        Variant(Box::new(paths(&p.excludes)) as Box<dyn RefArg>),
    );
    map.insert(
        "content_excludes".into(),
        Variant(Box::new(paths(&p.content_excludes)) as Box<dyn RefArg>),
    );
    map
}

fn error(msg: &Message, name: &str, text: &str) -> Message {
    let name = ErrorName::new(name.to_string())
        .unwrap_or_else(|_| ErrorName::from("org.vesper.Search1.Error.Failed"));
    let text = CString::new(text).unwrap_or_default();
    msg.error(&name, &text)
}

/// Whether `msg` is a call to the control interface.
fn is_control(msg: &Message) -> bool {
    msg.path().is_some_and(|p| &*p == CONTROL_PATH)
        && msg.interface().is_none_or(|i| i.is_empty() || &*i == CONTROL)
}

/// Whether a control call lets search cover, show or remember more, or gives out the lists of
/// folders or of documents: not for sandboxed apps. The names of files they get from `Match` as before.
fn widens(member: &str, msg: &Message) -> bool {
    match member {
        "AddRoot" | "RemoveExclude" | "ResetPolicy" | "Policy" | "UnwatchedFolders" | "UnreadDocuments" => {
            true
        }
        // More of the texts are kept, or many are lost.
        "SetContentMaxMb" | "SetContentTypes" | "RemoveContentExclude" => true,
        "SetEnabled" | "SetHidden" | "SetRememberOpens" | "SetContent" | "SetContentSnippets" => {
            msg.read1::<bool>().unwrap_or(true)
        }
        _ => false,
    }
}

/// The arguments each method takes, checked whole before anything is done.
fn in_signature(path: &str, iface: &str, member: &str) -> Option<&'static str> {
    match (path, iface, member) {
        (_, "org.freedesktop.DBus.Introspectable", "Introspect") => Some(""),
        (_, "org.freedesktop.DBus.Peer", "Ping") => Some(""),
        (RUNNER_PATH, RUNNER | "", m) => match m {
            "Match" | "SetActivationToken" => Some("s"),
            "Run" => Some("ss"),
            "Actions" | "Config" | "Teardown" => Some(""),
            _ => None,
        },
        (CONTROL_PATH, CONTROL | "", m) => match m {
            "SetEnabled" | "SetHidden" | "SetRememberOpens" | "SetContent" | "SetContentSnippets" => {
                Some("b")
            }
            "SetContentMaxMb" => Some("u"),
            "SetContentTypes" => Some("as"),
            "AddRoot"
            | "AddExclude"
            | "RemoveRoot"
            | "RemoveExclude"
            | "AddContentExclude"
            | "RemoveContentExclude" => Some("s"),
            "Status" | "Policy" | "ResetPolicy" | "UnwatchedFolders" | "Pause" | "Resume" | "Reindex"
            | "ForgetOpens" | "ReadContentNow" | "UnreadDocuments" => Some(""),
            _ => None,
        },
        _ => None,
    }
}

/// A message's argument types, e.g. `ss`.
fn signature(msg: &Message) -> String {
    let mut it = msg.iter_init();
    let mut sig = String::new();
    while it.arg_type() != dbus::arg::ArgType::Invalid {
        sig.push_str(&it.signature());
        if !it.next() {
            break;
        }
    }
    sig
}

fn invalid(msg: &Message) -> Message {
    error(msg, "org.freedesktop.DBus.Error.InvalidArgs", "invalid arguments")
}
