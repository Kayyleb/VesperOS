//! never_read.rs
//!
//! What document search must never read: hidden and private places, other drives, and
//! names and texts that look like secrets; and the near misses that must stay readable.
//!
//! The secrets here are made up, and put together at run time so that no scanner takes
//! this file for a leak.
//!
//! Author: Kayyleb
//! Created: 2026-12-25
//! License: GPL-3.0-or-later

mod common;

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::time::Duration;

use common::{TempDir, is_root, output_with_timeout};
use vesper_search::extract::Group;
use vesper_search::mime::MimeTable;
use vesper_search::never_read::{Choice, NeverRead, Why, secret_headings, secret_text};
use vesper_search::rules::Rules;

struct Home {
    dir: TempDir,
    vars: HashMap<String, OsString>,
}

impl Home {
    fn new() -> Home {
        let dir = TempDir::new();
        dir.dir("home/Documents");
        Home {
            dir,
            vars: HashMap::new(),
        }
    }

    fn var(mut self, name: &str, value: impl Into<OsString>) -> Home {
        self.vars.insert(name.to_string(), value.into());
        self
    }

    fn rules(&self) -> NeverRead {
        NeverRead::new(&self.dir.path("home"), &|v| self.vars.get(v).cloned()).unwrap()
    }

    /// Makes the file, then asks about it.
    fn ask(&self, rel: &str) -> Option<Why> {
        self.rules().file(&self.dir.file(rel))
    }
}

fn text_file(home: &Home, rel: &str, text: &[u8]) -> PathBuf {
    let path = home.dir.file(rel);
    fs::write(&path, text).unwrap();
    path
}

const SIGNATURE: &str = "Signature: 8a477f597d28d172789f06886806bc55";

// Places

#[test]
fn ordinary_documents_may_be_read() {
    let home = Home::new();
    for f in [
        "home/letter.txt",
        "home/Documents/plan.md",
        "home/Documents/a/b/c/notes",
        "home/Documents/v1.2/read.me.txt",
        "home/Documents/Ünïcode 日本語.txt",
        "home/target/main.rs",
        "home/modules/node.txt",
        "elsewhere/shared.txt",
    ] {
        assert_eq!(home.ask(f), None, "{f}");
        assert_eq!(home.rules().by_path(&home.dir.path(f)), None, "{f}");
    }
}

#[test]
fn nothing_hidden_is_read_even_when_names_include_hidden_files() {
    let home = Home::new();
    let names = Rules::new(vec![home.dir.path("home")], vec![], true);
    for f in [
        "home/.bashrc",
        "home/.ssh/config",
        "home/.gnupg/notes.txt",
        "home/.password-store/bank.txt",
        "home/.local/share/keyrings/login.txt",
        "home/.local/share/kwalletd/a.txt",
        "home/.pki/a.txt",
        "home/.mozilla/firefox/a.json",
        "home/.config/BraveSoftware/a.json",
        "home/.var/app/org.example.App/a.json",
        "home/Documents/.drafts/a.txt",
        "home/Documents/.draft.txt",
        "home/Documents/.a/b/c/d.txt",
    ] {
        let path = home.dir.file(f);
        assert!(names.allows(&path), "the name is indexed: {f}");
        assert!(home.rules().file(&path).is_some(), "{f}");
        assert!(home.rules().by_path(&path).is_some(), "{f}");
    }
    assert_eq!(home.ask("home/Documents/.draft.txt"), Some(Why::Hidden));
    assert_eq!(home.ask("home/Documents/.a/b/c/d.txt"), Some(Why::Hidden));
}

#[test]
fn a_root_inside_a_hidden_folder_is_not_read() {
    let home = Home::new();
    let file = home.dir.file("home/.config/app/notes.txt");
    let names = Rules::new(vec![home.dir.path("home/.config/app")], vec![], false);
    assert!(names.allows(&file), "the name is indexed");
    assert_eq!(home.rules().file(&file), Some(Why::PrivateFolder));
    // Outside home too, where no list knows the folder.
    assert_eq!(home.ask("elsewhere/.x/root/notes.txt"), Some(Why::Hidden));
}

#[test]
fn the_way_to_home_does_not_count() {
    let dir = TempDir::new();
    let file = dir.file(".homes/passwords/u/Documents/a.txt");
    let never = NeverRead::new(&dir.path(".homes/passwords/u"), &|_| None).unwrap();
    assert_eq!(never.file(&file), None);
    assert_eq!(
        never.file(&dir.file(".homes/passwords/v/a.txt")),
        Some(Why::Hidden)
    );
}

#[test]
fn folders_named_by_variables_are_not_read_wherever_they_are() {
    for var in [
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
        "XDG_RUNTIME_DIR",
        "GNUPGHOME",
        "PASSWORD_STORE_DIR",
    ] {
        for place in ["home/moved", "elsewhere/moved"] {
            let home = Home::new();
            let moved = home.dir.path(place);
            // Before the folder exists as well as after.
            let home = home.var(var, moved.clone());
            let before = home.rules();
            let file = home.dir.file(&format!("{place}/deep/a.txt"));
            for never in [before, home.rules()] {
                assert_eq!(never.file(&file), Some(Why::PrivateFolder), "{var} {place}");
                assert_eq!(never.folder(&moved), Some(Why::PrivateFolder), "{var} {place}");
                assert_eq!(never.by_path(&file), Some(Why::PrivateFolder), "{var} {place}");
            }
            assert_eq!(home.ask(&format!("{place}2/a.txt")), None, "only that folder");
        }
    }
}

#[test]
fn a_variable_that_names_a_file_covers_that_file() {
    let home = Home::new();
    let file = home.dir.file("home/store.txt");
    let home = home.var("PASSWORD_STORE_DIR", file.clone());
    assert_eq!(home.rules().file(&file), Some(Why::PrivateFolder));
    assert_eq!(home.rules().by_path(&file), Some(Why::PrivateFolder));
    assert_eq!(home.ask("home/store2.txt"), None);
}

#[test]
fn a_relative_variable_is_ignored() {
    let home = Home::new().var("XDG_DATA_HOME", "Documents").var("GNUPGHOME", "");
    assert_eq!(home.ask("home/Documents/a.txt"), None);
}

#[test]
fn every_private_folder_in_home_may_be_a_link() {
    for link in [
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
    ] {
        let home = Home::new();
        let file = home.dir.file("home/dotfiles/it/a.txt");
        let link = home.dir.path("home").join(link);
        fs::create_dir_all(link.parent().unwrap()).unwrap();
        symlink(home.dir.path("home/dotfiles/it"), &link).unwrap();
        assert_eq!(home.rules().file(&file), Some(Why::PrivateFolder), "{link:?}");
        assert_eq!(home.ask("home/dotfiles/a.txt"), None, "beside {link:?}");
    }
}

#[test]
fn a_private_folder_that_is_a_link_covers_what_it_points_at() {
    let home = Home::new();
    for (link, place) in [
        ("home/.ssh", "home/dotfiles/ssh"),
        ("home/.config", "home/dotfiles/conf"),
        ("home/.local/share/keyrings", "elsewhere/rings"),
    ] {
        let file = home.dir.file(&format!("{place}/a.txt"));
        assert_eq!(home.rules().file(&file), None, "before the link: {place}");
        fs::create_dir_all(home.dir.path(link).parent().unwrap()).unwrap();
        symlink(home.dir.path(place), home.dir.path(link)).unwrap();
        assert_eq!(home.rules().file(&file), Some(Why::PrivateFolder), "{place}");
    }
    // Through a variable that names a link.
    let link = home.dir.path("link");
    symlink(home.dir.dir("home/store"), &link).unwrap();
    let home = home.var("PASSWORD_STORE_DIR", link);
    assert_eq!(home.ask("home/store/a.txt"), Some(Why::PrivateFolder));
}

#[test]
fn a_key_ring_or_password_store_is_known_by_what_it_holds() {
    for marker in [".gpg-id", "pubring.kbx", "trustdb.gpg", "private-keys-v1.d"] {
        let home = Home::new();
        let file = home.dir.file("home/work/store/deep/er/a.txt");
        let beside = home.dir.file("home/work/a.txt");
        assert_eq!(home.rules().file(&file), None);
        let at = home.dir.path("home/work/store").join(marker);
        if marker.ends_with(".d") {
            fs::create_dir(&at).unwrap();
        } else {
            fs::write(&at, "x").unwrap();
        }
        let never = home.rules();
        assert_eq!(never.file(&file), Some(Why::PrivateFolder), "{marker}");
        assert_eq!(
            never.folder(at.parent().unwrap()),
            Some(Why::PrivateFolder),
            "{marker}"
        );
        assert_eq!(never.file(&beside), None, "the folder above {marker}");
        assert_eq!(never.by_path(&file), None, "by_path doesn't look at the disk");
    }
}

#[test]
fn a_marker_that_is_a_broken_link_counts() {
    let home = Home::new();
    let file = home.dir.file("home/store/a.txt");
    symlink("nowhere", home.dir.path("home/store/.gpg-id")).unwrap();
    assert_eq!(home.rules().file(&file), Some(Why::PrivateFolder));
}

#[test]
fn a_folder_that_cannot_be_checked_is_not_read() {
    let home = Home::new();
    let never = home.rules();
    let gone = home.dir.path("home/gone/a.txt");
    assert_eq!(never.file(&gone), Some(Why::Unsure), "no such folder");
    let file = home.dir.file("home/a.txt");
    assert_eq!(never.folder(&file), Some(Why::Unsure), "a file, not a folder");
    if is_root() {
        return;
    }
    let closed = home.dir.dir("home/closed");
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o600)).unwrap();
    let said = never.folder(&closed);
    fs::set_permissions(&closed, fs::Permissions::from_mode(0o700)).unwrap();
    assert_eq!(said, Some(Why::Unsure));
    assert_eq!(never.folder(&closed), None);
}

#[test]
fn a_folder_reached_through_a_link_is_not_read() {
    let home = Home::new();
    home.dir.file("home/real/sub/a.txt");
    symlink(home.dir.path("home/real"), home.dir.path("home/link")).unwrap();
    let never = home.rules();
    assert_eq!(never.file(&home.dir.path("home/real/sub/a.txt")), None);
    for f in ["home/link/sub/a.txt", "home/link/x.txt"] {
        assert_eq!(never.file(&home.dir.path(f)), Some(Why::Unsure), "{f}");
    }
}

#[test]
fn odd_paths_are_not_read() {
    let home = Home::new();
    home.dir.file("home/Documents/a.txt");
    let never = home.rules();
    let up = home.dir.path("home/Documents/../Documents/a.txt");
    for p in [
        Path::new("a.txt"),
        Path::new(""),
        Path::new("/"),
        Path::new("home/a.txt"),
        &up,
    ] {
        assert_eq!(never.file(p), Some(Why::Unsure), "{p:?}");
        assert_eq!(never.by_path(p), Some(Why::Unsure), "{p:?}");
    }
}

#[test]
fn another_filesystem_is_not_read() {
    // /dev is a filesystem of its own on Linux and macOS.
    assert_eq!(
        Home::new().rules().folder(Path::new("/dev")),
        Some(Why::OtherDrive)
    );
}

#[test]
fn without_a_home_there_are_no_rules_to_go_by() {
    let dir = TempDir::new();
    assert!(NeverRead::new(&dir.path("none"), &|_| None).is_err());
}

#[test]
fn a_home_given_through_a_link_is_followed() {
    let dir = TempDir::new();
    let file = dir.file(".real/u/a.txt");
    symlink(dir.path(".real/u"), dir.path("home")).unwrap();
    let never = NeverRead::new(&dir.path("home"), &|_| None).unwrap();
    assert_eq!(never.file(&file), None);
}

#[test]
fn the_user_s_own_environment_is_used() {
    // In a process of its own: a test must not change this one's environment.
    if let Some(expect) = std::env::var_os("NEVER_READ_CHILD") {
        let system = NeverRead::system();
        if expect == "no home" {
            assert!(system.is_err());
        } else {
            assert_eq!(system.unwrap().file(Path::new(&expect)), Some(Why::PrivateFolder));
        }
        return;
    }
    let dir = TempDir::new();
    let file = dir.file("home/data/a.txt");
    let child = |expect: &OsStr, home: Option<PathBuf>| {
        let mut cmd = Command::new(std::env::current_exe().unwrap());
        cmd.args(["--exact", "the_user_s_own_environment_is_used"])
            // Where a relative HOME would lead somewhere.
            .current_dir(&dir.0)
            .env("NEVER_READ_CHILD", expect)
            .env("XDG_DATA_HOME", dir.path("home/data"))
            .env_remove("HOME");
        if let Some(home) = home {
            cmd.env("HOME", home);
        }
        let out = output_with_timeout(&mut cmd);
        let said = String::from_utf8_lossy(&out.stdout).into_owned();
        assert!(out.status.success() && said.contains("1 passed"), "{said}");
    };
    child(file.as_os_str(), Some(dir.path("home")));
    child(OsStr::new("no home"), None);
    child(OsStr::new("no home"), Some(PathBuf::from("home")));
}

// Caches and packages

#[test]
fn caches_and_installed_packages_are_not_read() {
    let home = Home::new();
    for f in [
        "home/web/node_modules/a/readme.md",
        "home/py/__pycache__/a.txt",
        "home/py/lib/site-packages/a/b.py",
    ] {
        assert_eq!(home.ask(f), Some(Why::Generated), "{f}");
    }
    assert_eq!(home.ask("home/web/node_modules.txt"), None);
    assert_eq!(home.ask("home/web/my_node_modules/a.txt"), None);

    let file = home.dir.file("home/build/deep/a.txt");
    let tag = "home/build/CACHEDIR.TAG";
    text_file(&home, tag, format!("{SIGNATURE}\n# made by a build\n").as_bytes());
    assert_eq!(home.rules().file(&file), Some(Why::Generated));
    text_file(&home, tag, SIGNATURE.as_bytes());
    assert_eq!(home.rules().file(&file), Some(Why::Generated), "no end of line");
    let almost = SIGNATURE.replace("bc55", "bc56");
    for not in ["", "Signature: ", &almost, &format!("\n{SIGNATURE}")] {
        text_file(&home, tag, not.as_bytes());
        assert_eq!(home.rules().file(&file), None, "{not:?}");
    }
}

#[test]
fn a_cache_tag_that_is_not_a_plain_file_says_nothing_and_never_hangs() {
    let home = Home::new();
    let file = home.dir.file("home/a/x.txt");
    let tag = home.dir.path("home/a/CACHEDIR.TAG");
    let made = Command::new("mkfifo").arg(&tag).status().unwrap();
    assert!(made.success());
    let (never, asked) = (home.rules(), file.clone());
    let got = in_time(move || never.file(&asked));
    assert_eq!(got, Some(None), "a pipe nobody writes to");
    fs::remove_file(&tag).unwrap();
    let real = text_file(&home, "home/real.tag", SIGNATURE.as_bytes());
    symlink(real, &tag).unwrap();
    assert_eq!(home.rules().file(&file), None, "a link");
    fs::remove_file(&tag).unwrap();
    fs::create_dir(&tag).unwrap();
    assert_eq!(home.rules().file(&file), None, "a folder");
}

#[test]
fn a_cache_tag_that_cannot_be_read_is_no_yes() {
    if is_root() {
        return;
    }
    let home = Home::new();
    let file = home.dir.file("home/a/x.txt");
    let tag = text_file(&home, "home/a/CACHEDIR.TAG", SIGNATURE.as_bytes());
    fs::set_permissions(tag, fs::Permissions::from_mode(0o000)).unwrap();
    assert_eq!(home.rules().file(&file), Some(Why::Unsure));
}

// Names

#[test]
fn only_the_types_that_were_chosen_are_read() {
    let home = Home::new();
    let globs = b"50:text/plain:*.txt\n50:application/vnd.oasis.opendocument.text:*.odt\n";
    let table = Arc::new(MimeTable::parse(globs, b""));
    let ask = |types: Option<&[Group]>, rel: &str| {
        let choice = Choice {
            types: types.map(<[Group]>::to_vec),
            excludes: Vec::new(),
        };
        let rules = home.rules().with(&choice, &table);
        let path = home.dir.file(rel);
        assert_eq!(rules.by_path(&path), rules.file(&path), "{rel}");
        rules.file(&path)
    };
    let (text, office) = (&[Group::Text][..], &[Group::Office][..]);
    for (types, txt, odt) in [
        (None, None, None),
        (Some(&Group::ALL[..]), None, None),
        (Some(text), None, Some(Why::NotChosen)),
        (Some(office), Some(Why::NotChosen), None),
        (Some(&[]), Some(Why::NotChosen), Some(Why::NotChosen)),
    ] {
        assert_eq!(ask(types, "home/a.txt"), txt, "{types:?}");
        assert_eq!(ask(types, "home/a.odt"), odt, "{types:?}");
        // A folder has no type, whatever its name.
        assert_eq!(ask(types, "home/old.odt/a.txt"), txt, "{types:?}");
        // What is no document may have been one, before it got another name.
        assert_eq!(ask(types, "home/a.old"), types.map(|_| Why::NotChosen));
        // And the other reasons stay.
        assert_eq!(ask(types, "home/passwords.txt"), Some(Why::SecretName));
    }
}

#[test]
fn files_named_like_secrets_are_not_read() {
    let home = Home::new();
    for name in [
        "id_rsa",
        "id_dsa",
        "id_ecdsa",
        "id_ed25519",
        "ID_RSA",
        "id-rsa",
        "id rsa",
        "id_work",
        "id_rsa.bak",
        "server.pem",
        "server.key",
        "SERVER.KEY",
        "me.p12",
        "me.pfx",
        "vault.kdbx",
        "vault.kdb",
        "a.gpg",
        "a.pgp",
        "a.txt.asc",
        "a.age",
        "home.ovpn",
        "credentials",
        "Credentials.csv",
        "known_hosts",
        "known-hosts.old",
        "known - hosts",
        "authorized_keys",
        "authorized keys",
        "Brave Passwords.csv",
        "my-PASSWORD.txt",
        "passwd",
        "etc_passwd.txt",
        "Recovery Codes.txt",
        "github-recovery-codes.txt",
        "recovery_code.txt",
        "recovery - code.txt",
        "recovery\u{2013}code.txt",
        "RecoveryCodes.txt",
        "Backup-codes-me.txt",
        "backup\u{a0}codes.txt",
        "2fa.txt",
        "Google 2FA.txt",
        "Google2FA.txt",
        "2fa_codes.txt",
        "2fa 2026-12-25 12-00-30.txt",
        "2fa20261225.txt",
        "8f2fa0c1d2e34b5a9c7d6e5f4a3b2c1d 2fa.txt",
        "a2fa.txt",
        // Almost UUIDs.
        "0b1fa1b0x2fa-1111-4222-8333-444455556666.txt",
        "0b1fa1b0-1111-4222-8333-my-2fa-list.txt",
        "recovery.codes.txt",
        "bitwarden_export_20261225.json",
    ] {
        let file = format!("home/Downloads/{name}");
        assert_eq!(home.ask(&file), Some(Why::SecretName), "{name}");
        assert_eq!(
            home.rules().by_path(&home.dir.path(&file)),
            Some(Why::SecretName),
            "{name}"
        );
    }
}

#[test]
fn names_that_only_come_close_may_be_read() {
    let home = Home::new();
    for name in [
        "id_rsa.pub",
        "id_ed25519.pub",
        "idea.txt",
        "id.txt",
        "grid_plan.txt",
        "keys.txt",
        "keyboard.txt",
        "key",
        "monkey.txt",
        "pem.txt",
        "notes.key.txt",
        "pages.txt",
        "a.agenda",
        "credentials_guide.txt",
        "hosts",
        "pass.txt",
        "passport.txt",
        "compass word list.txt",
        "recovery.txt",
        "code recovery.txt",
        "backup.txt",
        "chapter 2 family.txt",
        "Meeting 8f2fa0c1d2e34b5a9c7d6e5f4a3b2c1d.md",
        "3f2fa1b0-1111-4222-8333-444455556666.txt",
        "2fa1a1b0-1111-4222-8333-444455556666.txt",
        "2fa0c1d2e34b5a9c7d6e5f4a3b2c1d8f.md",
        "3f1fa1b0-1111-42fa-8333-444455552fa6.txt",
        "scan_0b2fa1c9.txt",
        "bitwarden guide.txt",
    ] {
        assert_eq!(home.ask(&format!("home/Downloads/{name}")), None, "{name}");
    }
}

#[test]
fn folders_named_like_password_lists_are_not_read() {
    let home = Home::new();
    for folder in [
        "Passwords",
        "my passwd",
        "Recovery codes",
        "backup-codes",
        "2FA",
        "credentials",
    ] {
        let file = format!("home/Documents/{folder}/deep/bank.txt");
        assert_eq!(home.ask(&file), Some(Why::SecretName), "{folder}");
    }
    // A key file's name says nothing when it is a folder's.
    for folder in ["id cards", "talk.key", "keys"] {
        assert_eq!(
            home.ask(&format!("home/Documents/{folder}/a.txt")),
            None,
            "{folder}"
        );
    }
}

#[test]
fn a_name_that_is_not_utf8_is_checked_too() {
    let home = Home::new();
    let folder = home.dir.path("home/Documents");
    let never = home.rules();
    let ask = |name: &[u8]| never.file(&folder.join(OsStr::from_bytes(name)));
    assert_eq!(ask(b"caf\xe9.txt"), None);
    assert_eq!(ask(b"caf\xe9 password.txt"), Some(Why::SecretName));
    assert_eq!(ask(b"\xff.pem"), Some(Why::SecretName));
}

// Texts

/// A private key's first line, for a kind such as `RSA `.
fn header(kind: &str, end: &str) -> String {
    format!("-----{} {kind}{} KEY{end}-----", "BEGIN", "PRIVATE")
}

/// `prefix` with `n` made-up characters after it.
fn token(prefix: &str, n: usize) -> String {
    prefix.to_string() + &"a1B2c3D4e5".repeat(20)[..n]
}

#[test]
fn texts_with_a_private_key_are_secret() {
    for h in [
        header("", ""),
        header("RSA ", ""),
        header("EC ", ""),
        header("OPENSSH ", ""),
        header("ENCRYPTED ", ""),
        header("PGP ", " BLOCK"),
        header("RSA ", "").replace("-----", "---- "),
        header("SSH2 ENCRYPTED ", "").replace("-----", "---- "),
        header("OpenVPN Static key V1 ", "").replace(" PRIVATE KEY", ""),
        header("RSA ", "").replace("-----", "\u{2014}\u{2013}"),
        header("RSA ", "").replace(' ', "\n"),
        header("OPENSSH ", "").replace(' ', "        "),
    ] {
        assert!(secret_text(&h), "{h:?}");
        assert!(secret_text(&format!("dear diary {h}\nMIIB\n")), "{h:?}");
        assert!(
            secret_text(&format!("{{\"key\": \"{h}\\nMIIB\"}}")),
            "in JSON: {h:?}"
        );
    }
    assert!(secret_text(&format!("{}-User-Key-File-3: ssh-ed25519", "PuTTY")));
    for kind in ["1", "PQ-1"] {
        let key = format!("{}-KEY-{kind}{}", "AGE-SECRET", "QPZRY9X8GF2TVDW0S3JN54KHCE");
        assert!(secret_text(&key), "{kind}");
    }
}

#[test]
fn a_key_far_into_a_long_text_is_found() {
    let filler = "The quick brown fox. ".repeat(900 * 1024 / 21);
    let key = format!("{filler}\n{}\nMIIB\n{filler}", header("RSA ", ""));
    assert!(secret_text(&key));
    assert!(!secret_text(&format!("{filler}\n{filler}")));
    assert!(secret_text(&format!("{filler}日本語{}", token("ghp_", 36))));
}

#[test]
fn other_blocks_and_talk_of_keys_may_be_read() {
    for text in [
        "",
        "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----",
        "-----BEGIN PUBLIC KEY-----\nMIIB",
        "-----BEGIN PGP PUBLIC KEY BLOCK-----\n",
        "-----BEGIN PGP MESSAGE-----\n",
        "Keep your PRIVATE KEY safe.",
        "BEGIN PRIVATE KEY",
        "- BEGIN with the PRIVATE KEY",
        "- BEGIN PRIVATE KEY now",
        "-----BEGIN PRIVATE NOTES-----",
        "AGE-SECRET-KEY-1 is how age's keys start",
        "BEGIN",
        "-BEGIN",
        "日本語-BEGIN 日本語",
    ] {
        assert!(!secret_text(text), "{text:?}");
    }
}

#[test]
fn password_exports_are_secret() {
    for (who, line) in [
        ("Brave and Chrome", "name,url,username,password,note"),
        (
            "Firefox",
            r#""url","username","password","httpRealm","formActionOrigin","guid""#,
        ),
        (
            "Bitwarden",
            "folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp",
        ),
        (
            "KeePassXC",
            r#""Group","Title","Username","Password","URL","Notes","TOTP""#,
        ),
        (
            "KeePass",
            r#""Account","Login Name","Password","Web Site","Comments""#,
        ),
        ("Apple", "Title,URL,Username,Password,Notes,OTPAuth"),
        ("tabs", "Login\tPasswd"),
        ("semicolons", "E-mail; Password"),
        ("short", "user,pass"),
        ("long", "the name of the user or their login,pass"),
        ("shorter", "user;pwd"),
        ("numbered", "username,password 1,password 2"),
    ] {
        assert!(secret_text(&format!("{line}\nx,y,z\n")), "{who}");
        assert!(
            secret_text(&format!("\u{feff}{line}\r\nx,y\r\n")),
            "{who}, from Windows"
        );
        assert!(
            secret_text(&format!("sep=,\r\n\r\n{line}\r\n")),
            "{who}, from Excel"
        );
        assert!(
            secret_text(&line.to_uppercase()),
            "{who}, only the header, in capitals"
        );
    }
}

#[test]
fn password_exports_in_json_are_secret() {
    let bitwarden = r#"{
  "encrypted": false,
  "folders": [],
  "items": [
    {"type": 1, "name": "Bank", "notes": null, "login": {
      "uris": [{"match": null, "uri": "https://bank.example"}],
      "username": "me", "password": "made up", "totp": null}}
  ]
}"#;
    let proton = r#"{"version":"1.2","vaults":{"a":{"name":"Me","items":[{"data":{"type":"login",
        "content":{"itemEmail":"","itemUsername":"me","password":"made up"}}}]}}}"#;
    for export in [bitwarden, proton] {
        assert!(secret_text(export), "{export}");
        assert!(secret_text(&format!("\u{feff}\n{export}")));
        assert!(secret_text(&export.replace([' ', '\n'], "")));
        assert!(secret_text(&export.replace("\":", "\" :\t")));
    }
    assert!(secret_text(&bitwarden.replace(r#""me""#, "null")), "no user");
    for text in [
        // Describes such fields, and says nothing of anybody's.
        r#"{"items":[{"username":{"type":"string"},"password":{"type":"string"}}]}"#,
        r#"{"items":[{"username":"me","password":{"type":"string"}}]}"#,
        r#"{"items":[{"username":{"type":"string"},"password":"made up"}]}"#,
        r#"{"items":{"username":"me","password":"made up"}}"#,
        r#"{"items":[{"username":"me","office":"3"}]}"#,
        r#"{"items":[{"password":"see the wall"}]}"#,
        r#"{"username":"User name","password":"Password"}"#,
    ] {
        assert!(!secret_text(text), "{text}");
    }
    assert!(!secret_text(&format!("See this: {bitwarden}")), "a text about it");
}

#[test]
fn other_tables_and_first_lines_may_be_read() {
    for text in [
        "department,password policy,reviewed\nsales,90 days,yes\n",
        "username,full name,office\n",
        "password\nhunter2\n",
        "login_password,site\n",
        "title,year\nuser,password\n",
        "def login(user, password):\n    pass\n",
        "use auth::{user, password};\n",
        "Our user guide explains in some detail how to log in, and why a good password matters so much here\n",
        "user,passport,compass\n",
    ] {
        assert!(!secret_text(text), "{text:?}");
    }
}

#[test]
fn texts_with_a_token_are_secret() {
    for (prefix, n) in [
        ("ghp_", 36),
        ("gho_", 36),
        ("ghu_", 36),
        ("ghs_", 36),
        ("ghr_", 36),
        ("xoxe-1", 40),
        ("xapp-1", 40),
        ("github_pat_", 82),
        ("glpat-", 20),
        ("xoxb-1", 40),
        ("xoxp-1", 40),
        ("xoxa-1", 40),
        ("sk-", 48),
        ("sk-", 20),
        ("sk-proj-", 40),
        ("sk-ant-api03-", 40),
        ("sk_live_", 24),
    ] {
        let t = token(prefix, n);
        for text in [
            t.clone(),
            format!("TOKEN={t}\n"),
            format!("Authorization: Bearer {t}."),
            format!("{{\"key\":\"{t}\"}}"),
            format!("https://me:{t}@proxy.example/v1"),
            format!("https://site.example/?key%3D{t}"),
            format!(r"key=\u0022{t}\u0022"),
            format!("日本語{t}日本語"),
            format!(r#"["key:\n{t}\n"]"#),
            format!(r#"["key:\r\t{t}"]"#),
            format!(r#"["key:\r{t}"]"#),
            format!(r"key=\x22{t}\x22"),
            // Colors in what a terminal showed.
            format!("\u{1b}[32m{t}\u{1b}[0m"),
            format!("\u{1b}[m{t}"),
            format!("\u{1b}[1;38;2;100;200;255m{t}"),
        ] {
            assert!(secret_text(&text), "{text}");
        }
    }
    let aws = format!("{}{}", "AKIA", "IOSFODNN7EXAMPLE");
    assert!(secret_text(&aws));
    assert!(secret_text(&format!("id,{aws},x")));
    assert!(secret_text(&aws.replace("AKIA", "ASIA")));
    assert!(secret_text(&format!("%3D{aws}")) && secret_text(&format!(r"\n{aws}\n")));
    assert!(secret_text(
        "otpauth-migration://offline?data=CjEKCk1hZGVVcA%3D%3D"
    ));
    assert!(secret_text(
        "scan otpauth://totp/Shop:me?issuer=Shop&secret=MADEUPMADEUPMADE&digits=6 now"
    ));
}

#[test]
fn words_that_only_start_like_a_token_may_be_read() {
    for text in [
        "sk-short".to_string(),
        "sk-learn and sk-image".to_string(),
        "Tokens start with ghp_, gho_, github_pat_, glpat-, xoxb-, sk- or AKIA.".to_string(),
        "sk-this-has-no-digit-in-it-at-all".to_string(),
        token("sk-", 19),
        token("task-", 40),
        token("disk-", 40),
        token("mask_sk-", 40),
        token("ghp_", 15),
        format!("ghp_ {}", token("", 40)),
        format!("{}{}", "AKIA", "IOSFODNN7EXAMPL"),
        format!("{}{}", "AKIA", "iosfodnn7example"),
        "SLOVAKIA 2026".to_string(),
        "HostKeyAlgorithms sk-ssh-ed25519-cert-v01@openssh.com,ssh-ed25519".to_string(),
        r"C:\new\".to_string() + &token("desk-", 24),
        "monthly_highs_and_lows_by_region".to_string(),
        "walkthroughs_and_tutorials_index".to_string(),
        "50%highs_and_lows_by_region".to_string(),
        "otpauth://totp/me is the link, secret=MADEUPMADEUPMADE is not in it".to_string(),
        "linuxapp-1-configuration-service".to_string(),
        "xapp-symbolic-icons_1.0.4_all.deb".to_string(),
        token("xoxb-1", 14),
        "MKTASIAGLVEERLKQWENRPTYYHH".to_string(),
        format!("{}{}", "AKIA", "IOSFODNN7EXAMPLES"),
        "otpauth://totp/{name}?secret={key}".to_string(),
        "otpauth://totp/me?secret=MADEUPMADEUPMAD".to_string(),
        "otpauth-migration://offline?data= and more words".to_string(),
        "Such a link starts with otpauth://totp and more.".to_string(),
        "An otpauth:// link has a secret= in it.".to_string(),
        // 20 characters before anything that ends a token, not in all.
        "sk-one1 two2 three3 four4 five5 six6".to_string(),
        // Not after an escape or a color, but in a word.
        token("item", 0) + &token("ghp_", 36),
        token("[12;am", 0) + &token("ghp_", 36),
        token(r"\x2m", 0) + &token("ghp_", 36),
    ] {
        assert!(!secret_text(&text), "{text:?}");
    }
}

/// What `work` gives, or None when it takes too long: a test that hangs says less than one
/// that fails.
fn in_time<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    let (tell, told) = std::sync::mpsc::channel();
    std::thread::spawn(move || tell.send(work()));
    told.recv_timeout(Duration::from_secs(5)).ok()
}

/// A text is at most 1 MiB, and one made to be slow must not hold up the others.
#[test]
fn no_text_takes_long_to_check() {
    const MIB: usize = 1 << 20;
    for piece in [
        "sk-",
        "sk-a",
        "sk_live_",
        "ghp_",
        "AKIA",
        "-BEGIN",
        "- BEGIN ",
        "-BEGIN PRIVATE ",
        "BEGIN\n",
        " ",
        "\n",
        "-",
        ",",
        "a",
        "user,",
        "sep=\n",
        "日",
        "otpauth://",
        "\\nsk-",
        "{\"items\"",
        "{\"password\" ",
        "AGE-SECRET-KEY-",
    ] {
        let text = piece.repeat(MIB / piece.len());
        assert!(
            in_time(move || secret_text(&text)).is_some(),
            "{piece:?} takes too long"
        );
    }
}

/// As the text of a PDF has them: a word a line, or a table's first row in one line.
#[test]
fn headings_of_a_password_table_in_a_pdf_are_secret() {
    for text in [
        "Site User name Password Note",
        "Accounts of the club\n\nSite\n\nUser name\n\nPassword\n\nNote\nbank okapi hunter2",
        "Username: Password:",
        "E-mail address, password",
        "PASSWORD\nLOGIN",
        "Site    Username/Password",
        "Service / Account / Pwd / URL",
    ] {
        assert!(secret_headings(text), "{text}");
    }
    for text in [
        "",
        "Password",
        "The user forgot the password.",
        "Users can change their password in Settings.",
        "Reset your account password in Settings.",
        "The user password must have 8 letters.",
        "Your login password",
        "Change your password. Users must log in again.",
        "Forgot password? Login here",
        "Password\nis what the\nuser types",
        "Ask for the password, then tell the user",
        "The account holder signs. Passwords are kept elsewhere.",
        "userpassword",
    ] {
        assert!(!secret_headings(text), "{text}");
    }
}
