//! policy.rs
//!
//! The search policy's file: reading, writing, faults in it, and the default.
//!
//! Author: Kayyleb
//! Created: 2026-12-13
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::ffi::OsString;
use std::fs;
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use vesper_search::policy::{Error, Policy};

#[test]
fn save_replaces_the_file_and_preserves_arbitrary_path_bytes() {
    let t = TempDir::new();
    let dir = t.path("config");
    let file = dir.join("search.conf");
    assert_eq!(Policy::load(&file).unwrap(), None);
    let mut p = Policy::default_for(&t.0, b"");
    let old = p.to_text();
    p.save(&file).unwrap();
    // An open reader keeps the old inode alive across replacement.
    let mut reader = fs::File::open(&file).unwrap();
    let odd = PathBuf::from(OsString::from_vec(b"/#=\\\n\x01\x7f\xff".to_vec()));
    p.enabled = false;
    p.hidden = true;
    p.roots.push(odd.clone());
    p.excludes.push(odd.join("excluded"));
    p.save(&file).unwrap();
    assert_ne!(
        reader.metadata().unwrap().ino(),
        fs::metadata(&file).unwrap().ino()
    );
    assert_eq!(std::io::read_to_string(&mut reader).unwrap().as_bytes(), old);
    assert_eq!(fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
    assert_eq!(fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(fs::read_dir(dir).unwrap().count(), 1);
    assert_eq!(Policy::load(&file).unwrap(), Some(p));
}

#[test]
fn parses_repeated_paths_comments_crlf_and_escapes() {
    let p = Policy::parse(b"# comment\r\n\r\nenabled=false\r\nhidden=true\r\nfuture=ignored\r\nroot=/a\r\nroot=/\\x61\r\nroot=/b\r\nexclude=/b/\\xFF\r\nexclude=/b/\\xff\r\n").unwrap();
    assert!(!p.enabled && p.hidden);
    assert_eq!(p.roots, [Path::new("/a"), Path::new("/b")]);
    assert_eq!(
        p.excludes,
        [PathBuf::from(OsString::from_vec(b"/b/\xff".to_vec()))]
    );
}

fn syntax(line: &[u8]) {
    let mut input = b"# valid\nhidden=false\n".to_vec();
    input.extend_from_slice(line);
    let error = Policy::parse(&input).expect_err("expected malformed line to be rejected");
    assert!(matches!(error, Error::Syntax(3)), "{error}");
    assert!(!error.to_string().contains("secret"), "{error}");
}

#[test]
fn malformed_lines_report_only_the_line_number() {
    for bad in [
        &b"secret"[..],
        b"enabled=secret",
        b"remember_opens=yes",
        b"content=yes",
        b"hidden=TRUE-secret",
        b"root=relative-secret",
        b"exclude=relative-secret",
        b"root=",
        b"exclude=",
        b"root=/secret\\",
        b"exclude=/secret\\u1234",
        b"root=/secret\\x",
        b"root=/secret\\x1",
        b"root=/secret\\xgz",
        b"root=/secret\\x00",
        b"root=/secret\0",
    ] {
        syntax(bad);
    }
}

#[test]
fn nul_is_a_syntax_error_even_outside_a_known_value() {
    for bad in [&b"future=secret\0"[..], b"ro\0ot=/secret", b"# secret\0"] {
        syntax(bad);
    }
}

#[test]
fn hex_escape_requires_two_hex_digits() {
    syntax(b"root=/secret\\x+1");
}

#[test]
fn default_without_mountinfo_enables_only_home_and_skips_hidden() {
    let home = Path::new("/home/user");
    let p = Policy::default_for(home, b"");
    assert!(p.enabled && !p.hidden);
    assert_eq!(p.roots, [home]);
    assert!(p.excludes.is_empty());
}

#[cfg(target_os = "linux")]
#[test]
fn default_policy_uses_the_mount_holding_home() {
    let home = Path::new("/home/user");
    for (point, kind, enabled) in [
        ("/home", "ext4", true),
        ("/home", "cifs", false),
        ("/home/user", "nfs4", false),
        ("/home/user", "fuse.sshfs", false),
        ("/home/username", "nfs4", true),
        ("/home/user/work", "nfs4", true),
    ] {
        let mounts = format!("1 0 0:1 / / rw - ext4 disk rw\n2 1 0:2 / {point} rw - {kind} server rw\n");
        let p = Policy::default_for(home, mounts.as_bytes());
        assert_eq!(p.enabled, enabled, "{kind} at {point}");
        assert_eq!(p.roots, [home]);
        assert!(p.excludes.is_empty() && !p.hidden);
    }
}

#[test]
fn save_leaves_an_unrelated_temp_symlink_and_its_target_intact() {
    let t = TempDir::new();
    let target = t.file("target");
    let dir = t.dir("config");
    // This was the staging name before save started creating unique files.
    let link = dir.join(format!(".search.conf.new-{}", std::process::id()));
    std::os::unix::fs::symlink(&target, &link).unwrap();
    let path = dir.join("search.conf");
    let policy = Policy::default_for(&t.0, b"");
    policy.save(&path).unwrap();
    assert_eq!(fs::read_link(&link).unwrap(), target);
    assert_eq!(fs::read(&target).unwrap(), b"x");
    assert!(fs::symlink_metadata(&path).unwrap().is_file());
    assert_eq!(Policy::load(&path).unwrap(), Some(policy));
    assert_eq!(fs::read_dir(dir).unwrap().count(), 2);
}

#[test]
fn remember_opens_defaults_to_false_and_round_trips_both_values() {
    let mut p = Policy::default_for(Path::new("/home/user"), b"");
    assert!(!p.remember_opens);
    assert!(
        !Policy::parse(b"enabled=true\nhidden=true\n")
            .unwrap()
            .remember_opens
    );
    for on in [false, true] {
        p.remember_opens = on;
        let text = String::from_utf8(p.to_text()).unwrap();
        assert!(text.lines().any(|line| line == format!("remember_opens={on}")));
        assert_eq!(Policy::parse(text.as_bytes()).unwrap(), p);
    }
}

#[test]
fn content_defaults_to_false_and_round_trips_both_values() {
    let mut p = Policy::default_for(Path::new("/home/user"), b"");
    assert!(!p.content);
    // A file from before there was such a key.
    assert!(
        !Policy::parse(b"enabled=true\nremember_opens=true\n")
            .unwrap()
            .content
    );
    for on in [false, true] {
        p.content = on;
        let text = String::from_utf8(p.to_text()).unwrap();
        assert!(text.lines().any(|line| line == format!("content={on}")));
        assert_eq!(Policy::parse(text.as_bytes()).unwrap(), p);
    }
}
