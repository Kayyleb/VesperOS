//! documents.rs
//!
//! Reading documents into the content index: which files are documents, whether they may be
//! read, and one pass over all of them. Step 1b of `docs/plans/content-search.md`.
//!
//! Who does what: `rules.rs` says what is indexed at all, `never_read.rs` what is never read,
//! `extract.rs` has a locked-down helper read a file, and `content.rs` keeps the text. This is
//! the only place that opens documents.
//!
//! A file may change, move or be replaced at any moment. So whatever was asked before a file
//! was read is asked again before its text is stored.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::content::{DocState, Identity};
use crate::extract::{Fail, Group, Outcome, Skip};
use crate::mime::MimeTable;
use crate::never_read::NeverRead;
use crate::rules::Rules;
use crate::store::{Result, Store, ext_of, fold};
use crate::walk::{open_at, open_dir};

/// Types that count as plain text in shared-mime-info and aren't read, with every type below
/// them: XML, web pages (they have a reader of their own), mail, calendars and contacts (the
/// owner's decision), settings that are there to hold a password, and things that are only
/// written in letters, such as PostScript.
const NOT_TEXT: &[&str] = &[
    "application/xml",
    "text/html",
    "text/htmlh",
    "application/rtf",
    "application/mbox",
    "text/calendar",
    "text/vcard",
    "text/rfc822-headers",
    "text/x-ldif",
    "application/x-cisco-vpn-settings",
    "application/x-openvpn-profile",
    "application/x-ica",
    "application/pkcs7-signature",
    "application/postscript",
    "application/mac-binhex40",
    "application/x-profile",
    "text/x-uuencode",
    "text/x-hex",
];

/// Text by its name, where shared-mime-info has no type for it or takes it for something else
/// (`.ts` for translations or video, `.mdx` for a game). Not `.conf`, `.ini` and the like:
/// they are settings, not documents, and many hold passwords.
const TEXT_EXTENSIONS: &[&str] = &[
    "adoc", "asciidoc", "bash", "clj", "cts", "fs", "graphql", "hcl", "jsonc", "jsonl", "jsx", "kts", "less",
    "mdx", "mts", "ndjson", "nix", "proto", "qmd", "r", "rmd", "sol", "styl", "svelte", "swift", "text",
    "textile", "tf", "ts", "tsx", "vim", "vue", "wiki", "zig", "zsh",
];

/// The same for whole names.
const TEXT_NAMES: &[&str] = &[
    "changes",
    "containerfile",
    "dockerfile",
    "gemfile",
    "jenkinsfile",
    "license",
    "licence",
    "news",
    "notes",
    "notice",
    "rakefile",
    "todo",
    "vagrantfile",
];

/// Office documents by their types: OpenDocument, also in one XML file, and Microsoft's since 2007,
/// also with macros (which aren't text, and aren't read). Not templates.
const OFFICE: &[&str] = &[
    "application/vnd.oasis.opendocument.text",
    "application/vnd.oasis.opendocument.spreadsheet",
    "application/vnd.oasis.opendocument.presentation",
    "application/vnd.oasis.opendocument.text-flat-xml",
    "application/vnd.oasis.opendocument.spreadsheet-flat-xml",
    "application/vnd.oasis.opendocument.presentation-flat-xml",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    "application/vnd.openxmlformats-officedocument.presentationml.slideshow",
    "application/vnd.ms-word.document.macroenabled.12",
    "application/vnd.ms-excel.sheet.macroenabled.12",
    "application/vnd.ms-powerpoint.presentation.macroenabled.12",
    "application/vnd.ms-powerpoint.slideshow.macroenabled.12",
];

/// Web pages, also those written as XML. Not one file with all that belongs to it (`.mhtml`).
const HTML: &[&str] = &["text/html", "application/xhtml+xml"];

/// The group of a file called `name`, or None if it isn't a document that is read.
pub fn group_of(table: &MimeTable, name: &[u8]) -> Option<Group> {
    let lname = fold(name);
    if TEXT_NAMES.contains(&lname.as_str()) || TEXT_EXTENSIONS.contains(&ext_of(&lname, false)) {
        return Some(Group::Text);
    }
    let mime = table.type_of(name);
    if OFFICE.iter().any(|office| mime.eq_ignore_ascii_case(office)) {
        return Some(Group::Office);
    }
    if mime.eq_ignore_ascii_case("application/epub+zip") {
        return Some(Group::Ebook);
    }
    if mime.eq_ignore_ascii_case("application/pdf") {
        return Some(Group::Pdf);
    }
    if HTML.iter().any(|html| mime.eq_ignore_ascii_case(html)) {
        return Some(Group::Html);
    }
    // Pictures, models and playlists written as text aren't something to read either.
    let document = mime.starts_with("text/") || mime.starts_with("application/");
    (document && table.is_a(mime, "text/plain") && !NOT_TEXT.iter().any(|no| table.is_a(mime, no)))
        .then_some(Group::Text)
}

/// Has a file read, usually by `extract::Helpers`. An error means that no file can be read.
pub type Ask<'a> = dyn FnMut(&File, Group) -> io::Result<Outcome> + 'a;

/// What a pass did, in files.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Stats {
    /// Read and stored, those without a word in them too.
    pub read: u64,
    /// Of those, the ones of which only the first part is kept.
    pub partial: u64,
    /// Not read again: they are as they were.
    pub kept: u64,
    /// Not to be read, or not text, or with a secret in them. Not said which: that would tell
    /// where the secrets are.
    pub skipped: u64,
    /// The helper broke on them.
    pub failed: u64,
    /// Changed while they were read, or can't be opened now. The next pass tries again.
    pub later: u64,
    /// Texts taken out because their files aren't read any more.
    pub removed: u64,
}

/// Brings the content index attached to `store` up to date with the disk: reads the documents
/// among the indexed files that are new or changed, newest first, and takes out the texts of
/// files that aren't read any more. Each text is stored by itself, so a pass that is stopped is
/// taken up by the next. Crawl the names first, and re-key ([`Store::rekey_content`]).
///
/// Deleted texts are in the file until [`Store::checkpoint`] has nothing left to do.
pub fn read_documents(
    store: &Store,
    rules: &Rules,
    never: &NeverRead,
    table: &MimeTable,
    ask: &mut Ask<'_>,
) -> Result<Stats> {
    let mut stats = Stats::default();
    let documents = store.files(&|name| group_of(table, name))?;
    let wanted: HashSet<i64> = documents.iter().map(|&(id, _)| id).collect();
    for id in store.files_with_docs()? {
        if !wanted.contains(&id) && store.delete_text(id)? {
            stats.removed += 1;
        }
    }
    let mut pass = Pass {
        store,
        rules,
        never,
        ask,
        parts: HashMap::new(),
        folders: HashMap::new(),
    };
    for (id, group) in documents {
        match pass.file(id, group)? {
            Done::Read { partial } => {
                stats.read += 1;
                stats.partial += u64::from(partial);
            }
            Done::Kept => stats.kept += 1,
            Done::Skipped => stats.skipped += 1,
            Done::Failed => stats.failed += 1,
            Done::Later => stats.later += 1,
        }
    }
    Ok(stats)
}

/// What came of one file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Done {
    Read { partial: bool },
    Kept,
    Skipped,
    Failed,
    Later,
}

struct Pass<'a, 'b> {
    store: &'a Store,
    rules: &'a Rules,
    never: &'a NeverRead,
    ask: &'a mut Ask<'b>,
    parts: HashMap<i64, (i64, Vec<u8>)>,
    /// Whether anything in a folder may be read: asked once in a pass before reading, and
    /// again for each file before storing.
    folders: HashMap<PathBuf, bool>,
}

impl Pass<'_, '_> {
    fn file(&mut self, id: i64, group: Group) -> Result<Done> {
        let Some(path) = self.store.path_of(id, &mut self.parts)? else {
            return Ok(Done::Later);
        };
        let may = self.may_read(&path);
        if let Some(done) = look(self.store, id, &path, group, may)? {
            return Ok(done);
        }
        match read_file(&path, group, self.never, self.ask)? {
            Some(read) => keep(self.store, self.never, id, &path, group, read),
            None => Ok(Done::Later),
        }
    }

    fn may_read(&mut self, path: &Path) -> bool {
        if !self.rules.allows(path) || self.never.by_path(path).is_some() {
            return false;
        }
        let Some(folder) = path.parent() else {
            return false;
        };
        if let Some(&may) = self.folders.get(folder) {
            return may;
        }
        let may = self.never.folder(folder).is_none();
        self.folders.insert(folder.to_path_buf(), may);
        may
    }
}

/// Before reading the file at `path`, entry `id`: what comes of it without being read, or None
/// if it is to be read. A text that isn't the file's any more goes, and so does that of a file
/// that may not be read (`may`).
pub(crate) fn look(store: &Store, id: i64, path: &Path, group: Group, may: bool) -> Result<Option<Done>> {
    if !may {
        store.delete_text(id)?;
        return Ok(Some(Done::Skipped));
    }
    let now = Identity::of_file(path);
    if let Some(doc) = store.doc(id)? {
        let same = now.is_some_and(|now| {
            // The device's number can be another after a restart.
            Identity { dev: 0, ..now }
                == Identity {
                    dev: 0,
                    ..doc.identity
                }
        });
        if same && doc.group == group.name() && doc.version == group.version() {
            return Ok(Some(Done::Kept));
        }
        // The text is of something that isn't there any more, whatever comes of reading. One that
        // only another version of the reader read stays until the new one is stored.
        if !same {
            store.delete_text(id)?;
        }
    }
    if now.is_none() {
        // Gone, or a link, a pipe or the like, which never is a document.
        return Ok(Some(if Identity::of(path).is_none() {
            Done::Later
        } else {
            Done::Skipped
        }));
    }
    Ok(None)
}

/// What reading a file gave, and which file it was.
pub(crate) struct Text {
    pub(crate) identity: Identity,
    pub(crate) outcome: Outcome,
}

/// Opens the file at `path` and has it read. None if it can't be opened, or isn't the same
/// after it was read. Needs no index, so it can run beside the thread that has it.
pub(crate) fn read_file(
    path: &Path,
    group: Group,
    never: &NeverRead,
    ask: &mut Ask<'_>,
) -> io::Result<Option<Text>> {
    let Ok(file) = open(path, never) else {
        return Ok(None);
    };
    let Some(before) = identity(&file) else {
        return Ok(None);
    };
    settle(before.ctime_ns);
    let outcome = match ask(&file, group)? {
        // The helper looks for secrets in all it read. But it can't be trusted.
        Outcome::Text { text, .. } if group.holds_secret(&text) => Outcome::Skipped(Skip::Secret),
        outcome => outcome,
    };
    Ok((identity(&file) == Some(before)).then_some(Text {
        identity: before,
        outcome,
    }))
}

/// Stores what reading the file at `path`, entry `id`, gave: its text, or why it has none.
pub(crate) fn keep(
    store: &Store,
    never: &NeverRead,
    id: i64,
    path: &Path,
    group: Group,
    read: Text,
) -> Result<Done> {
    // The folder may have been hidden, moved or replaced meanwhile.
    if never.file(path).is_some() {
        return Ok(Done::Later);
    }
    let (name, version) = (group.name(), group.version());
    let (state, done) = match read.outcome {
        Outcome::Text { text, partial } => {
            let state = store.put_text_part(id, &read.identity, name, version, &text, partial)?;
            return Ok(match state {
                DocState::Stale => Done::Later,
                state => Done::Read {
                    partial: state == DocState::Partial,
                },
            });
        }
        Outcome::Failed(why) => (failed(why), Done::Failed),
        // Not the file's doing: an error of the disk, or no helper.
        Outcome::Skipped(Skip::Unreadable | Skip::NotAFile | Skip::Unknown) | Outcome::NotTried => {
            return Ok(Done::Later);
        }
        Outcome::Skipped(Skip::TooBig | Skip::Binary | Skip::Encoding | Skip::Secret) => {
            (SKIPPED, Done::Skipped)
        }
        Outcome::Skipped(Skip::Locked) => (LOCKED, Done::Skipped),
        // As that of a document whose reader found no text.
        Outcome::Skipped(Skip::NoText) => (DocState::Empty.as_str(), Done::Skipped),
    };
    // Remembered, so that it isn't read again until it changes.
    if store.put_without_text(id, &read.identity, name, version, state)? {
        Ok(done)
    } else {
        Ok(Done::Later)
    }
}

/// The open file's identity, if it is a regular file.
fn identity(file: &File) -> Option<Identity> {
    let m = file.metadata().ok()?;
    m.is_file().then(|| Identity::from(&m))
}

/// The `state` of a file that isn't text, is too big or has a secret in it: one for all, as the
/// index would otherwise be a list of the files with secrets.
const SKIPPED: &str = "skipped";
/// That of a document with a password. Anybody who opens it sees as much.
const LOCKED: &str = "locked";

fn failed(why: Fail) -> &'static str {
    match why {
        Fail::Crashed => "crashed",
        Fail::Timeout => "timeout",
        Fail::BadReply => "bad reply",
        Fail::Killed => "killed",
    }
}

/// Opens the file at `path` for reading, through its folder and without following a link
/// anywhere on the way. Only if the folder is on home's drive and the file on the same mount as
/// the folder: either may be a mount of something else. Doesn't wait for anybody to write to a
/// pipe, and doesn't count as a use of the file (its access time stays) where the system allows
/// that.
fn open(path: &Path, never: &NeverRead) -> io::Result<File> {
    let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(io::ErrorKind::InvalidInput.into());
    };
    let folder = File::from(open_dir(folder)?);
    let elsewhere = || io::Error::from_raw_os_error(libc::EXDEV);
    if !never.is_on_home_drive(&folder.metadata()?) {
        return Err(elsewhere());
    }
    let flags = libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY;
    let open = |more| open_at(folder.as_raw_fd(), name.as_bytes(), flags | more);
    #[cfg(target_os = "linux")]
    let file: io::Result<OwnedFd> = match open(libc::O_NOATIME) {
        // Only for the file's owner.
        Err(e) if e.raw_os_error() == Some(libc::EPERM) => open(0),
        other => other,
    };
    #[cfg(not(target_os = "linux"))]
    let file: io::Result<OwnedFd> = open(0);
    let file = File::from(file?);
    if !same_mount(&folder, &file) {
        return Err(elsewhere());
    }
    Ok(file)
}

/// Whether an open file is on the same mount as its folder. Not by their device numbers: on an
/// overlay (the live session) every file has another one than its folder. An error means no.
#[cfg(target_os = "linux")]
fn same_mount(folder: &File, file: &File) -> bool {
    let mount = |fd: libc::c_int| {
        let mut st = std::mem::MaybeUninit::<libc::statx>::zeroed();
        // SAFETY: an empty path means the descriptor itself, and `st` is valid for writes. All
        // zeros is a valid value of it.
        let st = unsafe {
            let r = libc::statx(
                fd,
                c"".as_ptr(),
                libc::AT_EMPTY_PATH,
                libc::STATX_MNT_ID,
                st.as_mut_ptr(),
            );
            (r == 0).then(|| st.assume_init())?
        };
        // Linux 5.8 and later say it.
        (st.stx_mask & libc::STATX_MNT_ID != 0).then_some(st.stx_mnt_id)
    };
    let folder = mount(folder.as_raw_fd());
    folder.is_some() && folder == mount(file.as_raw_fd())
}

#[cfg(not(target_os = "linux"))]
fn same_mount(folder: &File, file: &File) -> bool {
    use std::os::unix::fs::MetadataExt;
    matches!((folder.metadata(), file.metadata()), (Ok(a), Ok(b)) if a.dev() == b.dev())
}

/// Filesystems tell times apart by a few milliseconds, up to ten. Reading starts later than
/// that after the file's last change, so a change made meanwhile has another time.
const TICK: Duration = Duration::from_millis(20);

fn settle(changed_ns: i64) {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let changed = Duration::from_nanos(changed_ns.max(0) as u64);
    // One from the future says that the clock was wrong, not how long to wait.
    if let Some(ago) = now.checked_sub(changed) {
        std::thread::sleep(TICK.saturating_sub(ago));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::symlink;
    use std::sync::mpsc;
    use std::time::Instant;

    struct Folder(PathBuf);

    impl Folder {
        fn new(test: &str) -> Folder {
            let name = format!("vesper-search-documents-{}-{test}", std::process::id());
            let path = std::env::temp_dir().join(name);
            fs::create_dir(&path).unwrap();
            Folder(fs::canonicalize(path).unwrap())
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn a_link_is_not_followed_and_a_pipe_not_waited_for() {
        let f = Folder::new("open");
        let never = NeverRead::new(&f.0, &|_| None).unwrap();
        fs::create_dir(f.0.join("real")).unwrap();
        fs::write(f.0.join("real/a.txt"), "a").unwrap();
        symlink(f.0.join("real/a.txt"), f.0.join("file")).unwrap();
        symlink(f.0.join("real"), f.0.join("folder")).unwrap();
        assert!(open(&f.0.join("real/a.txt"), &never).is_ok());
        assert!(open(&f.0.join("file"), &never).is_err());
        assert!(open(&f.0.join("folder/a.txt"), &never).is_err());
        assert!(open(&f.0.join("real/../real/a.txt"), &never).is_err());

        let pipe = f.0.join("pipe");
        let made = std::process::Command::new("mkfifo").arg(&pipe).status();
        assert!(made.unwrap().success());
        let (tell, told) = mpsc::channel();
        let regular = open(&f.0.join("real/a.txt"), &never).unwrap();
        std::thread::spawn(move || tell.send(open(&pipe, &never)));
        let pipe = told.recv_timeout(Duration::from_secs(5)).expect("it waits");
        assert!(identity(&regular).is_some());
        assert!(identity(&pipe.unwrap()).is_none());
    }

    #[test]
    fn a_file_from_another_mount_is_noticed() {
        let f = Folder::new("mount");
        fs::write(f.0.join("a.txt"), "a").unwrap();
        let folder = File::open(&f.0).unwrap();
        assert!(same_mount(&folder, &File::open(f.0.join("a.txt")).unwrap()));
        assert!(!same_mount(&folder, &File::open("/dev/null").unwrap()));

        // A folder that is one, though its files are on the same mount as it.
        #[cfg(target_os = "linux")]
        {
            let never = NeverRead::new(&f.0, &|_| None).unwrap();
            let e = open(Path::new("/proc/version"), &never).unwrap_err();
            assert_eq!(e.raw_os_error(), Some(libc::EXDEV));
        }
    }

    #[test]
    fn a_file_changed_just_now_waits_a_moment() {
        let ns = |t: SystemTime| t.duration_since(UNIX_EPOCH).unwrap().as_nanos() as i64;
        let took = |changed: SystemTime| {
            let start = Instant::now();
            settle(ns(changed));
            start.elapsed()
        };
        assert!((0..20).any(|_| took(SystemTime::now()) >= TICK / 2));
        // These don't wait at all, but a busy computer may take its time.
        let short = |changed: SystemTime| (0..20).any(|_| took(changed) < TICK / 4);
        assert!(short(SystemTime::now() - Duration::from_secs(1)));
        assert!(short(SystemTime::now() + Duration::from_secs(3600)));
        settle(-1);
    }
}
