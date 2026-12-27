//! publication.rs
//!
//! Observe the two SQLite opens in a fresh create. The auto-extension is local to
//! this integration-test executable and runs synchronously, with no polling or sleeps.
//!
//! Author: Kayyleb
//! Created: 2026-12-11
//! License: GPL-3.0-or-later

mod common;

use std::ffi::{c_char, c_int};
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use common::TempDir;
use rusqlite::auto_extension::{cancel_auto_extension, init_auto_extension, register_auto_extension};
use rusqlite::{Connection, ffi};
use vesper_search::store::{Error, SCHEMA_VERSION, Store};

static FIXTURE: OnceLock<PathBuf> = OnceLock::new();

fn observe_open(conn: Connection) -> rusqlite::Result<()> {
    let path = Path::new(conn.path().unwrap());
    let dir = path.parent().unwrap();
    let fixture = FIXTURE.get().unwrap();
    assert_eq!(dir.parent(), Some(fixture.as_path()));
    let public = dir.join("index.sqlite");
    if path == public {
        // This is before Store can initialize or repair the published database.
        let version: i64 = conn.query_row("SELECT value FROM meta WHERE key='schema'", [], |r| r.get(0))?;
        assert_eq!(version, SCHEMA_VERSION);
        let incarnation: i64 =
            conn.query_row("SELECT value FROM meta WHERE key='incarnation'", [], |r| r.get(0))?;
        assert_ne!(incarnation, 0);
    } else {
        let hex = path
            .file_name()
            .unwrap()
            .to_str()
            .unwrap()
            .strip_prefix(".index.sqlite.new-")
            .unwrap();
        assert_eq!(hex.len(), 16);
        assert!(hex.bytes().all(|b| b.is_ascii_hexdigit()));
        assert_eq!(fs::metadata(path).unwrap().permissions().mode() & 0o777, 0o600);
        assert_eq!(
            fs::symlink_metadata(&public).unwrap_err().kind(),
            std::io::ErrorKind::NotFound
        );
        fs::hard_link(path, dir.join("witness")).unwrap();
        if dir == fixture.join("collision") {
            fs::write(public, b"arrived during creation").unwrap();
        } else if dir == fixture.join("winner") {
            fs::hard_link(fixture.join("incumbent.sqlite"), public).unwrap();
        }
    }
    Ok(())
}

unsafe extern "C" fn observe(
    db: *mut ffi::sqlite3,
    err: *mut *mut c_char,
    _: *const ffi::sqlite3_api_routines,
) -> c_int {
    // SAFETY: SQLite supplies both pointers. The callback never opens or closes a
    // connection or registers extensions. The rusqlite bridge catches panics.
    unsafe { init_auto_extension(db, err, observe_open) }
}

#[test]
#[cfg_attr(target_os = "macos", ignore = "system SQLite disables auto-extensions")]
fn publishes_the_initialized_staging_inode_only_if_the_name_is_free() {
    let t = TempDir::new();
    let success = t.dir("success");
    let collision = t.dir("collision");
    let winner = t.dir("winner").join("index.sqlite");
    let incumbent = t.path("incumbent.sqlite");
    let incarnation = Store::open(&incumbent).unwrap().incarnation().unwrap();
    FIXTURE.set(t.0.clone()).unwrap();
    // SAFETY: observe obeys SQLite's auto-extension restrictions (see above).
    unsafe { register_auto_extension(observe) }.unwrap();
    let db = success.join("index.sqlite");
    drop(Store::open(&db).unwrap());
    assert_eq!(
        fs::metadata(db).unwrap().ino(),
        fs::metadata(success.join("witness")).unwrap().ino()
    );

    let db = collision.join("index.sqlite");
    assert!(matches!(Store::open(&db), Err(Error::NotAnIndex)));
    // An index that wins the same race is reused with its original identity.
    assert_eq!(Store::open(&winner).unwrap().incarnation().unwrap(), incarnation);
    assert_eq!(
        fs::metadata(&winner).unwrap().ino(),
        fs::metadata(incumbent).unwrap().ino()
    );
    assert!(cancel_auto_extension(observe));
    assert_eq!(fs::read(&db).unwrap(), b"arrived during creation");
    // The loser still finished building a complete index and removed every staging name.
    let witness = collision.join("witness");
    assert_eq!(fs::read_dir(&collision).unwrap().count(), 2);
    assert_ne!(Store::open_read(&witness).unwrap().incarnation().unwrap(), 0);
}
