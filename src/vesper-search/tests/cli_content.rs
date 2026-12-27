//! cli_content.rs
//!
//! `index --content` and what `query` makes of it, from end to end: the real program, its
//! locked-down helper, real files. Names that need no type table, so it runs anywhere.
//!
//! Author: Kayyleb
//! Created: 2026-12-26
//! License: GPL-3.0-or-later

mod common;

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Output;

use common::{TempDir, output_with_timeout};
use vesper_search::content::Identity;
use vesper_search::store::Store;

struct Index {
    dir: TempDir,
    home: PathBuf,
    db: PathBuf,
}

impl Index {
    fn new() -> Index {
        let dir = TempDir::new();
        let home = dir.dir("home");
        let db = dir.path("my index.sqlite");
        Index { dir, home, db }
    }

    fn write(&self, name: &str, text: &str) -> PathBuf {
        let path = self.home.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, text).unwrap();
        path
    }

    fn text_index(&self) -> PathBuf {
        self.dir.path("my index.sqlite.content")
    }

    fn run(&self, args: &[&str]) -> Output {
        output_with_timeout(self.dir.command().args(args))
    }

    /// What it says.
    fn index(&self, more: &[&str]) -> String {
        let mut args = vec!["index", "--db", self.db.to_str().unwrap()];
        args.extend(more);
        args.push(self.home.to_str().unwrap());
        let out = self.run(&args);
        assert!(out.status.success(), "{out:?}");
        assert!(out.stdout.is_empty());
        String::from_utf8(out.stderr).unwrap()
    }

    fn query(&self, args: &[&str]) -> String {
        let mut all = vec!["query", "--db", self.db.to_str().unwrap()];
        all.extend(args);
        let out = self.run(&all);
        assert!(out.status.success() && out.stderr.is_empty(), "{out:?}");
        String::from_utf8(out.stdout).unwrap()
    }
}

fn line(path: &Path) -> String {
    format!("{}\n", path.display())
}

#[test]
fn documents_are_read_and_found_by_their_text() {
    let i = Index::new();
    let birds = i.write("Docs/birds.text", "The heron stood by\nthe river all morning.");
    let heron = i.write("heron.text", "Nothing about it here.");
    let said = i.index(&["--content"]);
    assert!(
        said.contains("read 2 documents (0 in part), 0 unchanged"),
        "{said}"
    );
    // By name first, then by text, with the text.
    let snippet = "    The heron stood by the river all morning.\n";
    assert_eq!(
        i.query(&["heron"]),
        line(&heron) + &line(&birds) + snippet,
        "a name comes first"
    );
    assert_eq!(i.query(&["river", "morning"]), line(&birds) + snippet);
    assert_eq!(i.query(&["-0", "river"]), format!("{}\0", birds.display()));
    assert_eq!(i.query(&["--limit", "1", "heron"]), line(&heron));
    assert_eq!(i.query(&["--limit", "1", "river"]), line(&birds) + snippet);
    assert_eq!(i.query(&["ext:pdf", "river"]), "");

    let said = i.index(&["--content"]);
    assert!(
        said.contains("read 0 documents (0 in part), 2 unchanged"),
        "{said}"
    );
    i.write("Docs/birds.text", "A grebe, now.");
    i.index(&["--content"]);
    assert_eq!(i.query(&["river"]), "");
    assert_eq!(i.query(&["grebe"]), line(&birds) + "    A grebe, now.\n");
}

#[test]
fn secrets_stay_out_and_nothing_says_where_they_are() {
    let i = Index::new();
    i.write("token.text", &format!("heron glpat{}", "-MADEUPMADEUP1234MADE"));
    i.write(".private/a.text", "heron");
    i.write("Passwords/a.text", "heron");
    i.write("ok.text", "a heron");
    let said = i.index(&["--content", "--hidden"]);
    assert!(said.contains("read 1 documents"), "{said}");
    assert!(said.contains("3 skipped"), "{said}");
    assert!(
        !said.contains("home") && !said.contains(".text") && !said.contains("heron"),
        "{said}"
    );
    assert_eq!(i.query(&["heron"]).lines().count(), 2);
    let bytes = fs::read(i.text_index()).unwrap();
    assert!(!bytes.windows(6).any(|w| w == b"MADEUP"));
}

#[test]
fn a_deleted_document_leaves_nothing_in_the_file() {
    let i = Index::new();
    for n in 0..200 {
        i.write(
            &format!("{n}.text"),
            &format!("Qwertzuiop{n} {}", "filler ".repeat(200)),
        );
    }
    i.index(&["--content"]);
    let has = |what: &[u8]| {
        let bytes = fs::read(i.text_index()).unwrap();
        let wal = fs::read(i.dir.path("my index.sqlite.content-wal")).unwrap_or_default();
        bytes.windows(what.len()).any(|w| w == what) || wal.windows(what.len()).any(|w| w == what)
    };
    assert!(has(b"Qwertzuiop77 "));
    for n in 0..200 {
        fs::remove_file(i.home.join(format!("{n}.text"))).unwrap();
    }
    i.index(&["--content"]);
    assert!(!has(b"Qwertzuiop"));
}

#[test]
fn a_folder_hidden_since_is_not_shown() {
    let i = Index::new();
    i.write("Store/a.text", "a heron");
    i.index(&["--content"]);
    assert_eq!(i.query(&["heron"]).lines().count(), 2);
    i.write("Store/.gpg-id", "me");
    assert_eq!(i.query(&["heron"]), "");
}

#[test]
fn the_search_people_use_has_text_only_when_that_is_on() {
    let i = Index::new();
    let path = i.write("a.text", "a heron");
    let home = i.home.to_str().unwrap();
    let default = i.dir.path("state/vesper/search/index.sqlite");
    for args in [
        &["index", "--content", home][..],
        &["index", "--content", "--db", default.to_str().unwrap(), home],
    ] {
        let out = i.run(args);
        assert_eq!(out.status.code(), Some(2), "{out:?}");
        assert!(String::from_utf8_lossy(&out.stderr).contains("ctl content on"));
    }
    assert!(!i.dir.path("state").exists());
    assert!(i.run(&["index", home]).status.success());
    let text = default.with_file_name("content.sqlite");
    assert!(!text.exists());
    // Nor is it shown if there is one.
    let store = Store::open(&default).unwrap();
    store.attach_content(&text).unwrap();
    let id = store.find(&path).unwrap().unwrap();
    let identity = Identity::of(&path).unwrap();
    store.put_text(id, &identity, "text", 1, "a heron").unwrap();
    drop(store);
    let out = i.run(&["query", "heron"]);
    assert!(out.status.success() && out.stdout.is_empty(), "{out:?}");
    assert!(i.run(&["ctl", "content", "on"]).status.success());
    let out = i.run(&["query", "heron"]);
    let found = String::from_utf8_lossy(&out.stdout).into_owned();
    assert!(found.starts_with(path.to_str().unwrap()), "{out:?}");
    assert!(found.contains("a heron"), "{out:?}");
    // One from another version is the daemon's to make again: "index --content" is refused here.
    let db = rusqlite::Connection::open(&text).unwrap();
    db.execute("UPDATE meta SET value = 999 WHERE key = 'schema'", [])
        .unwrap();
    drop(db);
    let out = i.run(&["query", "heron"]);
    let said = String::from_utf8_lossy(&out.stderr).into_owned();
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    assert!(
        said.contains("another version") && !said.contains("index --content"),
        "{said}"
    );
    assert!(i.run(&["ctl", "content", "off"]).status.success());
    assert!(!text.exists());
    assert_eq!(i.run(&["query", "--content", "x"]).status.code(), Some(2));
}

#[test]
fn without_content_the_text_index_goes_but_not_somebody_else_s_file() {
    let i = Index::new();
    i.write("a.text", "a heron");
    i.index(&["--content"]);
    assert!(i.text_index().exists());
    i.index(&[]);
    assert!(!i.text_index().exists());
    assert_eq!(i.query(&["heron"]), "");

    fs::write(i.text_index(), "my own notes").unwrap();
    i.index(&[]);
    assert_eq!(i.query(&["heron"]), "");
    let out = i.run(&[
        "index",
        "--content",
        "--db",
        i.db.to_str().unwrap(),
        i.home.to_str().unwrap(),
    ]);
    assert!(!out.status.success());
    assert_eq!(fs::read_to_string(i.text_index()).unwrap(), "my own notes");
}

#[test]
fn the_text_index_is_never_found_itself() {
    let mut i = Index::new();
    i.db = i.home.join("index.sqlite");
    i.write("a.text", "a heron");
    i.index(&["--content"]);
    i.index(&["--content"]);
    assert!(i.home.join("content.sqlite").exists());
    assert_eq!(i.query(&["sqlite"]), "");
    assert_eq!(i.query(&["content"]), "");
}

#[test]
fn a_names_index_made_anew_keeps_the_texts_and_a_damaged_text_index_is_read_again() {
    let i = Index::new();
    let path = i.write("a.text", "a heron");
    i.index(&["--content"]);
    for end in ["", "-wal", "-shm"] {
        // The last two are there after a search.
        let _ = fs::remove_file(i.dir.path(&format!("my index.sqlite{end}")));
    }
    let said = i.index(&["--content"]);
    assert!(
        said.contains("read 0 documents (0 in part), 1 unchanged"),
        "{said}"
    );
    assert_eq!(i.query(&["heron"]), line(&path) + "    a heron\n");

    let mut bytes = fs::read(i.text_index()).unwrap();
    bytes[4096..].fill(0x55);
    fs::write(i.text_index(), bytes).unwrap();
    let said = i.index(&["--content"]);
    assert!(said.contains("read 1 documents"), "{said}");
    assert_eq!(i.query(&["heron"]), line(&path) + "    a heron\n");
}

/// An index of 60 texts, damaged where only their words are: that isn't looked at first.
fn damaged() -> Index {
    let i = Index::new();
    write_texts(&i, "heron");
    i.index(&["--content"]);
    let mut bytes = fs::read(i.text_index()).unwrap();
    let from = bytes.len() / 4096 / 3 * 4096;
    bytes[from..].fill(0x55);
    fs::write(i.text_index(), bytes).unwrap();
    i
}

fn write_texts(i: &Index, word: &str) {
    for n in 0..60 {
        // Words of their own, so that the index of the words has many pages.
        let mut words = String::new();
        for w in 0..400 {
            words += &format!("{word}{n}x{w} ");
        }
        i.write(&format!("{n}.text"), &words);
    }
}

#[test]
fn damage_that_shows_when_old_texts_are_deleted_is_repaired() {
    let i = damaged();
    write_texts(&i, "grebe");
    let said = i.index(&["--content"]);
    assert!(said.contains("read 60 documents"), "{said}");
    assert_eq!(i.query(&["-0", "grebe7x7"]).matches('\0').count(), 1);
    assert_eq!(i.query(&["heron7x7"]), "");
}

#[test]
fn damage_that_shows_in_the_crawl_is_repaired() {
    let i = damaged();
    for n in 1..60 {
        fs::remove_file(i.home.join(format!("{n}.text"))).unwrap();
    }
    let said = i.index(&["--content"]);
    assert!(said.contains("read 1 documents"), "{said}");
    assert_eq!(i.query(&["-0", "heron0x7"]).matches('\0').count(), 1);
    assert_eq!(i.query(&["heron7x7"]), "");
}

#[test]
fn damage_is_repaired_though_no_document_changed_and_names_are_found_meanwhile() {
    let i = damaged();
    let query = |word: &str| {
        let out = i.run(&["query", "-0", "--db", i.db.to_str().unwrap(), word]);
        (
            out.status.code(),
            out.stdout,
            String::from_utf8(out.stderr).unwrap(),
        )
    };
    i.write("heron7x7.text", "x");
    let named = i.home.join("heron7x7.text");
    // Not read yet; the name isn't in the index either.
    let (code, out, said) = query("heron7x7");
    assert!((code, out.len()) == (Some(1), 0) && said.contains("run vesper-search index --content"));
    let said = i.index(&["--content"]);
    assert!(said.contains("read 61 documents"), "{said}");
    let (code, out, said) = query("heron7x7");
    assert_eq!((code, said.as_str()), (Some(0), ""));
    assert_eq!(out.iter().filter(|b| **b == 0).count(), 2);

    let mut bytes = fs::read(i.text_index()).unwrap();
    let from = bytes.len() / 4096 / 3 * 4096;
    bytes[from..].fill(0x55);
    fs::write(i.text_index(), bytes).unwrap();
    let (code, out, said) = query("heron7x7");
    assert_eq!(code, Some(1));
    assert_eq!(
        out,
        format!("{}\0", named.display()).as_bytes(),
        "the name is found"
    );
    assert!(
        said.contains("only names were searched") && !said.contains("home"),
        "{said}"
    );
    assert!(i.index(&["--content"]).contains("read 61 documents"));
    assert_eq!(query("heron7x7").0, Some(0));
}

/// Without a helper nothing is read, but what was deleted still has to go.
#[cfg(target_os = "linux")]
#[test]
fn without_a_helper_deleted_texts_go_all_the_same() {
    use std::os::unix::process::CommandExt;
    if common::is_root() {
        // The limit below isn't for root.
        return;
    }
    let i = Index::new();
    write_texts(&i, "Qwertzuiop");
    i.index(&["--content"]);
    for n in 0..60 {
        fs::remove_file(i.home.join(format!("{n}.text"))).unwrap();
    }
    i.write("new.text", "a heron");
    let mut command = i.dir.command();
    command
        .args(["index", "--content", "--db"])
        .arg(&i.db)
        .arg(&i.home);
    // It may not start another process.
    // SAFETY: only a system call between fork and exec.
    unsafe {
        command.pre_exec(|| {
            let few = libc::rlimit {
                rlim_cur: 0,
                rlim_max: 0,
            };
            match libc::setrlimit(libc::RLIMIT_NPROC, &few) {
                0 => Ok(()),
                _ => Err(std::io::Error::last_os_error()),
            }
        });
    }
    let out = output_with_timeout(&mut command);
    assert_eq!(out.status.code(), Some(1), "{out:?}");
    for file in [i.text_index(), i.dir.path("my index.sqlite.content-wal")] {
        let bytes = fs::read(file).unwrap_or_default();
        assert!(!bytes.windows(10).any(|w| w == b"Qwertzuiop"));
    }
    assert!(i.index(&["--content"]).contains("read 1 documents"));
}

/// Its folder is on home's drive, but what is in it isn't. Mounted in a namespace of its own,
/// which nobody else sees and which goes with the program. Skipped where that isn't allowed (in
/// CI's container); the Debian test machine allows it.
#[cfg(target_os = "linux")]
#[test]
fn a_file_mounted_from_elsewhere_is_not_read() {
    use std::process::Command;
    let private = |script: &str| {
        let mut command = Command::new("unshare");
        // Root needs no user namespace, and in one couldn't enter other users' folders.
        let new = if common::is_root() { "-m" } else { "-rm" };
        command.args([new, "sh", "-ec", script, "sh"]);
        command
    };
    let allowed = private("mount --bind /etc/hostname /etc/hostname").output();
    if !allowed.is_ok_and(|out| out.status.success()) {
        return;
    }
    let i = Index::new();
    let (on_it, other) = (i.write("a.text", "a heron"), i.dir.file("other"));
    fs::write(&other, "a grebe").unwrap();
    i.write("b.text", "a finch");
    let mut command = private(r#"mount --bind "$1" "$2"; HOME=$3 exec "$4" index --content --db "$5" "$3""#);
    command
        .args([&other, &on_it, &i.home])
        .arg(env!("CARGO_BIN_EXE_vesper-search"))
        .arg(&i.db);
    let out = output_with_timeout(&mut command);
    let said = String::from_utf8(out.stderr).unwrap();
    assert!(out.status.success(), "{said}");
    assert!(
        said.contains("read 1 documents") && said.contains("1 left for"),
        "{said}"
    );
}

/// Every page of a small text index in turn, emptied. What is left open when the damage shows
/// must not get in the way of the repair.
#[test]
fn whichever_page_is_damaged_one_run_repairs_it() {
    let i = Index::new();
    for n in 0..12 {
        i.write(&format!("{n}.text"), &format!("heron{n} ").repeat(900));
    }
    i.index(&["--content"]);
    let good = fs::read(i.text_index()).unwrap();
    let pages = good.len() / 4096;
    assert!((15..80).contains(&pages), "{pages}");
    for page in 1..pages {
        let mut bytes = good.clone();
        bytes[page * 4096..][..4096].fill(0);
        fs::write(i.text_index(), bytes).unwrap();
        // A file that changed has its old text deleted, on the way to the damage.
        i.write("3.text", &format!("heron3 {page}"));
        i.index(&["--content"]);
        assert!(i.query(&["heron7"]).contains("/7.text\n"), "page {page}");
    }
}

#[test]
fn a_damaged_letter_in_a_text_is_repaired() {
    for changed in [false, true] {
        let i = Index::new();
        for n in 0..3 {
            i.write(&format!("{n}.text"), &format!("a heron number{n}"));
        }
        i.index(&["--content"]);
        let db = rusqlite::Connection::open(i.text_index()).unwrap();
        let bad = "UPDATE bodies SET text = CAST(x'6120ff6865726f6e' AS TEXT) WHERE id = 2";
        assert_eq!(db.execute(bad, []).unwrap(), 1);
        drop(db);
        if changed {
            for n in 0..3 {
                i.write(&format!("{n}.text"), &format!("a grebe number{n}"));
            }
        }
        let said = i.index(&["--content"]);
        assert!(said.contains("read 3 documents"), "{said}");
        assert!(i.query(&["number1"]).contains("/1.text\n"));
    }
}

/// No daemon cleans an index of one's own: the command does it, if much was deleted.
#[test]
fn words_of_many_deleted_documents_are_gone_after_the_next_run() {
    let i = Index::new();
    let mut n = 7u64;
    let mut gone = Vec::new();
    for k in 0..300 {
        let start = if k % 2 == 0 { "qz" } else { "k" };
        let own = if k % 2 == 0 { "gone" } else { "number" };
        let mut text = format!("{start}{own}{k} ");
        while text.len() < 12_000 {
            n = n
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            text.push_str(&format!("{start}{:x} ", (n >> 33) % 5000 * 7_919));
        }
        let path = i.write(&format!("{k}.text"), &text);
        if k % 2 == 0 {
            gone.push(path);
        }
    }
    i.index(&["--content"]);
    for path in gone {
        fs::remove_file(path).unwrap();
    }
    i.index(&["--content"]);
    // Without `qz`, which FTS5 leaves out if the word before has it too.
    let bytes = fs::read(i.text_index()).unwrap();
    assert!(!bytes.windows(4).any(|w| w == b"gone"));
    assert_ne!(i.query(&["knumber1"]), "");
}
