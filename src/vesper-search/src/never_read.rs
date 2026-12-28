//! never_read.rs
//!
//! What document search must never read, whatever the folder settings say: hidden
//! places, the folders where keys and passwords live, other drives, and files whose
//! name or text looks like a secret. `docs/plans/content-search.md`, decision 5.
//!
//! It comes on top of `rules.rs`, which says what is indexed by name: ask `Rules` first
//! (it also keeps us off network mounts, where even a look can hang).
//!
//! When in doubt the answer is no: a folder that can't be checked isn't read. The
//! patterns are best effort all the same. They are English, and a secret that looks like
//! nothing in particular isn't recognised.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

use std::ffi::{OsStr, OsString};
use std::fs::{self, OpenOptions};
use std::io::{self, ErrorKind, Read};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;

use crate::documents::group_of;
use crate::extract::Group;
use crate::mime::MimeTable;

/// Why a file isn't read. For counts and tests; it never holds a name or any text.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Why {
    /// It, or a folder above it, is hidden.
    Hidden,
    /// In a folder for keys, passwords or programs' own data, or in one that the user chose.
    PrivateFolder,
    /// Its name, or a folder's, looks like keys or passwords.
    SecretName,
    /// In a cache or a folder of installed packages.
    Generated,
    /// On another filesystem than the home folder. A btrfs subvolume of its own counts
    /// as another one: it has a device number of its own.
    OtherDrive,
    /// The folder couldn't be checked, or is reached through a link.
    Unsure,
    /// Its text holds a private key, a password export or a token.
    SecretText,
    /// A type of document that the user doesn't want read.
    NotChosen,
}

/// What the user chose to have read, of what may be.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Choice {
    /// The types that are read. None means all.
    pub types: Option<Vec<Group>>,
    /// Folders in which nothing is read.
    pub excludes: Vec<PathBuf>,
}

/// The folders that `$NAME` moves: the XDG ones, GnuPG's and pass's.
const VARIABLES: &[&str] = &[
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_CACHE_HOME",
    "XDG_RUNTIME_DIR",
    "GNUPGHOME",
    "PASSWORD_STORE_DIR",
];

/// Folders in home that are hidden, so never read; listed because one may be a link to a
/// place that isn't hidden (`~/.ssh` kept in `~/dotfiles/ssh`).
const HOME_FOLDERS: &[&str] = &[
    ".ssh",
    ".gnupg",
    ".password-store",
    ".pki",
    ".mozilla",
    ".thunderbird",
    ".aws",
    ".kube",
    ".docker",
    ".var",
    ".var/app",
    ".config",
    ".config/BraveSoftware",
    ".cache",
    ".local",
    ".local/share",
    ".local/share/keyrings",
    ".local/share/kwalletd",
    ".local/state",
];

/// What a password store or a GnuPG folder holds, wherever it is.
const MARKERS: &[&str] = &[".gpg-id", "pubring.kbx", "trustdb.gpg", "private-keys-v1.d"];

const GENERATED: &[&str] = &["node_modules", "__pycache__", "site-packages"];

/// The start of a real `CACHEDIR.TAG` (<https://bford.info/cachedir/>).
const CACHE_SIGNATURE: &[u8] = b"Signature: 8a477f597d28d172789f06886806bc55";

const KEY_EXTENSIONS: &[&str] = &[
    "pem", "key", "p12", "pfx", "kdbx", "kdb", "gpg", "pgp", "asc", "age", "ovpn",
];

/// Names of files that hold logins, whatever comes after a dot (`known_hosts.old`,
/// `credentials.csv`).
const LOGIN_NAMES: &[&str] = &["credentials", "known_hosts", "authorized_keys"];

/// Codes and logins, looked for with the separators left out (`BackupCodes.txt`,
/// `recovery.codes.txt`). Bitwarden names its export `bitwarden_export_DATE.json`.
const SECRET_LISTS: &[&str] = &["recoverycode", "backupcode", "bitwardenexport"];

/// GitHub's and GitLab's tokens start with these.
const TOKENS: &[&str] = &["ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-"];

/// Slack's do with these, and then a digit.
const SLACK_TOKENS: &[&str] = &["xoxb-", "xoxp-", "xoxa-", "xoxe-", "xapp-"];

/// The places never read, for one user.
#[derive(Debug, Clone)]
pub struct NeverRead {
    home: PathBuf,
    /// Home's own filesystem.
    dev: u64,
    private: Vec<PathBuf>,
    /// The types that are read, if the user chose, and what tells a file's type.
    types: Option<(Vec<Group>, Arc<MimeTable>)>,
    /// Whether PDFs can be read here ([`crate::pdf::is_possible`]).
    pdf: bool,
    /// They can't: what tells which files are PDFs.
    no_pdf: Option<Arc<MimeTable>>,
}

impl NeverRead {
    /// For the user whose home folder is `home`, with `var` to look up environment
    /// variables. Links are followed once, here: make a new one for each pass. An error
    /// (home can't be found) means that nothing may be read.
    pub fn new(home: &Path, var: &dyn Fn(&str) -> Option<OsString>) -> io::Result<NeverRead> {
        let home = fs::canonicalize(home)?;
        let dev = fs::metadata(&home)?.dev();
        let mut private = Vec::new();
        let places = VARIABLES
            .iter()
            .filter_map(|v| var(v).map(PathBuf::from))
            // The XDG standard says to ignore a relative one.
            .filter(|p| p.is_absolute())
            .chain(HOME_FOLDERS.iter().map(|f| home.join(f)));
        for place in places {
            if let Ok(real) = fs::canonicalize(&place) {
                private.push(real);
            }
            // As it was given too: it may not exist yet.
            private.push(place);
        }
        private.sort();
        private.dedup();
        Ok(NeverRead {
            home,
            dev,
            private,
            types: None,
            pdf: crate::pdf::is_possible(),
            no_pdf: None,
        })
    }

    /// For the user running this.
    pub fn system() -> io::Result<NeverRead> {
        let home = std::env::var_os("HOME")
            .filter(|h| Path::new(h).is_absolute())
            .ok_or_else(|| io::Error::new(ErrorKind::NotFound, "HOME isn't set"))?;
        NeverRead::new(Path::new(&home), &|name| std::env::var_os(name))
    }

    /// With what the user chose besides (`content_types` and `content_exclude` in the policy), links
    /// in the folders followed already ([`crate::policy::with_real`]): this is asked often, and a
    /// folder may be on a network drive that doesn't answer. `table` tells the files' types.
    pub fn with(mut self, choice: &Choice, table: &Arc<MimeTable>) -> NeverRead {
        self.types = choice.types.clone().map(|types| (types, Arc::clone(table)));
        if !self.pdf {
            self.no_pdf = Some(Arc::clone(table));
        }
        self.private.extend_from_slice(&choice.excludes);
        self.private.sort();
        self.private.dedup();
        self
    }

    /// Whether PDFs would be read if this computer could.
    pub fn misses_pdf(&self) -> bool {
        let chosen = self
            .types
            .as_ref()
            .is_none_or(|(types, _)| types.contains(&Group::Pdf));
        self.no_pdf.is_some() && chosen
    }

    /// As on a computer that can read PDFs, or can't, for the tests. Before [`NeverRead::with`].
    #[doc(hidden)]
    pub fn if_pdf_can_be_read(mut self, pdf: bool) -> NeverRead {
        self.pdf = pdf;
        self
    }

    /// Whether home itself is such a place, so that nothing in it is read: one of the variables
    /// names it, or it is marked as a cache or a folder for keys.
    pub fn is_home_private(&self) -> bool {
        self.folder(&self.home).is_some()
    }

    /// Whether a folder that is open is on home's own drive. [`NeverRead::folder`] asks by the
    /// path, where another drive may be mounted since.
    pub fn is_on_home_drive(&self, open: &fs::Metadata) -> bool {
        open.dev() == self.dev
    }

    /// Why the file at `path` isn't read, or None if it may be: its folder, then its name.
    /// Not whether it is a link: open it with `O_NOFOLLOW`, or a link reads what it points at.
    pub fn file(&self, path: &Path) -> Option<Why> {
        let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
            return Some(Why::Unsure);
        };
        self.folder(folder).or_else(|| self.by_name(path, name))
    }

    /// Why nothing in the folder at `path` is read, or None. Looks at the disk, so a pass
    /// over many files should ask once for each folder.
    pub fn folder(&self, path: &Path) -> Option<Why> {
        self.folder_by_name(path).or_else(|| self.folder_on_disk(path))
    }

    /// The private places in the folder at `path`, itself too.
    pub fn private_below<'a>(&'a self, path: &'a Path) -> impl Iterator<Item = &'a Path> {
        self.private
            .iter()
            .map(PathBuf::as_path)
            .filter(move |place| place.starts_with(path))
    }

    /// The part of `file` that needs no disk: enough to see that a new name (after a
    /// rename) isn't allowed, not that it is.
    pub fn by_path(&self, path: &Path) -> Option<Why> {
        let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
            return Some(Why::Unsure);
        };
        self.folder_by_name(folder).or_else(|| self.by_name(path, name))
    }

    fn by_name(&self, path: &Path, name: &OsStr) -> Option<Why> {
        if name.as_bytes().first() == Some(&b'.') {
            return Some(Why::Hidden);
        }
        if self.private.iter().any(|p| p == path) {
            return Some(Why::PrivateFolder);
        }
        if secret_file_name(name) {
            return Some(Why::SecretName);
        }
        let is_pdf = |table: &Arc<MimeTable>| group_of(table, name.as_bytes()) == Some(Group::Pdf);
        if self.no_pdf.as_ref().is_some_and(is_pdf) {
            return Some(Why::NotChosen);
        }
        let (types, table) = self.types.as_ref()?;
        // Nor one that is no document: it may have been one of a type that isn't chosen, and its
        // text still be there under another name.
        let chosen = group_of(table, name.as_bytes()).is_some_and(|g| types.contains(&g));
        (!chosen).then_some(Why::NotChosen)
    }

    /// Whether documents of the type called `name` ([`Group::name`]) are read.
    pub fn reads(&self, name: &str) -> bool {
        if self.no_pdf.is_some() && name == Group::Pdf.name() {
            return false;
        }
        let Some((types, _)) = &self.types else {
            return true;
        };
        types.iter().any(|g| g.name() == name)
    }

    fn folder_by_name(&self, path: &Path) -> Option<Why> {
        // `..` would make every check below look at the wrong place.
        if !path.is_absolute() || path.components().any(|c| c == Component::ParentDir) {
            return Some(Why::Unsure);
        }
        if self.private.iter().any(|p| path.starts_with(p)) {
            return Some(Why::PrivateFolder);
        }
        // The way to home says nothing about what is in it; anywhere else every folder
        // counts, those above a root the user chose too.
        let below = path.strip_prefix(&self.home).unwrap_or(path);
        below.components().find_map(|c| {
            let Component::Normal(name) = c else { return None };
            if name.as_bytes().first() == Some(&b'.') {
                Some(Why::Hidden)
            } else if GENERATED.iter().any(|g| name == *g) {
                Some(Why::Generated)
            } else {
                secret_folder_name(name).then_some(Why::SecretName)
            }
        })
    }

    fn folder_on_disk(&self, path: &Path) -> Option<Why> {
        // A folder on the way may have been replaced by a link to somewhere else.
        if !fs::canonicalize(path).is_ok_and(|real| real == path) {
            return Some(Why::Unsure);
        }
        match fs::symlink_metadata(path) {
            Ok(m) if m.dev() != self.dev => return Some(Why::OtherDrive),
            Ok(_) => {}
            Err(_) => return Some(Why::Unsure),
        }
        path.ancestors().find_map(|folder| {
            for marker in MARKERS {
                match fs::symlink_metadata(folder.join(marker)) {
                    Ok(_) => return Some(Why::PrivateFolder),
                    Err(e) if e.kind() == ErrorKind::NotFound => {}
                    Err(_) => return Some(Why::Unsure),
                }
            }
            match is_cache(folder) {
                Ok(cache) => cache.then_some(Why::Generated),
                Err(_) => Some(Why::Unsure),
            }
        })
    }
}

/// Whether a file of this name can say that nothing in its folder may be read.
pub fn is_marker(name: &[u8]) -> bool {
    name == b"CACHEDIR.TAG" || MARKERS.iter().any(|marker| name == marker.as_bytes())
}

/// Whether `folder` holds a real `CACHEDIR.TAG`: a regular file that starts with the
/// signature. An empty file of that name says nothing.
fn is_cache(folder: &Path) -> io::Result<bool> {
    let opened = OpenOptions::new()
        .read(true)
        // Not through a link, and not waiting for someone to write to a pipe.
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_NOCTTY)
        .open(folder.join("CACHEDIR.TAG"));
    let file = match opened {
        Ok(file) => file,
        // None, or a link.
        Err(e) if e.kind() == ErrorKind::NotFound || e.raw_os_error() == Some(libc::ELOOP) => {
            return Ok(false);
        }
        Err(e) => return Err(e),
    };
    if !file.metadata()?.is_file() {
        return Ok(false);
    }
    let mut start = Vec::new();
    file.take(CACHE_SIGNATURE.len() as u64).read_to_end(&mut start)?;
    Ok(start == CACHE_SIGNATURE)
}

/// A name with its case, and the kind and number of separators, taken out:
/// `Recovery - Codes.txt` is `recovery_codes.txt`.
fn plain_name(name: &OsStr) -> String {
    let mut out = String::new();
    for c in name.to_string_lossy().chars() {
        // Hyphens and dashes other than ASCII's too.
        if c == '-' || c == '_' || c.is_whitespace() || ('\u{2010}'..='\u{2015}').contains(&c) {
            if !out.ends_with('_') {
                out.push('_');
            }
        } else {
            out.extend(c.to_lowercase());
        }
    }
    out
}

/// Names, of files and folders alike, that say what is inside is secret.
fn says_secret(plain: &str) -> bool {
    if ["password", "passwd"].iter().any(|w| plain.contains(w)) || without_ids(plain).contains("2fa") {
        return true;
    }
    let joined = plain.replace(['_', '.'], "");
    if SECRET_LISTS.iter().any(|w| joined.contains(w)) {
        return true;
    }
    let stem = plain.split('.').next().unwrap_or(plain);
    LOGIN_NAMES.contains(&stem)
}

/// A name without the UUIDs and the runs of 8 or more hexadecimal digits in it: one in 150
/// has a `2fa` somewhere, and some programs put one in every name (Notion's exports). A
/// run that starts with it stays (`2fa20261225`), unless it is as long as such an id.
fn without_ids(plain: &str) -> String {
    let hex = |s: &str| s.bytes().take_while(u8::is_ascii_hexdigit).count();
    let mut out = String::new();
    let mut rest = plain;
    while let Some(c) = rest.chars().next() {
        let mut parts = rest.splitn(5, '_');
        let uuid = [8, 4, 4, 4, 12].into_iter().all(|n| {
            parts
                .next()
                .is_some_and(|p| hex(p) == n && (n == 12 || p.len() == n))
        });
        let run = if uuid { 36 } else { hex(rest) };
        if run >= 32 || (run >= 8 && !rest.starts_with("2fa")) {
            out.push(' ');
            rest = &rest[run..];
        } else {
            // The whole run, so that its end isn't taken for one by itself.
            let n = run.max(c.len_utf8());
            out.push_str(&rest[..n]);
            rest = &rest[n..];
        }
    }
    out
}

fn secret_folder_name(name: &OsStr) -> bool {
    says_secret(&plain_name(name))
}

fn secret_file_name(name: &OsStr) -> bool {
    let plain = plain_name(name);
    let extension = plain.rsplit_once('.').map(|(_, e)| e);
    says_secret(&plain)
        // SSH keys: `id_ed25519`, `id_work`. The public half may be read.
        || (plain.starts_with("id_") && extension != Some("pub"))
        || extension.is_some_and(|e| KEY_EXTENSIONS.contains(&e))
}

/// Whether a document's text holds a private key, is a password export or has a known kind of
/// token in it. The whole document is then left out, not only that part. It can only judge
/// the text it is given: ask about all that was read, not only what is kept of it.
pub fn secret_text(text: &str) -> bool {
    has_private_key(text) || is_password_table(text) || is_password_json(text) || has_token(text)
}

fn is_dash(c: char) -> bool {
    c == '-' || ('\u{2010}'..='\u{2015}').contains(&c)
}

/// `-----BEGIN ... PRIVATE KEY-----` in any of its forms (PKCS, OpenSSH, PGP's
/// `PRIVATE KEY BLOCK`, SSH2's four dashes and spaces), also with its words on two lines
/// or its dashes turned into long ones by a word processor. And PuTTY's, OpenVPN's and age's
/// keys (age's newer ones start with `AGE-SECRET-KEY-PQ-1`).
fn has_private_key(text: &str) -> bool {
    text.match_indices("BEGIN").any(|(at, word)| {
        if !text[..at].trim_end().ends_with(is_dash) {
            return false;
        }
        let rest = &text[at + word.len()..];
        // The longest real title is about 30 characters.
        let end = rest
            .char_indices()
            .take(100)
            .find(|&(_, c)| !(c.is_ascii_uppercase() || c.is_ascii_digit() || c.is_whitespace()));
        let Some((end, stop)) = end else { return false };
        let words: Vec<&str> = rest[..end].split_whitespace().collect();
        is_dash(stop) && words.windows(2).any(|w| w == ["PRIVATE", "KEY"])
    }) || text.contains("PuTTY-User-Key-File-")
        || text.contains("BEGIN OpenVPN Static key")
        || has_run(text, "AGE-SECRET-KEY-", 20, |c| {
            c.is_ascii_alphanumeric() || c == '-'
        })
}

/// Whether the first line names the columns of a password export: one for the password
/// and another for the user, login, email or account. That covers what Brave, Chrome,
/// Firefox, Bitwarden, KeePassXC and Apple's Passwords write as tables.
fn is_password_table(text: &str) -> bool {
    let first = text
        .trim_start_matches('\u{feff}')
        .lines()
        .map(str::trim)
        // Excel puts its separator on a line of its own.
        .find(|l| !l.is_empty() && !l.to_ascii_lowercase().starts_with("sep="));
    first.is_some_and(names_password_and_user)
}

/// The same for a table in an office document, which may have a title and other tables above it:
/// any row may be the one with the names. `text` has tabs between a row's cells. People write
/// headings such as `User name:`, `Password (old)` and `Password #1`: what counts is the part
/// before such a sign.
pub fn secret_table(text: &str) -> bool {
    let heading = |cell: &str| {
        let cell = cell.trim_start_matches(|c: char| !c.is_alphanumeric());
        // Two headings in one cell stay: "User, password".
        let end = cell.find(|c: char| !(c.is_alphanumeric() || " _-./,;".contains(c)));
        cell[..end.unwrap_or(cell.len())].to_string()
    };
    text.lines().filter(|l| l.contains('\t')).any(|l| {
        let headings: Vec<String> = l.split('\t').map(heading).collect();
        names_password_and_user(&headings.join("\t"))
    })
}

/// The same for a PDF, whose text has no tabs: of a table's row it may be a word a line, or all in
/// one. So this looks for lines of nothing but headings, right after each other. In sentences the
/// two words are often side by side ("Reset your account password").
pub fn secret_headings(text: &str) -> bool {
    let (mut password, mut user) = (false, false);
    for line in text.lines() {
        for word in line.split(|c: char| c.is_whitespace() || "/|,;:".contains(c)) {
            let word = word.trim_matches(|c: char| !c.is_alphanumeric()).to_lowercase();
            match word.as_str() {
                "password" | "passwords" | "passwd" | "pass" | "pwd" => password = true,
                "user" | "username" | "user-name" | "users" | "login" | "email" | "e-mail" | "account" => {
                    user = true
                }
                // What else is in the first row of such a table.
                "" | "name" | "site" | "website" | "web" | "url" | "service" | "system" | "app" | "title"
                | "address" | "note" | "notes" | "pin" | "id" | "no" | "nr" | "old" | "new" | "date"
                | "type" | "link" => {}
                _ => {
                    (password, user) = (false, false);
                    break;
                }
            }
        }
        if password && user {
            return true;
        }
    }
    false
}

/// Whether this line has the names of two columns, one for the password and one for the user.
fn names_password_and_user(line: &str) -> bool {
    let (mut password, mut user) = (false, false);
    for column in line.split([',', ';', '\t']) {
        let column = column.trim().trim_matches(['"', '\'']).trim().to_lowercase();
        // A column's name, not a piece of a sentence or of code (`def login(user,
        // password):`).
        let is_name =
            column.len() <= 40 && column.chars().all(|c| c.is_alphanumeric() || " _-./".contains(c));
        if !is_name {
            continue;
        }
        let holds = |words: &[&str]| words.iter().any(|w| column.contains(w));
        // One column is one or the other: Bitwarden's is `login_password`.
        if holds(&["password", "passwd"]) || column == "pass" || column == "pwd" {
            password = true;
        } else if holds(&["user", "login", "email", "e-mail", "account"]) {
            user = true;
        }
    }
    password && user
}

/// Whether this is JSON with a list of items that have a user and a password: what Bitwarden
/// and Proton Pass write. A schema that only describes such fields has `{` after the key.
fn is_password_json(text: &str) -> bool {
    let text = text.trim_start_matches('\u{feff}').trim_start();
    let has = |key: &str, starts: &[char]| {
        text.match_indices(key).any(|(at, _)| {
            let value = text[at + key.len()..].trim_start().strip_prefix(':');
            value.is_some_and(|v| v.trim_start().starts_with(starts))
        })
    };
    text.starts_with('{')
        && has("\"items\"", &['['])
        && has("\"password\"", &['"'])
        && ["\"username\"", "\"itemUsername\"", "\"email\"", "\"itemEmail\""]
            .iter()
            // The user may be missing: `null`.
            .any(|key| has(key, &['"', 'n']))
}

/// GitHub, GitLab, AWS and Slack tokens, the `sk-` keys of OpenAI, Anthropic, Stripe and
/// others, and the links that set up two-step codes. Each has enough after its prefix to be
/// one rather than a mention of its kind.
fn has_token(text: &str) -> bool {
    let in_token = |c: char| c.is_ascii_alphanumeric() || c == '-' || c == '_';
    let capital = |c: char| c.is_ascii_uppercase() || c.is_ascii_digit();
    let digit = |c: char| c.is_ascii_digit();
    TOKENS.iter().any(|prefix| {
        // Not the end of a word: `highs_and_lows`.
        after(text, prefix, |c| c.is_ascii_alphanumeric()).any(|rest| run_after(rest, in_token).len() >= 16)
    }) || SLACK_TOKENS.iter().any(|prefix| {
        after(text, prefix, |c| c.is_ascii_alphanumeric())
            .any(|rest| rest.starts_with(digit) && run_after(rest, in_token).len() >= 16)
    }) || ["AKIA", "ASIA"].iter().any(|prefix| {
        // Just so long: proteins are written in capitals too.
        after(text, prefix, capital).any(|rest| run_after(rest, capital).len() == 16)
    }) || ["sk-", "sk_live_"].iter().any(|prefix| {
        // `task-` and `disk-` aren't `sk-`.
        after(text, prefix, in_token).any(|rest| {
            let run = run_after(rest, in_token);
            run.len() >= 20
                && run.contains(digit)
                // `sk-ssh-ed25519-cert-v01@openssh.com` is a kind of key, not a key.
                && !rest[run.len()..].starts_with("@openssh.com")
        })
    }) || has_code_link(text)
}

/// `otpauth://totp/...?secret=...`, which sets up two-step codes, and what Google
/// Authenticator exports.
fn has_code_link(text: &str) -> bool {
    // Split, so that each stretch of text is looked at once.
    text.split("otpauth://").skip(1).any(|link| {
        let link = run_after(link, |c| !c.is_whitespace());
        link.split("secret=")
            .skip(1)
            .any(|secret| run_after(secret, |c| c.is_ascii_alphanumeric()).len() >= 16)
    }) || has_run(text, "otpauth-migration://offline?data=", 16, |c| {
        c.is_ascii_alphanumeric() || "%+/=-_".contains(c)
    })
}

/// What follows each `prefix` in `text` that doesn't go on from a character before it that
/// `joins`. Such a character may be the end of an escape, though: `\n`, `\u0022` or `%3D`, or a
/// terminal's color code (`[32m`).
fn after<'a>(
    text: &'a str,
    prefix: &'a str,
    joins: impl Fn(char) -> bool + 'a,
) -> impl Iterator<Item = &'a str> {
    text.match_indices(prefix).filter_map(move |(at, _)| {
        let before = &text[..at];
        (!before.ends_with(&joins) || ends_with_escape(before)).then(|| &text[at + prefix.len()..])
    })
}

fn ends_with_escape(before: &str) -> bool {
    let hex = |b: &[u8]| b.iter().all(u8::is_ascii_hexdigit);
    match before.as_bytes() {
        [.., b'\\', b'n' | b'r' | b't'] => true,
        [.., b'%', a, b] | [.., b'\\', b'x', a, b] => hex(&[*a, *b]),
        [.., b'\\', b'u', a, b, c, d] => hex(&[*a, *b, *c, *d]),
        // The longest, for a color of its own, is 19 characters between the two.
        [color @ .., b'm'] => {
            let mut code = color.iter().rev().take(20);
            code.find(|b| !(b.is_ascii_digit() || **b == b';')) == Some(&b'[')
        }
        _ => false,
    }
}

fn run_after(text: &str, belongs: impl Fn(char) -> bool) -> &str {
    let end = text.find(|c| !belongs(c)).unwrap_or(text.len());
    &text[..end]
}

/// Whether `prefix` is somewhere in `text` with at least `least` characters that
/// `belongs` accepts right after it.
fn has_run(text: &str, prefix: &str, least: usize, belongs: impl Fn(char) -> bool) -> bool {
    text.match_indices(prefix).any(|(at, _)| {
        text[at + prefix.len()..]
            .chars()
            .take(least)
            .filter(|&c| belongs(c))
            .count()
            == least
    })
}
