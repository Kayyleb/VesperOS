//! policy.rs
//!
//! The search policy: on or off, the folders indexed, the folders excluded, hidden
//! files, whether files opened from search are remembered for ranking, and whether the text of
//! documents is read. It lives in `$XDG_CONFIG_HOME/vesper/search.conf`, outside the index, so
//! a rebuild or a crash can't lose it, and the daemon reads it before it touches the index or
//! the disk.
//!
//! The file is plain text, one `key=value` per line, written by Vesper Settings (through
//! the daemon) and by `vesper-search ctl`:
//!
//! ```text
//! enabled=true
//! hidden=false
//! remember_opens=false
//! content=false
//! content_max_mb=1024
//! content_snippets=true
//! content_types=text
//! root=/home/u
//! exclude=/home/u/Private
//! content_exclude=/home/u/Diary
//! ```
//!
//! A path may hold any byte but NUL, so values are escaped: `\\` for a backslash, and
//! `\xHH` for a byte that is a control character or not part of valid UTF-8 (a newline
//! is `\x0a`). Blank lines and lines starting with `#` are ignored, and so are unknown
//! keys and names in `content_types` (a newer Vesper may add some). Without `content_types` all
//! types of documents are read. Anything else that doesn't parse is an error:
//! the daemon then indexes nothing rather than guess.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

use crate::extract::Group;
use crate::never_read::Choice;
use crate::rules::{parse_mountinfo, skips_mount_type};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Policy {
    pub enabled: bool,
    pub roots: Vec<PathBuf>,
    pub excludes: Vec<PathBuf>,
    pub hidden: bool,
    /// Files opened from search rank higher in later searches (step 2d-3). A record of
    /// what was opened and when, so off unless the user turns it on.
    pub remember_opens: bool,
    /// The text of documents is read and kept in an index of its own
    /// (`docs/plans/content-search.md`). Off unless the user turns it on.
    pub content: bool,
    /// How large that index may get, in MiB. Then the oldest documents make room.
    pub content_max_mb: u32,
    /// The types of documents that are read. None means all, also those that a later version can
    /// read.
    pub content_types: Option<Vec<Group>>,
    /// Results show the text around a match in a document. Off, only its name.
    pub content_snippets: bool,
    /// Folders whose files are found by name, but whose text isn't read.
    pub content_excludes: Vec<PathBuf>,
}

pub const CONTENT_MAX_MB: u32 = 1024;
/// What the user can choose. Less than that holds little more than FTS5's own work.
pub const CONTENT_MB: std::ops::RangeInclusive<u32> = 64..=65_536;

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    /// The file doesn't parse; the 1-based line number. The line itself isn't given:
    /// it may hold a path, and errors can end up in logs.
    Syntax(usize),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::Io(e) => write!(f, "can't read the search policy: {e}"),
            Error::Syntax(n) => write!(f, "the search policy has an error on line {n}"),
        }
    }
}

impl std::error::Error for Error {}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

/// `$XDG_CONFIG_HOME/vesper/search.conf`, else `~/.config/vesper/search.conf`.
pub fn default_path() -> Option<PathBuf> {
    let config = match std::env::var_os("XDG_CONFIG_HOME") {
        Some(c) if Path::new(&c).is_absolute() => PathBuf::from(c),
        _ => match std::env::var_os("HOME") {
            Some(h) if Path::new(&h).is_absolute() => Path::new(&h).join(".config"),
            _ => return None,
        },
    };
    Some(config.join("vesper/search.conf"))
}

impl Policy {
    /// The policy when there is no file yet: the home folder, hidden files skipped, and
    /// search on, unless home itself is on a network or encrypted mount (`mountinfo`
    /// is the text of `/proc/self/mountinfo`), where it starts off and the settings page
    /// says why.
    pub fn default_for(home: &Path, mountinfo: &[u8]) -> Policy {
        Policy {
            enabled: !home_on_skipped_mount(home, mountinfo),
            roots: vec![home.to_path_buf()],
            excludes: Vec::new(),
            hidden: false,
            remember_opens: false,
            content: false,
            content_max_mb: CONTENT_MAX_MB,
            content_types: None,
            content_snippets: true,
            content_excludes: Vec::new(),
        }
    }

    pub fn parse(text: &[u8]) -> Result<Policy, Error> {
        let mut p = Policy {
            enabled: true,
            roots: Vec::new(),
            excludes: Vec::new(),
            hidden: false,
            remember_opens: false,
            content: false,
            content_max_mb: CONTENT_MAX_MB,
            content_types: None,
            content_snippets: true,
            content_excludes: Vec::new(),
        };
        for (i, line) in text.split(|&b| b == b'\n').enumerate() {
            let line = line.strip_suffix(b"\r").unwrap_or(line);
            // No NUL anywhere: a path can't hold one, and nothing else should.
            if line.contains(&0) {
                return Err(Error::Syntax(i + 1));
            }
            if line.is_empty() || line[0] == b'#' {
                continue;
            }
            let bad = || Error::Syntax(i + 1);
            let eq = line.iter().position(|&b| b == b'=').ok_or_else(bad)?;
            let (key, value) = (&line[..eq], &line[eq + 1..]);
            match key {
                b"enabled" => p.enabled = boolean(value).ok_or_else(bad)?,
                b"hidden" => p.hidden = boolean(value).ok_or_else(bad)?,
                b"remember_opens" => p.remember_opens = boolean(value).ok_or_else(bad)?,
                b"content" => p.content = boolean(value).ok_or_else(bad)?,
                b"content_snippets" => p.content_snippets = boolean(value).ok_or_else(bad)?,
                b"content_max_mb" => {
                    p.content_max_mb = std::str::from_utf8(value)
                        .ok()
                        .filter(|v| v.bytes().all(|b| b.is_ascii_digit()))
                        .and_then(|v| v.parse().ok())
                        .filter(|mb| CONTENT_MB.contains(mb))
                        .ok_or_else(bad)?;
                }
                // A name that isn't known doesn't stop file search: that type can't be read anyway.
                b"content_types" => {
                    p.content_types = Some(groups(|g| {
                        value
                            .split(|&b| b == b',')
                            .any(|name| name == g.name().as_bytes())
                    }));
                }
                b"root" | b"exclude" | b"content_exclude" => {
                    let path = PathBuf::from(OsString::from_vec(unescape(value).ok_or_else(bad)?));
                    // Only absolute paths: a relative one would depend on the daemon's
                    // working folder.
                    if !path.is_absolute() {
                        return Err(bad());
                    }
                    let list = match key {
                        b"root" => &mut p.roots,
                        b"exclude" => &mut p.excludes,
                        _ => &mut p.content_excludes,
                    };
                    if !list.contains(&path) {
                        list.push(path);
                    }
                }
                _ => {}
            }
        }
        Ok(p)
    }

    pub fn content_max_bytes(&self) -> u64 {
        u64::from(self.content_max_mb) << 20
    }

    /// What the user chose to have read, of what may be.
    pub fn choice(&self) -> Choice {
        Choice {
            types: self.content_types.clone(),
            excludes: self.content_excludes.clone(),
        }
    }

    /// The names of the types that are read.
    pub fn content_type_names(&self) -> Vec<&'static str> {
        let types = self.content_types.as_deref().unwrap_or(&Group::ALL);
        types.iter().map(|g| g.name()).collect()
    }

    pub fn to_text(&self) -> Vec<u8> {
        let mut out = b"# Vesper file search. Changed by Vesper Settings (File Search) and\n\
                        # `vesper-search ctl`; edits by hand are read on the next start.\n"
            .to_vec();
        out.extend_from_slice(
            format!(
                "enabled={}\nhidden={}\nremember_opens={}\ncontent={}\ncontent_max_mb={}\n\
                 content_snippets={}\n",
                self.enabled,
                self.hidden,
                self.remember_opens,
                self.content,
                self.content_max_mb,
                self.content_snippets
            )
            .as_bytes(),
        );
        if self.content_types.is_some() {
            out.extend_from_slice(
                format!("content_types={}\n", self.content_type_names().join(",")).as_bytes(),
            );
        }
        for (key, list) in [
            ("root", &self.roots),
            ("exclude", &self.excludes),
            ("content_exclude", &self.content_excludes),
        ] {
            for path in list {
                out.extend_from_slice(key.as_bytes());
                out.push(b'=');
                out.extend_from_slice(&escape(path.as_os_str().as_bytes()));
                out.push(b'\n');
            }
        }
        out
    }

    /// Reads the policy at `path`; `Ok(None)` if there is no file.
    pub fn load(path: &Path) -> Result<Option<Policy>, Error> {
        match fs::read(path) {
            Ok(text) => Policy::parse(&text).map(Some),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.into()),
        }
    }

    /// Writes the policy to `path` atomically: a new file in the same folder, flushed
    /// to disk, then renamed over the old one, so a crash leaves the old policy or the
    /// new one, never half of one. Creates the folder (mode 0700) if needed.
    pub fn save(&self, path: &Path) -> io::Result<()> {
        let dir = make_folder(path)?;
        let name = path
            .file_name()
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "no file name"))?;
        self.save_in(dir, name, path)
    }

    fn save_in(&self, dir: &Path, name: &std::ffi::OsStr, path: &Path) -> io::Result<()> {
        // A new file under a name not in use (never one already there, which could be
        // a link to somewhere else).
        let (tmp, mut f) = (0..16)
            .find_map(|attempt| {
                let mut tmp_name = OsString::from(".");
                tmp_name.push(name);
                tmp_name.push(format!(".new-{}-{}-{attempt}", std::process::id(), nanos()));
                let tmp = dir.join(tmp_name);
                match OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&tmp)
                {
                    Ok(f) => Some(Ok((tmp, f))),
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => None,
                    Err(e) => Some(Err(e)),
                }
            })
            .unwrap_or_else(|| Err(io::Error::from(io::ErrorKind::AlreadyExists)))?;
        let written = (|| {
            f.write_all(&self.to_text())?;
            f.sync_all()?;
            fs::rename(&tmp, path)?;
            // The rename itself is durable once the folder is flushed.
            File::open(dir)?.sync_all()
        })();
        if written.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        written
    }
}

fn nanos() -> u32 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos())
}

/// One change to the policy, from Settings (over D-Bus) or `ctl`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Edit {
    Enabled(bool),
    Hidden(bool),
    RememberOpens(bool),
    Content(bool),
    ContentMaxMb(u32),
    ContentSnippets(bool),
    /// The types to read, by their names ([`Group::name`]).
    ContentTypes(Vec<String>),
    AddRoot(PathBuf),
    RemoveRoot(PathBuf),
    AddExclude(PathBuf),
    RemoveExclude(PathBuf),
    AddContentExclude(PathBuf),
    RemoveContentExclude(PathBuf),
}

/// Why an edit was refused. No path in the text: it can end up in logs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EditError {
    /// Not absolute, or with a `..` in it.
    NotAbsolute,
    /// `/`, or a system folder (`/proc`, `/sys`, `/dev`, `/run`).
    SystemFolder,
    /// A root that isn't an existing folder.
    NotAFolder,
    /// A size that isn't one of [`CONTENT_MB`].
    OutOfRange,
    /// Not a type of documents that can be read, or none at all.
    UnknownType,
}

impl EditError {
    /// The D-Bus error name (`org.vesper.Search1.Error.<this>`).
    pub fn name(self) -> &'static str {
        match self {
            EditError::NotAbsolute => "NotAbsolute",
            EditError::SystemFolder => "SystemFolder",
            EditError::NotAFolder => "NotAFolder",
            EditError::OutOfRange => "OutOfRange",
            EditError::UnknownType => "UnknownType",
        }
    }
}

impl std::fmt::Display for EditError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            EditError::NotAbsolute => "the path must be absolute, without ..",
            EditError::SystemFolder => "that is a system folder and can't be indexed",
            EditError::NotAFolder => "that is not a folder",
            EditError::OutOfRange => "the size must be 64 to 65536 MiB",
            EditError::UnknownType => {
                "the types are text, office, ebook, html and pdf, and one is needed at least"
            }
        })
    }
}

impl Policy {
    /// Applies `edit`. Ok(false) if it changes nothing (adding what is there, removing
    /// what isn't).
    pub fn edit(&mut self, edit: Edit) -> Result<bool, EditError> {
        fn checked(p: &Path) -> Result<(), EditError> {
            if !p.is_absolute() || p.components().any(|c| c == std::path::Component::ParentDir) {
                return Err(EditError::NotAbsolute);
            }
            Ok(())
        }
        fn add(list: &mut Vec<PathBuf>, p: PathBuf) -> bool {
            if list.contains(&p) {
                return false;
            }
            list.push(p);
            true
        }
        fn remove(list: &mut Vec<PathBuf>, p: &Path) -> bool {
            let before = list.len();
            list.retain(|x| x != p);
            list.len() != before
        }
        Ok(match edit {
            Edit::Enabled(on) => std::mem::replace(&mut self.enabled, on) != on,
            Edit::Hidden(on) => std::mem::replace(&mut self.hidden, on) != on,
            Edit::RememberOpens(on) => std::mem::replace(&mut self.remember_opens, on) != on,
            Edit::Content(on) => std::mem::replace(&mut self.content, on) != on,
            Edit::ContentSnippets(on) => std::mem::replace(&mut self.content_snippets, on) != on,
            Edit::ContentMaxMb(mb) => {
                if !CONTENT_MB.contains(&mb) {
                    return Err(EditError::OutOfRange);
                }
                std::mem::replace(&mut self.content_max_mb, mb) != mb
            }
            Edit::ContentTypes(names) => {
                let known = |name: &String| Group::ALL.iter().any(|g| g.name() == name);
                if names.is_empty() || !names.iter().all(known) {
                    return Err(EditError::UnknownType);
                }
                let types = groups(|g| names.iter().any(|name| name == g.name()));
                // All of them is what it is without a choice, so types to come are read too.
                let types = (types != Group::ALL).then_some(types);
                std::mem::replace(&mut self.content_types, types.clone()) != types
            }
            Edit::AddRoot(p) => {
                checked(&p)?;
                let system = ["/proc", "/sys", "/dev", "/run"];
                let is_system = |p: &Path| p.parent().is_none() || system.iter().any(|s| p.starts_with(s));
                // Indexing follows links to the real folder, so that is checked too.
                if is_system(&p) || fs::canonicalize(&p).is_ok_and(|real| is_system(&real)) {
                    return Err(EditError::SystemFolder);
                }
                if !fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
                    return Err(EditError::NotAFolder);
                }
                add(&mut self.roots, p)
            }
            Edit::AddExclude(p) => {
                checked(&p)?;
                add(&mut self.excludes, p)
            }
            Edit::AddContentExclude(p) => {
                checked(&p)?;
                add(&mut self.content_excludes, p)
            }
            Edit::RemoveContentExclude(p) => remove(&mut self.content_excludes, &p),
            Edit::RemoveRoot(p) => remove(&mut self.roots, &p),
            Edit::RemoveExclude(p) => remove(&mut self.excludes, &p),
        })
    }
}

/// The types that `wanted` says yes to, in their usual order.
fn groups(wanted: impl Fn(Group) -> bool) -> Vec<Group> {
    Group::ALL.into_iter().filter(|&g| wanted(g)).collect()
}

/// `paths`, and where those that are links or below one lead: either may be what is looked at.
pub fn with_real(paths: &[PathBuf]) -> Vec<PathBuf> {
    let mut all = Vec::new();
    for path in paths {
        for p in [Some(path.clone()), fs::canonicalize(path).ok()]
            .into_iter()
            .flatten()
        {
            if !all.contains(&p) {
                all.push(p);
            }
        }
    }
    all
}

/// The policy file's folder, made (private) if it isn't there.
fn make_folder(path: &Path) -> io::Result<&Path> {
    let dir = path
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "no folder"))?;
    if !dir.exists() {
        fs::create_dir_all(dir)?;
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(dir)
}

/// Takes the lock on the policy file at `path` (an exclusive `flock` on `path.lock`).
/// The daemon holds it while it runs and `ctl` while it edits the file without the
/// daemon, so neither works from a copy the other is changing. Tries for `wait`; None
/// if it is still held then.
pub fn lock(path: &Path, wait: std::time::Duration) -> io::Result<Option<File>> {
    use std::os::fd::AsRawFd;
    make_folder(path)?;
    let mut name = path.as_os_str().to_os_string();
    name.push(".lock");
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(PathBuf::from(name))?;
    let until = std::time::Instant::now() + wait;
    loop {
        // SAFETY: a plain flock on a descriptor we own.
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            return Ok(Some(file));
        }
        let e = io::Error::last_os_error();
        if e.kind() != io::ErrorKind::WouldBlock {
            return Err(e);
        }
        if std::time::Instant::now() >= until {
            return Ok(None);
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
}

/// A path in the file's escaped form (always valid UTF-8), for D-Bus and Settings.
pub fn escape_path(path: &Path) -> String {
    String::from_utf8(escape(path.as_os_str().as_bytes())).unwrap_or_default()
}

/// Undoes [`escape_path`]: None for a malformed escape, a NUL byte, an empty or a
/// relative path.
pub fn unescape_path(text: &str) -> Option<PathBuf> {
    let path = PathBuf::from(OsString::from_vec(unescape(text.as_bytes())?));
    path.is_absolute().then_some(path)
}

fn boolean(v: &[u8]) -> Option<bool> {
    match v {
        b"true" => Some(true),
        b"false" => Some(false),
        _ => None,
    }
}

fn escape(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(raw.len());
    for chunk in raw.utf8_chunks() {
        for c in chunk.valid().chars() {
            if c == '\\' {
                out.extend_from_slice(b"\\\\");
            } else if c.is_control() {
                let mut buf = [0u8; 4];
                for b in c.encode_utf8(&mut buf).bytes() {
                    out.extend_from_slice(format!("\\x{b:02x}").as_bytes());
                }
            } else {
                let mut buf = [0u8; 4];
                out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
            }
        }
        for b in chunk.invalid() {
            out.extend_from_slice(format!("\\x{b:02x}").as_bytes());
        }
    }
    out
}

/// Undoes `escape`. None for a malformed escape or a NUL byte.
fn unescape(v: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(v.len());
    let mut i = 0;
    while i < v.len() {
        let b = match v[i] {
            b'\\' => match v.get(i + 1)? {
                b'\\' => {
                    i += 2;
                    b'\\'
                }
                b'x' => {
                    // Exactly two hex digits (from_str_radix alone would take "+1").
                    let hex = v.get(i + 2..i + 4)?;
                    if !hex.iter().all(u8::is_ascii_hexdigit) {
                        return None;
                    }
                    i += 4;
                    u8::from_str_radix(std::str::from_utf8(hex).ok()?, 16).ok()?
                }
                _ => return None,
            },
            b => {
                i += 1;
                b
            }
        };
        if b == 0 {
            return None;
        }
        out.push(b);
    }
    Some(out)
}

/// Whether `home` is on a mount of a type that is never indexed (the mount whose point
/// is the longest prefix of `home`).
pub fn home_on_skipped_mount(home: &Path, mountinfo: &[u8]) -> bool {
    parse_mountinfo(mountinfo)
        .into_iter()
        .filter(|(point, _)| home.starts_with(point))
        // The last of equally long points is the one on top.
        .fold(None::<(PathBuf, String)>, |best, m| match best {
            Some(b) if b.0.components().count() > m.0.components().count() => Some(b),
            _ => Some(m),
        })
        .is_some_and(|(_, fstype)| skips_mount_type(&fstype))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn text_round_trips_any_path_bytes() {
        let odd = PathBuf::from(OsString::from_vec(b"/h/a\\b\nc\xffd=e #f".to_vec()));
        let p = Policy {
            enabled: false,
            roots: vec!["/home/u".into(), odd.clone()],
            excludes: vec![odd],
            hidden: true,
            remember_opens: true,
            content: true,
            content_max_mb: 200,
            content_types: Some(vec![Group::Office]),
            content_snippets: false,
            content_excludes: vec!["/home/u/x\ny".into()],
        };
        let text = p.to_text();
        assert_eq!(text.iter().filter(|&&b| b == b'\n').count(), 13);
        assert_eq!(Policy::parse(&text).unwrap(), p);
    }

    #[test]
    fn types_that_are_not_known_are_not_read_and_no_error() {
        let parse = |v: &str| {
            let text = format!("content_types={v}\n");
            Policy::parse(text.as_bytes()).unwrap().content_types.unwrap()
        };
        assert_eq!(parse("html,pdf,office,text,office,ebook"), Group::ALL);
        assert_eq!(parse("text,mail"), [Group::Text]);
        for none in ["", "mail", "TEXT", "text office", "\u{ff}"] {
            assert_eq!(parse(none), [], "{none}");
        }
        // Kept as it is: a choice doesn't become "all, with those to come" by being saved.
        for v in ["office", "text,office", ""] {
            let line = format!("content_types={v}\n");
            let saved = Policy::parse(line.as_bytes()).unwrap().to_text();
            assert!(String::from_utf8(saved).unwrap().contains(&line), "{v}");
        }
        let p = Policy::parse(b"enabled=true\n").unwrap();
        assert_eq!(p.content_types, None);
        assert!(!String::from_utf8(p.to_text()).unwrap().contains("content_types"));
    }

    #[test]
    fn the_size_of_the_text_index_is_a_number_in_its_range() {
        let parse = |v: &str| Policy::parse(format!("enabled=true\ncontent_max_mb={v}\n").as_bytes());
        for good in ["64", "1024", "65536"] {
            assert_eq!(parse(good).unwrap().content_max_mb.to_string(), good);
        }
        for bad in [
            "",
            "0",
            "63",
            "65537",
            "-64",
            "+64",
            " 64",
            "1e3",
            "99999999999",
            "1 GB",
        ] {
            assert!(matches!(parse(bad), Err(Error::Syntax(2))), "{bad}");
        }
        // One from before there was a limit.
        let mut p = Policy::parse(b"content=true\n").unwrap();
        assert_eq!((p.content_max_mb, p.content_max_bytes()), (1024, 1 << 30));
        assert!(p.edit(Edit::ContentMaxMb(64)).unwrap());
        assert!(!p.edit(Edit::ContentMaxMb(64)).unwrap());
        for mb in [0, 63, 65_537, u32::MAX] {
            assert_eq!(p.edit(Edit::ContentMaxMb(mb)), Err(EditError::OutOfRange));
        }
        assert_eq!(p.content_max_mb, 64);
    }

    #[test]
    fn errors_name_the_line_and_unknown_keys_are_ignored() {
        assert!(matches!(Policy::parse(b"enabled=yes"), Err(Error::Syntax(1))));
        assert!(matches!(
            Policy::parse(b"# c\n\nroot=relative"),
            Err(Error::Syntax(3))
        ));
        assert!(matches!(Policy::parse(b"root=/a\\q"), Err(Error::Syntax(1))));
        assert!(matches!(Policy::parse(b"root=/a\\x00"), Err(Error::Syntax(1))));
        assert!(matches!(Policy::parse(b"novalue"), Err(Error::Syntax(1))));
        let p = Policy::parse(b"future=1\r\nroot=/a\nroot=/a\n").unwrap();
        assert_eq!(p.roots, [PathBuf::from("/a")]);
        assert!(p.enabled && !p.hidden && !p.content);
    }

    #[test]
    fn search_starts_off_when_home_is_on_a_network_mount() {
        let local = b"1 0 0:1 / / rw - ext4 /dev/sda1 rw\n";
        let nfs = b"1 0 0:1 / / rw - ext4 /dev/sda1 rw\n2 1 0:2 / /home rw - nfs4 srv:/h rw\n";
        let home = Path::new("/home/u");
        assert!(Policy::default_for(home, local).enabled);
        assert!(!Policy::default_for(home, nfs).enabled);
        // A network mount beside home, not above it, doesn't count.
        let beside = b"1 0 0:1 / / rw - ext4 /dev/sda1 rw\n2 1 0:2 / /home/other rw - nfs4 s:/o rw\n";
        assert!(Policy::default_for(home, beside).enabled);
    }
}
