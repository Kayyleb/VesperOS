//! rules.rs
//!
//! What is indexed and what may be shown: the roots, the user's exclusions, hidden
//! files, and folders on network or encrypted mounts inside a root.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};

/// Mount types never indexed: network filesystems, automounts (which would mount on
/// access) and encrypted folders such as Plasma Vaults.
const SKIPPED_TYPES: &[&str] = &[
    "nfs",
    "nfs4",
    "cifs",
    "smb3",
    "smbfs",
    "ncpfs",
    "afs",
    "ceph",
    "9p",
    "davfs",
    "autofs",
    "fuse.sshfs",
    "fuse.rclone",
    "fuse.s3fs",
    "fuse.cryfs",
    "fuse.gocryptfs",
    "fuse.encfs",
    "fuse.gvfsd-fuse",
    "fuse.kio-fuse",
];

pub fn skips_mount_type(fstype: &str) -> bool {
    SKIPPED_TYPES.contains(&fstype)
}

/// (mount point, type) for each line of a `/proc/self/mountinfo` text. Read as bytes:
/// a mount point may be any bytes, not only UTF-8.
pub fn parse_mountinfo(text: impl AsRef<[u8]>) -> Vec<(PathBuf, String)> {
    text.as_ref()
        .split(|&c| c == b'\n')
        .filter_map(|line| {
            // Optional fields come before " - "; the mount point is field 5.
            let sep = line.windows(3).position(|w| w == b" - ")?;
            let (left, right) = (&line[..sep], &line[sep + 3..]);
            let point = left.split(|&c| c == b' ').nth(4)?;
            let fstype = right.split(|&c| c == b' ').next()?;
            Some((
                PathBuf::from(OsString::from_vec(unescape(point))),
                String::from_utf8_lossy(fstype).into_owned(),
            ))
        })
        .collect()
}

/// Undoes mountinfo's octal escapes (`\040` for a space, and so on).
fn unescape(b: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'\\' && i + 3 < b.len() && b[i + 1..i + 4].iter().all(|c| (b'0'..=b'7').contains(c)) {
            out.push((b[i + 1] - b'0') * 64 + (b[i + 2] - b'0') * 8 + (b[i + 3] - b'0'));
            i += 4;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    out
}

#[derive(Debug, Clone)]
pub struct Rules {
    roots: Vec<PathBuf>,
    excluded: Vec<PathBuf>,
    include_hidden: bool,
    skipped_mounts: Vec<PathBuf>,
    /// The Trash and removable media (see `with_default_excludes`).
    default_excluded: Vec<PathBuf>,
}

impl Rules {
    /// Duplicate roots are dropped.
    pub fn new(mut roots: Vec<PathBuf>, excluded: Vec<PathBuf>, include_hidden: bool) -> Rules {
        let mut seen: Vec<PathBuf> = Vec::new();
        roots.retain(|r| {
            let new = !seen.contains(r);
            seen.push(r.clone());
            new
        });
        Rules {
            roots,
            excluded,
            include_hidden,
            skipped_mounts: Vec::new(),
            default_excluded: Vec::new(),
        }
    }

    /// Skips the mounts of a skipped type that are inside a root. A mount at or above a
    /// root (home itself on NFS, say) is not skipped: the user chose that root.
    pub fn with_mounts(mut self, mounts: &[(PathBuf, String)]) -> Rules {
        self.skipped_mounts = mounts
            .iter()
            .filter(|(point, fstype)| {
                skips_mount_type(fstype) && self.roots.iter().any(|r| point.starts_with(r) && point != r)
            })
            .map(|(point, _)| point.clone())
            .collect();
        self
    }

    /// Rules with this system's mounts. On Linux an unreadable mount table is an
    /// error, not "no mounts": it would let network and vault mounts be indexed.
    /// Elsewhere (the tests on macOS) no mounts are known.
    pub fn with_system_mounts(self) -> std::io::Result<Rules> {
        if cfg!(target_os = "linux") {
            let text = fs::read("/proc/self/mountinfo")?;
            Ok(self.with_mounts(&parse_mountinfo(&text)))
        } else {
            Ok(self)
        }
    }

    /// Adds the default exclusions inside the roots: the Trash (`$XDG_DATA_HOME/Trash`,
    /// else `~/.local/share/Trash`) and removable media (`/media`, `/run/media`). Like
    /// skipped mounts, one at or above a root is left alone: the user chose that root.
    pub fn with_default_excludes(mut self) -> Rules {
        let data = std::env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(|| std::env::var_os("HOME").map(|h| Path::new(&h).join(".local/share")));
        let defaults = data
            .map(|d| d.join("Trash"))
            .into_iter()
            .chain([PathBuf::from("/media"), PathBuf::from("/run/media")]);
        for d in defaults {
            if self.roots.iter().any(|r| d.starts_with(r) && &d != r) {
                self.default_excluded.push(d);
            }
        }
        self
    }

    /// Never index or show the index itself (`db`) or the files SQLite keeps beside it,
    /// whatever the other rules say, hidden files included. Only those files: the
    /// folder holding them may be an indexed folder.
    pub fn with_private(mut self, db: &Path) -> Rules {
        for suffix in [""].iter().chain(&crate::store::SIDE_FILES) {
            let mut name = db.as_os_str().to_owned();
            name.push(suffix);
            self.excluded.push(PathBuf::from(name));
        }
        self
    }

    /// The mounts inside a root that are never walked.
    pub fn skipped_mounts(&self) -> &[PathBuf] {
        &self.skipped_mounts
    }

    /// Whether an exclusion (the user's or a default one) lies strictly below `path`.
    pub fn excludes_below(&self, path: &Path) -> bool {
        self.excluded
            .iter()
            .chain(&self.default_excluded)
            .chain(&self.skipped_mounts)
            .any(|e| e != path && e.starts_with(path))
    }

    /// The exclusions (the user's, default ones and skipped mounts) strictly below
    /// `path`.
    pub fn exclusions_below(&self, path: &Path) -> Vec<PathBuf> {
        self.excluded
            .iter()
            .chain(&self.default_excluded)
            .chain(&self.skipped_mounts)
            .filter(|e| *e != path && e.starts_with(path))
            .cloned()
            .collect()
    }

    pub fn roots(&self) -> &[PathBuf] {
        &self.roots
    }

    /// True if `path` is one of the roots (walked on its own, not as part of another).
    pub fn is_root(&self, path: &Path) -> bool {
        self.roots.iter().any(|r| r == path)
    }

    /// True for a hidden name (one starting with "."), unless hidden files are included.
    pub fn skips_name(&self, name: &[u8]) -> bool {
        !self.include_hidden && name.first() == Some(&b'.')
    }

    /// True when `path` is in an excluded folder or a skipped mount. Matching is by
    /// whole path components: excluding `/home/u/Work` leaves `/home/u/Workshop`.
    ///
    /// A root the user chose inside an exclusion wins for its own folder: with roots `/`
    /// and `/media/usb`, the drive is indexed though `/media` is excluded under `/`. A
    /// root the user excluded by name stays excluded; one only a default exclusion or a
    /// skipped mount covers does not.
    pub fn excludes(&self, path: &Path) -> bool {
        let chosen = |e: &PathBuf, at_too: bool| {
            self.roots
                .iter()
                .any(|r| r.starts_with(e) && (at_too || r != e) && path.starts_with(r))
        };
        self.excluded
            .iter()
            .any(|e| path.starts_with(e) && !chosen(e, false))
            || self
                .skipped_mounts
                .iter()
                .chain(&self.default_excluded)
                .any(|e| path.starts_with(e) && !chosen(e, true))
    }

    /// Whether a search may show `path`: inside a root (not the root itself), not
    /// excluded, and not hidden below its root unless hidden files are included.
    pub fn allows(&self, path: &Path) -> bool {
        let Some(root) = self
            .roots
            .iter()
            .filter(|r| path.starts_with(r))
            .max_by_key(|r| r.components().count())
        else {
            return false;
        };
        if path == root || self.excludes(path) {
            return false;
        }
        let rest = path.strip_prefix(root).unwrap_or(path);
        self.include_hidden
            || !rest
                .components()
                .any(|c| self.skips_name(c.as_os_str().as_bytes()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(s: &str) -> PathBuf {
        PathBuf::from(s)
    }

    #[test]
    fn exclusions_match_whole_components() {
        let r = Rules::new(vec![p("/home/u")], vec![p("/home/u/Work")], false);
        assert!(r.excludes(&p("/home/u/Work")));
        assert!(r.excludes(&p("/home/u/Work/a/b.txt")));
        assert!(!r.excludes(&p("/home/u/Workshop")));
        assert!(!r.excludes(&p("/home/u/Workshop/plan.txt")));
        assert!(!r.excludes(&p("/home/u/Wor")));
    }

    #[test]
    fn allows_only_visible_non_excluded_paths_inside_a_root() {
        let r = Rules::new(vec![p("/home/u")], vec![p("/home/u/Private")], false);
        assert!(r.allows(&p("/home/u/notes.txt")));
        assert!(r.allows(&p("/home/u/Docs/notes.txt")));
        assert!(!r.allows(&p("/home/u")), "the root itself");
        assert!(!r.allows(&p("/home/other/notes.txt")), "outside every root");
        assert!(!r.allows(&p("/home/u/Private/notes.txt")));
        assert!(!r.allows(&p("/home/u/.config/notes.txt")), "hidden folder");
        assert!(!r.allows(&p("/home/u/Docs/.secret")), "hidden file");
    }

    #[test]
    fn hidden_components_above_the_root_do_not_count() {
        let r = Rules::new(vec![p("/tmp/.work/home")], vec![], false);
        assert!(r.allows(&p("/tmp/.work/home/notes.txt")));
    }

    #[test]
    fn hidden_files_can_be_included() {
        let r = Rules::new(vec![p("/home/u")], vec![], true);
        assert!(!r.skips_name(b".bashrc"));
        assert!(r.allows(&p("/home/u/.config/app.conf")));
        let r = Rules::new(vec![p("/home/u")], vec![], false);
        assert!(r.skips_name(b".bashrc"));
        assert!(!r.skips_name(b"a.bashrc"));
    }

    #[test]
    fn parses_mountinfo_with_escapes_and_optional_fields() {
        let text = "\
22 1 8:2 / / rw,relatime shared:1 - ext4 /dev/sda2 rw
40 22 0:41 / /home/u/Network\\040Share rw,nosuid shared:20 master:3 - cifs //nas/share rw
41 22 0:42 / /home/u/Vaults/Diary rw - fuse.gocryptfs Diary rw
42 22 0:43 / /home/u/Games rw - btrfs /dev/sda3 rw";
        let m = parse_mountinfo(text);
        assert_eq!(m.len(), 4);
        assert_eq!(m[1], (p("/home/u/Network Share"), "cifs".to_string()));
        assert_eq!(m[2].1, "fuse.gocryptfs");
    }

    #[test]
    fn skips_network_and_vault_mounts_inside_roots_only() {
        let mounts = parse_mountinfo(
            "\
1 0 0:1 / /home rw - nfs4 server:/home rw
2 1 0:2 / /home/u/Network\\040Share rw - cifs //nas/share rw
3 1 0:3 / /home/u/Vaults/Diary rw - fuse.gocryptfs Diary rw
4 1 0:4 / /home/u/Games rw - btrfs /dev/sda3 rw
5 1 0:5 / /mnt/backup rw - nfs server:/b rw",
        );
        let r = Rules::new(vec![p("/home/u")], vec![], false).with_mounts(&mounts);
        assert!(r.excludes(&p("/home/u/Network Share/a.txt")));
        assert!(r.excludes(&p("/home/u/Vaults/Diary/entry.md")));
        assert!(
            !r.excludes(&p("/home/u/Games/save.dat")),
            "btrfs subvolume in home is indexed"
        );
        assert!(
            !r.excludes(&p("/home/u/notes.txt")),
            "home on NFS was chosen as a root"
        );
        assert!(
            !r.excludes(&p("/mnt/backup/x")),
            "outside the roots: not this rule's business"
        );
    }

    #[test]
    fn a_mount_exactly_at_a_root_is_not_skipped() {
        let mounts = parse_mountinfo("1 0 0:1 / /home/u rw - cifs //nas/u rw");
        let r = Rules::new(vec![p("/home/u")], vec![], false).with_mounts(&mounts);
        assert!(!r.excludes(&p("/home/u/notes.txt")));
    }

    #[test]
    fn the_deepest_root_decides_what_is_hidden() {
        let r = Rules::new(vec![p("/h"), p("/h/.x/r")], vec![], false);
        assert!(
            r.allows(&p("/h/.x/r/f.txt")),
            "inside the deeper root, .x is above it"
        );
        assert!(!r.allows(&p("/h/.x/other.txt")), "only the /h root covers this");
    }

    #[test]
    fn duplicate_roots_are_dropped() {
        let r = Rules::new(vec![p("/a"), p("/b"), p("/a")], vec![], false);
        assert_eq!(r.roots(), [p("/a"), p("/b")]);
        assert!(r.is_root(&p("/b")) && !r.is_root(&p("/b/c")));
    }

    #[test]
    fn unescape_leaves_other_backslashes() {
        assert_eq!(unescape(b"a\\040b"), b"a b");
        assert_eq!(unescape(b"a\\\\b"), b"a\\\\b");
        assert_eq!(unescape(b"end\\04"), b"end\\04");
        assert_eq!(unescape(b"x\\134y"), b"x\\y");
    }
}
