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
//!   from going idle.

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
/// The first wait before connecting to the compositor again, doubled each time.
const RETRY_FIRST: Duration = Duration::from_secs(5);
const RETRY_MAX: Duration = Duration::from_secs(300);

pub struct Sources {
    system: Option<Connection>,
    /// The system bus being connected on a helper thread.
    system_pending: Option<Receiver<Result<Connection, String>>>,
    /// The `Get(OnBattery)` call in flight.
    power_call: Option<u32>,
    on_ac: bool,
    wayland: Option<IdleWatch>,
    /// When to connect to the compositor again, and the wait after that.
    wayland_retry: Option<(Instant, Duration)>,
    /// The `GetActive` call to the screen locker in flight.
    lock_call: Option<u32>,
    /// The locker's unique name, from its reply or its name being taken.
    locker: Option<String>,
    locked: bool,
    /// Calls of ours on the session bus whose replies are not the bus code's.
    ours: Vec<u32>,
}

impl Sources {
    /// Starts all three. `session` is the daemon's session bus connection; `wake` wakes
    /// the bus thread once the system bus is connected.
    pub fn start(session: &Connection, wake: Arc<EventFd>) -> Sources {
        let mut s = Sources {
            system: None,
            system_pending: None,
            power_call: None,
            on_ac: false,
            wayland: None,
            wayland_retry: None,
            lock_call: None,
            locker: None,
            locked: false,
            ours: Vec::new(),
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
            if let Ok(m) = Message::new_method_call(BUS, "/org/freedesktop/DBus", BUS, "AddMatch") {
                if let Ok(serial) = session.channel().send(m.append1(rule)) {
                    s.ours.push(serial);
                }
            }
        }
        s.ask_locker(session);
        if idle::socket_path().is_some() {
            s.connect_wayland(RETRY_FIRST);
        }
        s
    }

    pub fn on_ac(&self) -> bool {
        self.on_ac
    }

    /// Away: idle for a while, or the screen locked.
    pub fn away(&self) -> bool {
        self.locked || self.wayland.as_ref().is_some_and(|w| w.idle())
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
            Some((at, _)) => at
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
                Ok(Ok(conn)) => {
                    self.system_pending = None;
                    self.system = Some(conn);
                    self.ask_power();
                }
                Ok(Err(e)) => {
                    self.system_pending = None;
                    eprintln!("vesper-search: no system bus ({e}); counting as on battery");
                }
                Err(TryRecvError::Empty) => {}
                Err(TryRecvError::Disconnected) => self.system_pending = None,
            }
        }
        if let Some((at, wait)) = self.wayland_retry {
            if Instant::now() >= at {
                self.wayland_retry = None;
                self.connect_wayland(wait);
            }
        }
        (self.on_ac, self.away()) != before
    }

    /// Connects to the compositor; on failure, tries again after `wait`.
    fn connect_wayland(&mut self, wait: Duration) {
        let Some(path) = idle::socket_path() else {
            return;
        };
        match IdleWatch::connect(&path) {
            Ok(w) => self.wayland = Some(w),
            Err(e) => self.lost_wayland(&e, wait),
        }
    }

    /// The idle notice is gone: active until it is back. A compositor without the
    /// protocol isn't asked again.
    fn lost_wayland(&mut self, e: &std::io::Error, wait: Duration) {
        self.wayland = None;
        if e.kind() == std::io::ErrorKind::Unsupported {
            eprintln!("vesper-search: the compositor has no idle notice; counting as active");
            return;
        }
        if wait == RETRY_FIRST {
            eprintln!(
                "vesper-search: no idle notice ({:?}); counting as active until it is back",
                e.kind()
            );
        }
        self.wayland_retry = Some((Instant::now() + wait, (wait * 2).min(RETRY_MAX)));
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
        match m.msg_type() {
            MessageType::MethodReturn if reply => {
                self.power_call = None;
                self.on_ac = m.read1::<Variant<bool>>().is_ok_and(|v| !v.0);
            }
            MessageType::Error if reply => {
                self.power_call = None;
                self.on_ac = false;
            }
            MessageType::Signal => match m.member().as_deref() {
                Some("PropertiesChanged") => {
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
                Some("NameOwnerChanged") => {
                    let Ok((name, _, new)) = m.read3::<&str, &str, &str>() else {
                        return;
                    };
                    if name == UPOWER {
                        // Gone, or a new one: unknown until asked; a reply from the old
                        // one no longer counts.
                        self.on_ac = false;
                        self.power_call = None;
                        if !new.is_empty() {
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
            if let Err(e) = w.flush().and_then(|()| w.read()) {
                self.lost_wayland(&e, RETRY_FIRST);
            }
        }
        self.away() != before
    }

    /// A message from the session bus that belongs here: the screen locker's signal,
    /// its reply or its name changing hands, or a reply to our own `AddMatch`.
    /// Some(changed) if it was, None if it is the bus code's.
    pub fn session_message(&mut self, session: &Connection, m: &Message) -> Option<bool> {
        let before = self.away();
        let reply = matches!(m.msg_type(), MessageType::MethodReturn | MessageType::Error);
        if reply {
            if let Some(at) = self.ours.iter().position(|s| Some(*s) == m.get_reply_serial()) {
                self.ours.remove(at);
                return Some(false);
            }
            if self.lock_call.is_none() || m.get_reply_serial() != self.lock_call {
                return None;
            }
            self.lock_call = None;
            if m.msg_type() == MessageType::MethodReturn {
                self.locker = m.sender().map(|s| s.to_string());
                self.locked = m.read1::<bool>().unwrap_or(false);
            } else {
                self.locked = false;
            }
            return Some(self.away() != before);
        }
        if m.msg_type() != MessageType::Signal {
            return None;
        }
        let (interface, member) = (m.interface(), m.member());
        match (interface.as_deref(), member.as_deref()) {
            (Some(SCREENSAVER), Some("ActiveChanged")) => {
                // Only the locker's own word counts (any client could send this).
                let sender = m.sender().map(|s| s.to_string());
                if sender.is_some() && sender == self.locker {
                    self.locked = m.read1::<bool>().unwrap_or(false);
                }
            }
            (Some(BUS), Some("NameOwnerChanged")) => {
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

/// A private connection to the system bus, watched from the poll loop, with UPower's
/// signals subscribed.
fn system_bus() -> Result<Connection, dbus::Error> {
    let mut channel = dbus::channel::Channel::get_private(dbus::channel::BusType::System)?;
    channel.set_watch_enabled(true);
    let conn = Connection::from(channel);
    conn.add_match_no_cb(&format!(
        "type='signal',sender='{UPOWER}',path='{UPOWER_PATH}',interface='{PROPERTIES}',member='PropertiesChanged'"
    ))?;
    conn.add_match_no_cb(&format!(
        "type='signal',sender='{BUS}',interface='{BUS}',member='NameOwnerChanged',arg0='{UPOWER}'"
    ))?;
    Ok(conn)
}
