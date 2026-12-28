//! policy_edit.rs
//!
//! Policy edits (Settings and `ctl`) and the escaped form of paths.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

mod common;

use common::TempDir;
use std::ffi::OsString;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use vesper_search::extract::Group;
use vesper_search::policy::{Edit, EditError, Policy, escape_path, unescape_path};

fn policy() -> Policy {
    Policy::default_for(Path::new("/home/u"), b"")
}

#[test]
fn toggles_report_whether_they_changed_anything() {
    let mut p = policy();
    assert!(p.enabled && !p.hidden);
    assert_eq!(p.edit(Edit::Enabled(true)), Ok(false));
    assert_eq!(p.edit(Edit::Enabled(false)), Ok(true));
    assert!(!p.enabled);
    assert_eq!(p.edit(Edit::Enabled(false)), Ok(false));
    assert_eq!(p.edit(Edit::Hidden(false)), Ok(false));
    assert_eq!(p.edit(Edit::Hidden(true)), Ok(true));
    assert!(p.hidden);
    assert_eq!(p.edit(Edit::Hidden(true)), Ok(false));
    assert_eq!(p.edit(Edit::Hidden(false)), Ok(true));
    assert!(!p.hidden);
    assert_eq!(p.edit(Edit::RememberOpens(false)), Ok(false));
    assert_eq!(p.edit(Edit::RememberOpens(true)), Ok(true));
    assert!(p.remember_opens);
    assert_eq!(p.edit(Edit::RememberOpens(true)), Ok(false));
    assert_eq!(p.edit(Edit::RememberOpens(false)), Ok(true));
    assert!(!p.remember_opens);
    // On unless the user hides it.
    assert_eq!(p.edit(Edit::ContentSnippets(true)), Ok(false));
    assert_eq!(p.edit(Edit::ContentSnippets(false)), Ok(true));
    assert!(!p.content_snippets);
    assert_eq!(p.edit(Edit::ContentSnippets(true)), Ok(true));
    assert!(p.content_snippets);
}

#[test]
fn types_are_chosen_by_name_and_all_of_them_is_no_choice() {
    let types = |names: &[&str]| Edit::ContentTypes(names.iter().map(|n| n.to_string()).collect());
    let mut p = policy();
    assert_eq!(p.content_type_names(), ["text", "office", "ebook", "html", "pdf"]);
    assert_eq!(
        p.edit(types(&["pdf", "html", "office", "ebook", "text"])),
        Ok(false)
    );
    assert_eq!(p.edit(types(&["office", "office"])), Ok(true));
    assert_eq!(p.content_types, Some(vec![Group::Office]));
    assert_eq!(p.content_type_names(), ["office"]);
    assert_eq!(p.edit(types(&["office"])), Ok(false));
    for bad in [&[][..], &[""], &["Office"], &["office", "mail"], &["text,office"]] {
        assert_eq!(p.edit(types(bad)), Err(EditError::UnknownType), "{bad:?}");
    }
    assert_eq!(p.content_types, Some(vec![Group::Office]));
    // Types that are added later are read too then.
    assert_eq!(
        p.edit(types(&["pdf", "html", "office", "ebook", "text"])),
        Ok(true)
    );
    assert_eq!(p.content_types, None);
    // The error says what there is.
    let text = EditError::UnknownType.to_string();
    assert!(Group::ALL.iter().all(|g| text.contains(g.name())), "{text}");
    assert_eq!(EditError::UnknownType.name(), "UnknownType");
}

#[test]
fn roots_are_added_and_removed_once() {
    let t = TempDir::new();
    let dir = t.dir("projects");
    let mut p = policy();
    assert_eq!(p.edit(Edit::AddRoot(dir.clone())), Ok(true));
    assert_eq!(p.roots, [PathBuf::from("/home/u"), dir.clone()]);
    assert_eq!(p.edit(Edit::AddRoot(dir.clone())), Ok(false));
    assert_eq!(p.roots.len(), 2);
    assert_eq!(p.edit(Edit::RemoveRoot(dir.clone())), Ok(true));
    assert_eq!(p.roots, [PathBuf::from("/home/u")]);
    assert_eq!(p.edit(Edit::RemoveRoot(dir)), Ok(false));
    assert_eq!(p.edit(Edit::RemoveRoot("/never/there".into())), Ok(false));
    // The home root (which need not exist) can be removed, and anything absolute with it.
    assert_eq!(p.edit(Edit::RemoveRoot("/home/u".into())), Ok(true));
    assert!(p.roots.is_empty());
}

#[test]
fn exclusions_are_added_and_removed_once_and_need_not_exist() {
    let mut p = policy();
    assert_eq!(p.edit(Edit::AddExclude("/home/u/Private".into())), Ok(true));
    assert_eq!(p.edit(Edit::AddExclude("/home/u/Private".into())), Ok(false));
    assert_eq!(p.edit(Edit::AddExclude("/does/not/exist".into())), Ok(true));
    assert_eq!(p.edit(Edit::AddExclude("/".into())), Ok(true));
    assert_eq!(p.excludes.len(), 3);
    assert_eq!(p.edit(Edit::RemoveExclude("/home/u/Private".into())), Ok(true));
    assert_eq!(p.edit(Edit::RemoveExclude("/home/u/Private".into())), Ok(false));
    assert_eq!(p.edit(Edit::RemoveExclude("/home/u/other".into())), Ok(false));
    assert_eq!(p.excludes, [PathBuf::from("/does/not/exist"), PathBuf::from("/")]);
}

#[test]
fn a_root_must_be_an_absolute_folder_that_is_not_a_system_one() {
    let t = TempDir::new();
    let file = t.file("a-file");
    let mut p = policy();
    let before = p.clone();
    let refuse = |p: &mut Policy, path: &str| p.edit(Edit::AddRoot(path.into()));
    assert_eq!(refuse(&mut p, "relative/dir"), Err(EditError::NotAbsolute));
    assert_eq!(refuse(&mut p, ""), Err(EditError::NotAbsolute));
    assert_eq!(refuse(&mut p, "/home/u/../other"), Err(EditError::NotAbsolute));
    assert_eq!(refuse(&mut p, "/.."), Err(EditError::NotAbsolute));
    assert_eq!(refuse(&mut p, "/"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/proc"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/proc/x"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/sys"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/sys/kernel"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/dev"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/dev/shm"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/run"), Err(EditError::SystemFolder));
    assert_eq!(refuse(&mut p, "/run/user/1000"), Err(EditError::SystemFolder));
    // Whole components: /runner is not /run.
    assert_eq!(refuse(&mut p, "/runner"), Err(EditError::NotAFolder));
    assert_eq!(refuse(&mut p, "/devices"), Err(EditError::NotAFolder));
    assert_eq!(
        p.edit(Edit::AddRoot(file.clone())),
        Err(EditError::NotAFolder),
        "a file"
    );
    assert_eq!(
        p.edit(Edit::AddRoot(t.path("missing"))),
        Err(EditError::NotAFolder)
    );
    assert_eq!(
        p.edit(Edit::AddRoot(file.join("below"))),
        Err(EditError::NotAFolder)
    );
    assert_eq!(p, before, "a refused edit changes nothing");
}

#[test]
fn an_exclusion_must_be_absolute_without_dotdot() {
    let mut p = policy();
    let before = p.clone();
    for path in ["relative", "", "./x", "/a/../b", "/.."] {
        assert_eq!(
            p.edit(Edit::AddExclude(path.into())),
            Err(EditError::NotAbsolute),
            "{path:?}"
        );
    }
    // System folders are fine to exclude.
    assert_eq!(p.edit(Edit::AddExclude("/proc".into())), Ok(true));
    assert_eq!(p.excludes, [PathBuf::from("/proc")]);
    p.excludes.clear();
    assert_eq!(p, before);
}

#[test]
fn edit_errors_have_dbus_names_and_texts_without_paths() {
    assert_eq!(EditError::NotAbsolute.name(), "NotAbsolute");
    assert_eq!(EditError::SystemFolder.name(), "SystemFolder");
    assert_eq!(EditError::NotAFolder.name(), "NotAFolder");
    for e in [
        EditError::NotAbsolute,
        EditError::SystemFolder,
        EditError::NotAFolder,
    ] {
        let text = e.to_string();
        assert!(!text.is_empty() && !text.contains('/'), "{text}");
    }
}

fn odd(bytes: &[u8]) -> PathBuf {
    PathBuf::from(OsString::from_vec(bytes.to_vec()))
}

#[test]
fn escaped_paths_round_trip() {
    for raw in [
        &b"/home/u/plain"[..],
        b"/a\\b",
        b"/a\\\\b",
        b"/a\nb",
        b"/a\r\n\tb",
        b"/a\xffb\xfe",
        b"/caf\xc3\xa9 \xe2\x82\xac",
        b"/\\x41 literal",
        b"/with space and = and #",
        b"/\x01\x7f",
    ] {
        let path = odd(raw);
        let text = escape_path(&path);
        assert!(!text.contains('\n') && !text.contains('\0'), "{text:?}");
        assert_eq!(unescape_path(&text).as_deref(), Some(path.as_path()), "{text}");
    }
    assert_eq!(escape_path(Path::new("/a\\b")), "/a\\\\b");
    assert_eq!(escape_path(Path::new("/a\nb")), "/a\\x0ab");
    assert_eq!(escape_path(&odd(b"/a\xffb")), "/a\\xffb");
    assert_eq!(escape_path(Path::new("/plain")), "/plain");
    assert_eq!(
        unescape_path("/a\\x0ab").unwrap().as_os_str().as_bytes(),
        b"/a\nb"
    );
    assert_eq!(
        unescape_path("/a\\xFFb").unwrap().as_os_str().as_bytes(),
        b"/a\xffb"
    );
}

#[test]
fn unescaping_refuses_what_is_not_an_escaped_absolute_path() {
    for text in [
        "", "relative", "a/b", "./a", "~/a", "/a\\x00b", "/a\\x00", "/a\\q", "/a\\", "/a\\x", "/a\\x4",
        "/a\\xzz", "/a\\x+1", "/a\\x-1", "/a\\ x41", "/a\\n",
    ] {
        assert_eq!(unescape_path(text), None, "{text:?}");
    }
}

#[test]
fn add_root_checks_the_folder_a_symlink_resolves_to() {
    let t = TempDir::new();
    let system = t.path("system-link");
    symlink("/dev", &system).unwrap();
    let real = t.dir("projects");
    let link = t.path("projects-link");
    symlink(real, &link).unwrap();
    let mut p = policy();
    let before = p.clone();
    assert_eq!(p.edit(Edit::AddRoot(system)), Err(EditError::SystemFolder));
    assert_eq!(p, before);
    assert_eq!(p.edit(Edit::AddRoot(link.clone())), Ok(true));
    assert_eq!(p.roots, [PathBuf::from("/home/u"), link]);
}

#[cfg(target_os = "linux")]
#[test]
fn resolved_policy_follows_root_links_and_excludes_both_names_of_a_folder() {
    let t = TempDir::new();
    let root = t.dir("home");
    let private = t.dir("home/private");
    let root_link = t.path("root-link");
    let private_link = root.join("private-link");
    symlink(&root, &root_link).unwrap();
    symlink(&private, &private_link).unwrap();
    let mut p = Policy::default_for(&root_link, b"");
    p.excludes.push(private_link.clone());
    let resolved = vesper_search::daemon::resolved(&p);
    assert_eq!(resolved.roots, [root]);
    assert_eq!(resolved.excludes, [private_link, private]);
}
