//! ctl.rs
//!
//! `vesper-search ctl`: file search's controls from a terminal. With the daemon on the
//! session bus it asks the daemon (`org.vesper.Search1`), so a change applies at once;
//! without it, policy changes edit the policy file, turning search off also deletes
//! the index, and forgetting opened files (or turning remembering them off) deletes
//! them from the index.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::ffi::OsString;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::extract::Group;
use crate::policy::{Edit, Policy, escape_path};

pub const USAGE: &str = "vesper-search ctl status | policy | pause | resume | reindex | on | off |
                   add PATH | remove PATH | exclude PATH | include PATH |
                   hidden on|off | opens on|off | forget-opens | reset | content on|off|now |
                   content unread";

/// One `ctl` command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Request {
    Status,
    Policy,
    Pause,
    Resume,
    Reindex,
    Edit(Edit),
    Reset,
    /// Delete the files remembered as opened (step 2d-3).
    ForgetOpens,
    /// Read the documents that wait now, not when the user is away.
    ReadContent,
    /// List the documents that can't be found by their text, and why.
    UnreadContent,
}

impl Request {
    /// Whether it changes the policy file (or deletes the index) when run offline.
    pub fn changes_policy(&self) -> bool {
        matches!(self, Request::Edit(_) | Request::Reset)
    }
}

/// Where things are, for the file and the index.
pub struct Places {
    pub db: PathBuf,
    pub policy: PathBuf,
    pub home: PathBuf,
}

#[derive(Debug)]
pub enum Error {
    Usage(String),
    Failed(String),
    /// `content off` deleted the text, but couldn't change the setting.
    NotSaved(String),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Usage(m) | Error::Failed(m) => f.write_str(m),
            Error::NotSaved(m) => write!(
                f,
                "no text of documents is left, but the setting is as it was: {m}"
            ),
        }
    }
}

/// A path from the command line, made absolute. A root must exist and is resolved;
/// other paths keep their links (they must match what the policy holds).
fn path_arg(arg: Option<&OsString>, resolve: bool) -> Result<PathBuf, Error> {
    let arg = arg.ok_or_else(|| Error::Usage("a PATH is needed".into()))?;
    let p = Path::new(arg);
    if resolve {
        if let Ok(real) = fs::canonicalize(p) {
            return Ok(real);
        }
    }
    std::path::absolute(p).map_err(|e| Error::Failed(e.to_string()))
}

pub fn parse(args: &[OsString]) -> Result<Request, Error> {
    let word = |i: usize| args.get(i).and_then(|a| a.to_str());
    let request = match word(0) {
        Some("status") => Request::Status,
        Some("policy") => Request::Policy,
        Some("pause") => Request::Pause,
        Some("resume") => Request::Resume,
        Some("reindex") => Request::Reindex,
        Some("on") => Request::Edit(Edit::Enabled(true)),
        Some("off") => Request::Edit(Edit::Enabled(false)),
        Some("reset") => Request::Reset,
        Some("hidden") => match word(1) {
            Some("on") => Request::Edit(Edit::Hidden(true)),
            Some("off") => Request::Edit(Edit::Hidden(false)),
            _ => return Err(Error::Usage("hidden takes on or off".into())),
        },
        Some("opens") => match word(1) {
            Some("on") => Request::Edit(Edit::RememberOpens(true)),
            Some("off") => Request::Edit(Edit::RememberOpens(false)),
            _ => return Err(Error::Usage("opens takes on or off".into())),
        },
        Some("forget-opens") => Request::ForgetOpens,
        Some("content") => match word(1) {
            Some("on") => Request::Edit(Edit::Content(true)),
            Some("off") => Request::Edit(Edit::Content(false)),
            Some("now") => Request::ReadContent,
            Some("unread") => Request::UnreadContent,
            Some("limit") => {
                // Digits only: the same as in the policy file.
                let mb = word(2).filter(|w| w.bytes().all(|b| b.is_ascii_digit()));
                let mb = mb.and_then(|w| w.parse().ok());
                let mb = mb.ok_or(Error::Usage("content limit takes a number of MiB".into()))?;
                Request::Edit(Edit::ContentMaxMb(mb))
            }
            Some("snippets") => match word(2) {
                Some("on") => Request::Edit(Edit::ContentSnippets(true)),
                Some("off") => Request::Edit(Edit::ContentSnippets(false)),
                _ => return Err(Error::Usage("content snippets takes on or off".into())),
            },
            Some("types") => {
                let usage = "content types takes types of documents with commas between them, or all";
                let types: Vec<String> = match word(2) {
                    Some("all") => Group::ALL.map(|g| g.name().into()).into(),
                    Some(list) => list.split(',').map(String::from).collect(),
                    None => return Err(Error::Usage(usage.into())),
                };
                Request::Edit(Edit::ContentTypes(types))
            }
            Some("exclude") => Request::Edit(Edit::AddContentExclude(path_arg(args.get(2), false)?)),
            Some("include") => Request::Edit(Edit::RemoveContentExclude(path_arg(args.get(2), false)?)),
            _ => {
                return Err(Error::Usage(
                    "content takes on, off, now, unread, limit, types, snippets, exclude or include".into(),
                ));
            }
        },
        Some("add") => Request::Edit(Edit::AddRoot(path_arg(args.get(1), true)?)),
        Some("remove") => Request::Edit(Edit::RemoveRoot(path_arg(args.get(1), false)?)),
        Some("exclude") => Request::Edit(Edit::AddExclude(path_arg(args.get(1), false)?)),
        Some("include") => Request::Edit(Edit::RemoveExclude(path_arg(args.get(1), false)?)),
        _ => return Err(Error::Usage("unknown ctl command".into())),
    };
    let takes = match &request {
        Request::Edit(Edit::Enabled(_)) => 1,
        Request::Edit(
            Edit::ContentMaxMb(_)
            | Edit::ContentTypes(_)
            | Edit::ContentSnippets(_)
            | Edit::AddContentExclude(_)
            | Edit::RemoveContentExclude(_),
        ) => 3,
        Request::Edit(_) | Request::ReadContent | Request::UnreadContent => 2,
        _ => 1,
    };
    if args.len() != takes {
        return Err(Error::Usage("wrong number of arguments".into()));
    }
    Ok(request)
}

/// Runs `request`, printing to `out`.
pub fn run(request: Request, places: &Places, out: &mut dyn Write) -> Result<(), Error> {
    #[cfg(target_os = "linux")]
    if let Some(result) = online::run(&request, out) {
        return result;
    }
    // Forgetting changes only the index, under its writer lock, which a running daemon
    // holds: no policy lock (nor its folder) is needed.
    if request == Request::ForgetOpens {
        return forget_opens(places);
    }
    // The daemon holds this lock while it runs: if it is held, a daemon this command
    // can't reach (another session bus) has the policy, and editing the file would
    // be overwritten. Another `ctl` holds it only for a moment.
    let _lock = match crate::policy::lock(&places.policy, std::time::Duration::from_secs(2)) {
        Ok(Some(lock)) => Some(lock),
        Ok(None) => {
            // Or it has only just started.
            #[cfg(target_os = "linux")]
            if let Some(result) = online::run(&request, out) {
                return result;
            }
            return Err(Error::Failed(
                "the search daemon is running but not on this session bus".into(),
            ));
        }
        // A lock that can't be taken (a folder that can't be written, a link in the
        // lock's place): reading still works, but no change is made without it, or a
        // daemon on another bus could overwrite it.
        Err(e) if request.changes_policy() => {
            if request == Request::Edit(Edit::Content(false)) {
                // The text can go all the same: a running daemon has the index locked.
                delete_texts(places)?;
                return Err(Error::NotSaved(format!("can't lock the search policy: {e}")));
            }
            return Err(Error::Failed(format!("can't lock the search policy: {e}")));
        }
        Err(_) => None,
    };
    offline(request, places, out)
}

fn io(e: std::io::Error) -> Error {
    Error::Failed(e.to_string())
}

/// Prints a policy as `ctl policy` shows it: paths in the file's escaped form.
pub fn print_policy(p: &Policy, out: &mut dyn Write) -> std::io::Result<()> {
    writeln!(out, "enabled: {}", p.enabled)?;
    writeln!(out, "hidden: {}", p.hidden)?;
    writeln!(out, "remember_opens: {}", p.remember_opens)?;
    writeln!(out, "content: {}", p.content)?;
    writeln!(out, "content_max_mb: {}", p.content_max_mb)?;
    writeln!(out, "content_types: {}", p.content_type_names().join(","))?;
    writeln!(out, "content_snippets: {}", p.content_snippets)?;
    for r in &p.roots {
        writeln!(out, "root: {}", escape_path(r))?;
    }
    for x in &p.excludes {
        writeln!(out, "exclude: {}", escape_path(x))?;
    }
    for x in &p.content_excludes {
        writeln!(out, "content_exclude: {}", escape_path(x))?;
    }
    Ok(())
}

/// Without the daemon: the policy file, and the index for `off`.
fn offline(request: Request, places: &Places, out: &mut dyn Write) -> Result<(), Error> {
    // The default policy depends on the mounts (a network home starts off): unknown
    // mounts must not make one that searches a network home.
    #[cfg(target_os = "linux")]
    let mountinfo = fs::read("/proc/self/mountinfo")
        .map_err(|e| Error::Failed(format!("can't read the mount table: {e}")))?;
    #[cfg(not(target_os = "linux"))]
    let mountinfo = Vec::new();
    let loaded = Policy::load(&places.policy);
    let current = match &loaded {
        Ok(Some(p)) => Ok(p.clone()),
        Ok(None) => Ok(Policy::default_for(&places.home, &mountinfo)),
        Err(e) => Err(e.to_string()),
    };
    match request {
        Request::Status => {
            writeln!(out, "state: not running").map_err(io)?;
            match current {
                Ok(p) => print_policy(&p, out).map_err(io),
                Err(why) => writeln!(out, "reason: {why}").map_err(io),
            }
        }
        Request::Policy => match current {
            Ok(p) => print_policy(&p, out).map_err(io),
            Err(why) => Err(Error::Failed(why)),
        },
        Request::Pause
        | Request::Resume
        | Request::Reindex
        | Request::ReadContent
        | Request::UnreadContent => Err(Error::Failed("the daemon is not running".into())),
        Request::ForgetOpens => forget_opens(places),
        Request::Reset => {
            let p = Policy::default_for(&places.home, &mountinfo);
            let changed = current.as_ref().map_or(true, |c| *c != p);
            save(&p, places)?;
            if !p.enabled {
                delete(places)?;
            } else {
                // Always, not only when the old policy remembered: a reset whose clear
                // failed and is run again must still clear.
                forget_opens(places)?;
                // Nor is the text of documents read any more.
                delete_texts(places)?;
            }
            if p.enabled && changed {
                writeln!(out, "the daemon is not running; this applies when it starts").map_err(io)?;
            }
            Ok(())
        }
        Request::Edit(edit) => {
            if edit == Edit::Content(false) {
                // Even if the policy can't be read, or written: off means that no text is left.
                let saved = current
                    .map_err(|why| Error::Failed(format!("{why}; use ctl reset")))
                    .and_then(|mut p| match p.edit(edit) {
                        Ok(false) => Ok(()),
                        Ok(true) => save(&p, places),
                        Err(e) => Err(Error::Failed(e.to_string())),
                    });
                delete_texts(places)?;
                return saved.map_err(|e| Error::NotSaved(e.to_string()));
            }
            let mut p = current.map_err(|why| Error::Failed(format!("{why}; use ctl reset")))?;
            let off = edit == Edit::Enabled(false);
            let forget = edit == Edit::RememberOpens(false);
            let changed = p.edit(edit).map_err(|e| Error::Failed(e.to_string()))?;
            if changed {
                save(&p, places)?;
            }
            if off {
                // Off really means off, daemon or not.
                delete(places)?;
            } else if forget {
                // So does not remembering: any opens kept are deleted, changed or not.
                forget_opens(places)?;
            } else if changed {
                writeln!(out, "the daemon is not running; this applies when it starts").map_err(io)?;
            }
            Ok(())
        }
    }
}

fn save(p: &Policy, places: &Places) -> Result<(), Error> {
    p.save(&places.policy)
        .map_err(|e| Error::Failed(format!("can't write the search policy: {e}")))
}

fn forget_opens(places: &Places) -> Result<(), Error> {
    crate::forget_opens_now(&places.db)
        .map_err(|e| Error::Failed(format!("can't forget the opened files: {}", e.private())))
}

fn delete_texts(places: &Places) -> Result<(), Error> {
    crate::delete_texts_now(&places.db)
        .map_err(|e| Error::Failed(format!("can't delete the text of documents: {}", e.private())))
}

fn delete(places: &Places) -> Result<(), Error> {
    crate::delete_index_now(&places.db).map_err(|e| Error::Failed(format!("can't delete the index: {e}")))
}

#[cfg(target_os = "linux")]
mod online {
    use std::io::Write;
    use std::time::Duration;

    use dbus::Message;
    use dbus::arg::{PropMap, RefArg};
    use dbus::blocking::Connection;

    use super::{Error, Request, io};
    use crate::bus::{CONTROL, CONTROL_PATH, SERVICE};
    use crate::content::Unread;
    use crate::policy::{Edit, escape_path};

    /// Long enough for turning search off, which replies once the index is deleted.
    const TIMEOUT: Duration = Duration::from_secs(60);

    /// Asks the daemon. None when it isn't on the bus (or there is no bus): the caller
    /// works on the files instead. Calls never start the daemon.
    pub fn run(request: &Request, out: &mut dyn Write) -> Option<Result<(), Error>> {
        let conn = Connection::new_session().ok()?;
        let (member, arg): (&str, Option<Arg>) = match request {
            Request::Status => ("Status", None),
            Request::Policy => ("Policy", None),
            Request::Pause => ("Pause", None),
            Request::Resume => ("Resume", None),
            Request::Reindex => ("Reindex", None),
            Request::Reset => ("ResetPolicy", None),
            Request::ForgetOpens => ("ForgetOpens", None),
            Request::ReadContent => ("ReadContentNow", None),
            Request::UnreadContent => ("UnreadDocuments", None),
            Request::Edit(e) => match e {
                Edit::Enabled(on) => ("SetEnabled", Some(Arg::Bool(*on))),
                Edit::Hidden(on) => ("SetHidden", Some(Arg::Bool(*on))),
                Edit::RememberOpens(on) => ("SetRememberOpens", Some(Arg::Bool(*on))),
                Edit::Content(on) => ("SetContent", Some(Arg::Bool(*on))),
                Edit::ContentMaxMb(mb) => ("SetContentMaxMb", Some(Arg::Number(*mb))),
                Edit::ContentSnippets(on) => ("SetContentSnippets", Some(Arg::Bool(*on))),
                Edit::ContentTypes(types) => ("SetContentTypes", Some(Arg::List(types.clone()))),
                Edit::AddRoot(p) | Edit::AddExclude(p) | Edit::AddContentExclude(p) => {
                    let Some(s) = p.to_str() else {
                        // Without the daemon the file takes any path.
                        if !has_owner(&conn) {
                            return None;
                        }
                        return Some(Err(Error::Failed(
                            "the daemon takes only UTF-8 paths; stop it to change the file".into(),
                        )));
                    };
                    let m = match e {
                        Edit::AddRoot(_) => "AddRoot",
                        Edit::AddExclude(_) => "AddExclude",
                        _ => "AddContentExclude",
                    };
                    (m, Some(Arg::Text(s.to_string())))
                }
                Edit::RemoveRoot(p) => ("RemoveRoot", Some(Arg::Text(escape_path(p)))),
                Edit::RemoveExclude(p) => ("RemoveExclude", Some(Arg::Text(escape_path(p)))),
                Edit::RemoveContentExclude(p) => ("RemoveContentExclude", Some(Arg::Text(escape_path(p)))),
            },
        };
        let mut msg = Message::new_method_call(SERVICE, CONTROL_PATH, CONTROL, member).ok()?;
        msg.set_auto_start(false);
        let msg = match arg {
            Some(Arg::Bool(b)) => msg.append1(b),
            Some(Arg::Number(n)) => msg.append1(n),
            Some(Arg::Text(s)) => msg.append1(s),
            Some(Arg::List(l)) => msg.append1(l),
            None => msg,
        };
        let reply = match conn.channel().send_with_reply_and_block(msg, TIMEOUT) {
            Ok(r) => r,
            Err(e) => {
                return match e.name() {
                    Some(
                        "org.freedesktop.DBus.Error.ServiceUnknown"
                        | "org.freedesktop.DBus.Error.NameHasNoOwner",
                    ) => None,
                    _ => Some(Err(Error::Failed(
                        e.message().unwrap_or("the daemon refused").to_string(),
                    ))),
                };
            }
        };
        Some(match request {
            Request::Status => reply
                .read1::<PropMap>()
                .map_err(|e| Error::Failed(e.to_string()))
                .and_then(|m| print_status(&m, out).map_err(io)),
            Request::Policy => reply
                .read1::<PropMap>()
                .map_err(|e| Error::Failed(e.to_string()))
                .and_then(|m| print_policy_map(&m, out).map_err(io)),
            Request::UnreadContent => reply
                .read1::<PropMap>()
                .map_err(|e| Error::Failed(e.to_string()))
                .and_then(|m| print_unread(&m, out).map_err(io)),
            _ => Ok(()),
        })
    }

    enum Arg {
        Bool(bool),
        Number(u32),
        Text(String),
        List(Vec<String>),
    }

    /// Whether the daemon is on the bus (true if the bus can't say).
    fn has_owner(conn: &Connection) -> bool {
        let proxy = conn.with_proxy("org.freedesktop.DBus", "/org/freedesktop/DBus", TIMEOUT);
        let reply: Result<(bool,), dbus::Error> =
            proxy.method_call("org.freedesktop.DBus", "NameHasOwner", (SERVICE,));
        reply.map_or(true, |(owned,)| owned)
    }

    fn text(v: &dyn RefArg) -> String {
        v.as_str()
            .map(str::to_string)
            .or_else(|| v.as_u64().map(|n| n.to_string()))
            .or_else(|| v.as_i64().map(|n| n.to_string()))
            .unwrap_or_default()
    }

    fn print_status(m: &PropMap, out: &mut dyn Write) -> std::io::Result<()> {
        for key in [
            "state",
            "reason",
            "entries",
            "folders",
            "walks",
            "unwatched",
            "unreadable",
            "overflows",
            "content",
            "content_reason",
            "content_docs",
            "content_pending",
            "content_failed",
            "content_unread",
            "content_bytes",
            "content_max_bytes",
        ] {
            if let Some(v) = m.get(key) {
                writeln!(out, "{key}: {}", text(&*v.0))?;
            }
        }
        for key in ["on_ac", "idle"] {
            if let Some(v) = m.get(key) {
                let on = v.0.as_u64().or_else(|| v.0.as_i64().map(|n| n as u64)) == Some(1);
                writeln!(out, "{key}: {on}")?;
            }
        }
        Ok(())
    }

    fn print_unread(m: &PropMap, out: &mut dyn Write) -> std::io::Result<()> {
        let list = |key: &str| -> Vec<String> {
            let items = m.get(key).and_then(|v| v.0.as_iter());
            items.map(|items| items.map(text).collect()).unwrap_or_default()
        };
        for (path, why) in list("paths").iter().zip(list("reasons")) {
            // A newer daemon may know more reasons.
            let words = match Unread::from_name(&why) {
                Some(known) => known.words(),
                None => &why,
            };
            writeln!(out, "{words}: {path}")?;
        }
        let number = |key: &str| m.get(key).and_then(|v| v.0.as_u64()).unwrap_or(0);
        if number("more") > 0 {
            writeln!(out, "and {} more", number("more"))?;
        }
        if number("unnamed") > 0 {
            writeln!(
                out,
                "not named: {} (they aren't documents after all, have too much in them, use an encoding \
                 that isn't read, or may hold passwords or keys)",
                number("unnamed")
            )?;
        }
        Ok(())
    }

    fn print_policy_map(m: &PropMap, out: &mut dyn Write) -> std::io::Result<()> {
        let flag = |key: &str, out: &mut dyn Write| -> std::io::Result<()> {
            let Some(v) = m.get(key) else { return Ok(()) };
            let on = v.0.as_u64().or_else(|| v.0.as_i64().map(|n| n as u64)) == Some(1);
            writeln!(out, "{key}: {on}")
        };
        for key in ["enabled", "hidden", "remember_opens", "content"] {
            flag(key, out)?;
        }
        if let Some(v) = m.get("content_max_mb") {
            writeln!(out, "content_max_mb: {}", text(&*v.0))?;
        }
        if let Some(items) = m.get("content_types").and_then(|v| v.0.as_iter()) {
            let types: Vec<String> = items.map(text).collect();
            writeln!(out, "content_types: {}", types.join(","))?;
        }
        flag("content_snippets", out)?;
        for (key, label) in [
            ("roots", "root"),
            ("excludes", "exclude"),
            ("content_excludes", "content_exclude"),
        ] {
            if let Some(items) = m.get(key).and_then(|v| v.0.as_iter()) {
                for item in items {
                    writeln!(out, "{label}: {}", text(item))?;
                }
            }
        }
        Ok(())
    }
}
