//! When rescans may run (Linux): on AC power and with the user away. The bus thread
//! keeps these up to date from three places, without blocking:
//!
//! - **Power:** UPower's `OnBattery` on the system bus: read at start, then its change
//!   signal. UPower missing, restarting or not answering counts as battery.
//! - **Away:** the compositor's idle notice (`idle`), after five minutes without input.
//!   Without a Wayland connection the session counts as active.
//! - **Locked:** the screen locker's `ActiveChanged` on the session bus (with its state
//!   at start). A locked screen counts as away even while something (music, a video)
//!   keeps the session from going idle.

use std::os::fd::RawFd;
use std::time::Duration;

use dbus::Message;
use dbus::arg::{PropMap, Variant};
use dbus::blocking::Connection;
use dbus::message::MessageType;

use crate::idle::{self, IdleWatch};

const UPOWER: &str = "org.freedesktop.UPower";
const UPOWER_PATH: &str = "/org/freedesktop/UPower";
const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
const SCREENSAVER: &str = "org.freedesktop.ScreenSaver";

pub struct Sources {
    system: Option<Connection>,
    /// The `Get(OnBattery)` call in flight.
    power_call: Option<u32>,
    on_ac: bool,
    wayland: Option<IdleWatch>,
    /// The `GetActive` call to the screen locker in flight.
    lock_call: Option<u32>,
    locked: bool,
}

impl Sources {
    /// Starts all three. `session` is the daemon's session bus connection.
    pub fn start(session: &Connection) -> Sources {
        let mut s = Sources {
            system: None,
            power_call: None,
            on_ac: false,
            wayland: None,
            lock_call: None,
            locked: false,
        };
        match system_bus() {
            Ok(conn) => {
                s.system = Some(conn);
                s.ask_power();
            }
            Err(e) => eprintln!("vesper-search: no system bus ({e}); counting as on battery"),
        }
        let lock_signal = format!("type='signal',interface='{SCREENSAVER}',member='ActiveChanged'");
        if session.add_match_no_cb(&lock_signal).is_ok() {
            if let Ok(mut m) = Message::new_method_call(SCREENSAVER, "/ScreenSaver", SCREENSAVER, "GetActive")
            {
                m.set_auto_start(false);
                s.lock_call = dbus::channel::Sender::send(session.channel(), m).ok();
            }
        }
        if let Some(path) = idle::socket_path() {
            match IdleWatch::connect(&path) {
                Ok(w) => s.wayland = Some(w),
                Err(e) => eprintln!(
                    "vesper-search: no idle notice ({:?}); counting as active",
                    e.kind()
                ),
            }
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

    pub fn wayland_fd(&self) -> RawFd {
        self.wayland.as_ref().map_or(-1, IdleWatch::raw_fd)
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
        match m.msg_type() {
            MessageType::MethodReturn if m.get_reply_serial() == self.power_call => {
                self.power_call = None;
                self.on_ac = m.read1::<Variant<bool>>().is_ok_and(|v| !v.0);
            }
            MessageType::Error if m.get_reply_serial() == self.power_call => {
                self.power_call = None;
                self.on_ac = false;
            }
            MessageType::Signal => {
                let member = m.member().map(|x| x.to_string()).unwrap_or_default();
                if member == "PropertiesChanged" {
                    if let Ok((iface, changed, gone)) = m.read3::<&str, PropMap, Vec<String>>() {
                        if iface != UPOWER {
                            return;
                        }
                        if let Some(v) = changed.get("OnBattery") {
                            self.on_ac = v.0.as_u64() == Some(0);
                        } else if gone.iter().any(|g| g == "OnBattery") {
                            self.ask_power();
                        }
                    }
                } else if member == "NameOwnerChanged" {
                    if let Ok((name, _, new)) = m.read3::<&str, &str, &str>() {
                        if name == UPOWER {
                            // Gone: unknown, so battery. Back: ask again.
                            self.on_ac = false;
                            if !new.is_empty() {
                                self.ask_power();
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }

    fn ask_power(&mut self) {
        let Some(conn) = &self.system else {
            return;
        };
        if let Ok(m) = Message::new_method_call(UPOWER, UPOWER_PATH, PROPERTIES, "Get") {
            let m = m.append2(UPOWER, "OnBattery");
            self.power_call = dbus::channel::Sender::send(conn.channel(), m).ok();
        }
    }

    /// Reads the compositor's socket. True if away changed.
    pub fn wayland_ready(&mut self) -> bool {
        let before = self.away();
        if let Some(w) = &mut self.wayland {
            if let Err(e) = w.read() {
                eprintln!(
                    "vesper-search: the idle notice stopped ({:?}); counting as active",
                    e.kind()
                );
                self.wayland = None;
            }
        }
        self.away() != before
    }

    /// A message from the session bus that belongs here (the screen locker's signal or
    /// reply). Some(changed) if it was, None if it is someone else's.
    pub fn session_message(&mut self, m: &Message) -> Option<bool> {
        let before = self.away();
        match m.msg_type() {
            MessageType::MethodReturn | MessageType::Error
                if self.lock_call.is_some() && m.get_reply_serial() == self.lock_call =>
            {
                self.lock_call = None;
                self.locked = m.msg_type() == MessageType::MethodReturn && m.read1::<bool>().unwrap_or(false);
            }
            MessageType::Signal
                if m.interface().is_some_and(|i| &*i == SCREENSAVER)
                    && m.member().is_some_and(|x| &*x == "ActiveChanged") =>
            {
                self.locked = m.read1::<bool>().unwrap_or(false);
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
        "type='signal',sender='org.freedesktop.DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='{UPOWER}'"
    ))?;
    Ok(conn)
}
