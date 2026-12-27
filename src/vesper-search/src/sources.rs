//! sources.rs
//!
//! When rescans may run (Linux): on AC power and with the user away. The bus thread
//! keeps these up to date from three places, never waiting on any of them:
//!
//! - **Power:** UPower's `OnBattery` on the system bus: read at start, then its change
//!   signal. UPower missing, restarting, not answering or being asked again counts as
//!   battery. The system bus is connected on a helper thread, so a slow one can't hold
//!   up searches.
//! - **Away:** the compositor's idle notice (`idle`), after five minutes without input.
//!   Without a Wayland connection the session counts as active; a lost connection is
//!   tried again, less often each time.
//! - **Locked:** the screen locker's `ActiveChanged` on the session bus, from the
//!   locker itself (its unique name), with its state asked at start and whenever a
//!   locker appears. A locker that goes away takes its locked state with it. A locked
//!   screen counts as away even while something (music, a video) keeps the session
//!   from going idle, but only while the locker's signals are subscribed.
//!
//! Any client can send a signal straight to the daemon, past its match rules, so only
//! the bus's own word says who owns a name, and only the owner's word counts.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

use std::os::fd::RawFd;
use std::sync::Arc;
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::time::{Duration, Instant};

use dbus::Message;
use dbus::arg::{PropMap, Variant};
use dbus::blocking::Connection;
use dbus::message::MessageType;

use crate::daemon::EventFd;
use crate::idle::{self, IdleWatch};

const UPOWER: &str = "org.freedesktop.UPower";
const UPOWER_PATH: &str = "/org/freedesktop/UPower";
const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
const SCREENSAVER: &str = "org.freedesktop.ScreenSaver";
const BUS: &str = "org.freedesktop.DBus";
const BUS_PATH: &str = "/org/freedesktop/DBus";
/// The first wait before connecting to the compositor again, doubled each time.
const RETRY_FIRST: Duration = Duration::from_secs(5);
const RETRY_MAX: Duration = Duration::from_secs(300);

/// The system bus once connected, with UPower's unique name (None: not running).
type SystemBus = (Connection, Option<String>);

pub struct Sources {
    system: Option<Connection>,
    /// The system bus being connected on a helper thread.
    system_pending: Option<Receiver<Result<SystemBus, String>>>,
    /// The `Get(OnBattery)` call in flight.
    power_call: Option<u32>,
    /// UPower's unique name, from the bus.
    upower: Option<String>,
    on_ac: bool,
    wayland: Option<IdleWatch>,
    /// When to connect to the compositor again.
    wayland_retry: Option<Instant>,
    /// The wait before connecting again if this connection fails: doubled each time,
    /// back to the first once a notification is set up.
    wayland_wait: Duration,
    /// A notification was set up once: a compositor without the protocol later is
    /// one still starting (or another one), so it is tried again.
    wayland_worked: bool,
    /// The `GetActive` call to the screen locker in flight.
    lock_call: Option<u32>,
    /// The `GetNameOwner` call for the locker's name in flight.
    locker_call: Option<u32>,
    /// The locker's unique name, from the bus.
    locker: Option<String>,
    locked: bool,
    /// Our `AddMatch` calls for the locker's signals not yet answered.
    lock_matches: Vec<u32>,
    /// One of them failed: an unlock could be missed, so a locked screen isn't trusted.
    lock_unwatched: bool,
}

impl Sources {
    /// Starts all three. `session` is the daemon's session bus connection; `wake` wakes
    /// the bus thread once the system bus is connected.
    pub fn start(session: &Connection, wake: Arc<EventFd>) -> Sources {
        let mut s = Sources {
            system: None,
            system_pending: None,
            power_call: None,
            upower: None,
            on_ac: false,
            wayland: None,
            wayland_retry: None,
            wayland_wait: RETRY_FIRST,
            wayland_worked: false,
            lock_call: None,
            locker_call: None,
            locker: None,
            locked: false,
            lock_matches: Vec::new(),
            lock_unwatched: false,
        };
        let (tx, rx) = mpsc::channel();
        let spawned = std::thread::Builder::new()
            .name("system-bus".into())
            .spawn(move || {
                let _ = tx.send(system_bus().map_err(|e| e.to_string()));
                wake.wake();
            });
        match spawned {
            Ok(_) => s.system_pending = Some(rx),
            Err(e) => eprintln!("vesper-search: no system bus ({e}); counting as on battery"),
        }
        for rule in [
            format!("type='signal',interface='{SCREENSAVER}',member='ActiveChanged'"),
            format!(
                "type='signal',sender='{BUS}',interface='{BUS}',member='NameOwnerChanged',arg0='{SCREENSAVER}'"
            ),
        ] {
            let sent = Message::new_method_call(BUS, BUS_PATH, BUS, "AddMatch")
                .ok()
                .and_then(|m| session.channel().send(m.append1(rule)).ok());
            match sent {
                Some(serial) => s.lock_matches.push(serial),
                None => s.lock_unwatched = true,
            }
        }
        // Sent before `GetActive`, so its answer comes first.
        if let Ok(m) = Message::new_method_call(BUS, BUS_PATH, BUS, "GetNameOwner") {
            s.locker_call = session.channel().send(m.append1(SCREENSAVER)).ok();
        }
        s.ask_locker(session);
        if idle::socket_path().is_some() {
            s.connect_wayland();
        }
        s
    }

    pub fn on_ac(&self) -> bool {
        self.on_ac
    }

    /// Away: idle for a while, or the screen locked (when its changes are followed).
    pub fn away(&self) -> bool {
        let lock_watched = !self.lock_unwatched && self.lock_matches.is_empty();
        (self.locked && lock_watched) || self.wayland.as_ref().is_some_and(|w| w.idle())
    }

    /// The system bus's descriptor and the events to wait for (-1 without one).
    pub fn system_fd(&self) -> (RawFd, libc::c_short) {
        match &self.system {
            Some(c) => {
                let out = if c.channel().has_messages_to_send() {
                    libc::POLLOUT
                } else {
                    0
                };
                (c.channel().watch().fd, libc::POLLIN | out)
            }
            None => (-1, 0),
        }
    }

    /// The compositor's descriptor and the events to wait for (-1 without one).
    pub fn wayland_fd(&self) -> (RawFd, libc::c_short) {
        match &self.wayland {
            Some(w) => {
                let out = if w.wants_write() { libc::POLLOUT } else { 0 };
                (w.raw_fd(), libc::POLLIN | out)
            }
            None => (-1, 0),
        }
    }

    /// How long the bus thread may wait before `tick` has something to do, in ms
    /// (-1: no limit).
    pub fn timeout_ms(&self) -> i32 {
        match self.wayland_retry {
            Some(at) => at
                .saturating_duration_since(Instant::now())
                .as_millis()
                .min(i32::MAX as u128) as i32,
            None => -1,
        }
    }

    /// Picks up the system bus once connected and connects to the compositor again
    /// when due. True if power or away changed.
    pub fn tick(&mut self) -> bool {
        let before = (self.on_ac, self.away());
        if let Some(rx) = &self.system_pending {
            match rx.try_recv() {
                Ok(Ok((conn, upower))) => {
                    self.system_pending = None;
                    self.system = Some(conn);
                    self.upower = upower;
                    if self.upower.is_some() {
                        self.ask_power();
                    }
                }
                Ok(Err(e)) => {
                    self.system_pending = None;
                    eprintln!("vesper-search: no system bus ({e}); counting as on battery");
                }
                Err(TryRecvError::Empty) => {}
                Err(TryRecvError::Disconnected) => self.system_pending = None,
            }
        }
        if self.wayland_retry.is_some_and(|at| Instant::now() >= at) {
            self.wayland_retry = None;
            self.connect_wayland();
        }
        (self.on_ac, self.away()) != before
    }

    /// Connects to the compositor; on failure, tries again later.
    fn connect_wayland(&mut self) {
        let Some(path) = idle::socket_path() else {
            return;
        };
        match IdleWatch::connect(&path) {
            Ok(w) => self.wayland = Some(w),
            Err(e) => self.lost_wayland(&e),
        }
    }

    /// The idle notice is gone: active until it is back. A compositor that never had
    /// the protocol isn't asked again.
    fn lost_wayland(&mut self, e: &std::io::Error) {
        self.wayland = None;
        if e.kind() == std::io::ErrorKind::Unsupported && !self.wayland_worked {
            eprintln!("vesper-search: the compositor has no idle notice; counting as active");
            return;
        }
        let wait = self.wayland_wait;
        if wait == RETRY_FIRST {
            eprintln!(
                "vesper-search: no idle notice ({:?}); counting as active until it is back",
                e.kind()
            );
        }
        self.wayland_retry = Some(Instant::now() + wait);
        self.wayland_wait = (wait * 2).min(RETRY_MAX);
    }

    /// Reads the system bus. True if the power state changed.
    pub fn system_ready(&mut self) -> bool {
        let before = self.on_ac;
        let Some(conn) = &self.system else {
            return false;
        };
        if conn.channel().read_write(Some(Duration::ZERO)).is_err() {
            eprintln!("vesper-search: lost the system bus; counting as on battery");
            self.system = None;
            self.power_call = None;
            self.upower = None;
            self.on_ac = false;
            return before;
        }
        let mut messages = Vec::new();
        while let Some(m) = conn.channel().pop_message() {
            messages.push(m);
        }
        for m in messages {
            self.system_message(&m);
        }
        self.on_ac != before
    }

    fn system_message(&mut self, m: &Message) {
        let reply = self.power_call.is_some() && m.get_reply_serial() == self.power_call;
        let from_upower = self.upower.is_some() && sender(m).as_deref() == self.upower.as_deref();
        match m.msg_type() {
            MessageType::MethodReturn | MessageType::Error if reply => {
                self.power_call = None;
                self.on_ac = m.msg_type() == MessageType::MethodReturn
                    && from_upower
                    && m.read1::<Variant<bool>>().is_ok_and(|v| !v.0);
            }
            MessageType::Signal => match (m.interface().as_deref(), m.member().as_deref()) {
                (Some(PROPERTIES), Some("PropertiesChanged"))
                    if from_upower && m.path().as_deref() == Some(UPOWER_PATH) =>
                {
                    let Ok((iface, changed, gone)) = m.read3::<&str, PropMap, Vec<String>>() else {
                        return;
                    };
                    if iface != UPOWER {
                        return;
                    }
                    if let Some(v) = changed.get("OnBattery") {
                        // dbus reads a boolean as 0 or 1.
                        self.on_ac = v.0.as_u64() == Some(0);
                    } else if gone.iter().any(|g| g == "OnBattery") {
                        // Changed, value not sent: unknown until asked.
                        self.on_ac = false;
                        self.ask_power();
                    }
                }
                (Some(BUS), Some("NameOwnerChanged")) if sender(m).as_deref() == Some(BUS) => {
                    let Ok((name, _, new)) = m.read3::<&str, &str, &str>() else {
                        return;
                    };
                    if name == UPOWER {
                        // Gone, or a new one: unknown until asked; a reply from the old
                        // one no longer counts.
                        self.on_ac = false;
                        self.power_call = None;
                        self.upower = (!new.is_empty()).then(|| new.to_string());
                        if self.upower.is_some() {
                            self.ask_power();
                        }
                    }
                }
                _ => {}
            },
            _ => {}
        }
    }

    fn ask_power(&mut self) {
        let Some(conn) = &self.system else {
            return;
        };
        if let Ok(m) = Message::new_method_call(UPOWER, UPOWER_PATH, PROPERTIES, "Get") {
            self.power_call = conn.channel().send(m.append2(UPOWER, "OnBattery")).ok();
        }
    }

    fn ask_locker(&mut self, session: &Connection) {
        if let Ok(mut m) = Message::new_method_call(SCREENSAVER, "/ScreenSaver", SCREENSAVER, "GetActive") {
            m.set_auto_start(false);
            self.lock_call = session.channel().send(m).ok();
        }
    }

    /// Reads the compositor's socket (and writes what waits to go out). True if away
    /// changed.
    pub fn wayland_ready(&mut self) -> bool {
        let before = self.away();
        if let Some(w) = &mut self.wayland {
            match w.flush().and_then(|()| w.read()) {
                Err(e) => self.lost_wayland(&e),
                Ok(_) if w.watching() => {
                    // Set up: a later loss starts again from the first wait.
                    self.wayland_worked = true;
                    self.wayland_wait = RETRY_FIRST;
                }
                Ok(_) => {}
            }
        }
        self.away() != before
    }

    /// A message from the session bus that belongs here: the screen locker's signal,
    /// its reply or its name changing hands, or a reply to our own calls to the bus.
    /// Some(changed) if it was, None if it is the bus code's.
    pub fn session_message(&mut self, session: &Connection, m: &Message) -> Option<bool> {
        let before = self.away();
        let reply = matches!(m.msg_type(), MessageType::MethodReturn | MessageType::Error);
        let ok = m.msg_type() == MessageType::MethodReturn;
        if reply {
            let serial = m.get_reply_serial();
            if let Some(at) = self.lock_matches.iter().position(|s| Some(*s) == serial) {
                self.lock_matches.remove(at);
                if !ok && !self.lock_unwatched {
                    eprintln!(
                        "vesper-search: can't follow the screen locker; a locked screen doesn't count as away"
                    );
                    self.lock_unwatched = true;
                }
                return Some(self.away() != before);
            }
            if serial.is_some() && serial == self.locker_call {
                self.locker_call = None;
                // No owner is an error; the answer is newer than any change before it.
                if ok && sender(m).as_deref() == Some(BUS) {
                    self.locker = m.read1::<&str>().ok().map(str::to_string);
                }
                return Some(false);
            }
            if serial.is_none() || serial != self.lock_call {
                return None;
            }
            self.lock_call = None;
            // Only the locker's own answer counts.
            let from_locker = self.locker.is_some() && sender(m).as_deref() == self.locker.as_deref();
            self.locked = ok && from_locker && m.read1::<bool>().unwrap_or(false);
            return Some(self.away() != before);
        }
        if m.msg_type() != MessageType::Signal {
            return None;
        }
        let (interface, member) = (m.interface(), m.member());
        match (interface.as_deref(), member.as_deref()) {
            (Some(SCREENSAVER), Some("ActiveChanged")) => {
                if self.locker.is_some() && sender(m).as_deref() == self.locker.as_deref() {
                    self.locked = m.read1::<bool>().unwrap_or(false);
                }
            }
            (Some(BUS), Some("NameOwnerChanged")) if sender(m).as_deref() == Some(BUS) => {
                let Ok((name, _, new)) = m.read3::<&str, &str, &str>() else {
                    return None;
                };
                if name != SCREENSAVER {
                    return None;
                }
                // The old locker's state goes with it; a new one is asked.
                self.locked = false;
                self.locker = None;
                self.lock_call = None;
                if !new.is_empty() {
                    self.locker = Some(new.to_string());
                    self.ask_locker(session);
                }
            }
            _ => return None,
        }
        Some(self.away() != before)
    }
}

/// The unique name (or the bus's own) that sent `m`, as the bus stamped it.
fn sender(m: &Message) -> Option<String> {
    m.sender().map(|s| s.to_string())
}

/// A private connection to the system bus, watched from the poll loop, with UPower's
/// signals subscribed and its unique name asked (blocking: this runs on a helper
/// thread). Signals that come meanwhile wait in the connection, so none is missed.
fn system_bus() -> Result<SystemBus, dbus::Error> {
    let mut channel = dbus::channel::Channel::get_private(dbus::channel::BusType::System)?;
    channel.set_watch_enabled(true);
    let conn = Connection::from(channel);
    conn.add_match_no_cb(&format!(
        "type='signal',sender='{UPOWER}',path='{UPOWER_PATH}',interface='{PROPERTIES}',member='PropertiesChanged'"
    ))?;
    conn.add_match_no_cb(&format!(
        "type='signal',sender='{BUS}',interface='{BUS}',member='NameOwnerChanged',arg0='{UPOWER}'"
    ))?;
    let asked: Result<(String,), dbus::Error> = conn
        .with_proxy(BUS, BUS_PATH, Duration::from_secs(25))
        .method_call(BUS, "GetNameOwner", (UPOWER,));
    let upower = match asked {
        Ok((name,)) => Some(name),
        Err(e) if e.name() == Some("org.freedesktop.DBus.Error.NameHasNoOwner") => None,
        Err(e) => return Err(e),
    };
    Ok((conn, upower))
}
