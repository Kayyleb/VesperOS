//! main.rs
//!
//! Command-line tool for the index. Prints counts and timings to stderr, results to
//! stdout; never logs a query.
//!
//! Author: Kayyleb
//! Created: 2026-12-10
//! License: GPL-3.0-or-later

use std::ffi::{OsStr, OsString};
use std::fs::{self, Permissions};
use std::io::{self, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::Instant;

use vesper_search::crawl::crawl;
use vesper_search::policy::{self, Policy};
use vesper_search::query::parse;
use vesper_search::rules::Rules;
use vesper_search::search::search_query;
use vesper_search::store::{self, Store};
use vesper_search::{showable, stored_rules};

const USAGE: &str = "usage:
  vesper-search index [--db FILE] [--exclude DIR]... [--hidden] ROOT...
  vesper-search query [--db FILE] [--limit N] [-0] TEXT...
  vesper-search daemon [--db FILE]
  vesper-search ctl COMMAND (status, policy, pause, resume, reindex, on, off,
                    add PATH, remove PATH, exclude PATH, include PATH,
                    hidden on|off, reset)

index   crawls the ROOT folders into the index (replacing its roots and exclusions)
query   prints the paths of the best matches, one per line; TEXT may hold the
        launcher's filters: ext:pdf;odt type:image file: folder: in:NAME
daemon  keeps the index current, following the search policy, and answers the
        launcher and Settings on the session bus (Linux)
ctl     file search's controls: through the daemon when it runs, else on the
        policy file (off also deletes the index)
-0      ends each path with a NUL byte instead (a name may contain a newline)
--db    the index file (default: $XDG_STATE_HOME/vesper/search/index.sqlite)

The policy ($XDG_CONFIG_HOME/vesper/search.conf) applies to the default index: with
file search off, query shows nothing and daemon deletes the index.";

enum Fail {
    Usage(String),
    Other(String),
}

impl<E: std::fmt::Display> From<E> for Fail {
    fn from(e: E) -> Self {
        Fail::Other(e.to_string())
    }
}

fn main() -> ExitCode {
    // Started by the index for itself, so not in the usage. Before anything else: it locks
    // itself in, and what ran before stays in reach of a crafted file.
    if std::env::args_os().nth(1).is_some_and(|a| a == "extract-worker") {
        vesper_search::extract_worker::main()
    }
    match run(std::env::args_os().skip(1).collect()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(Fail::Usage(m)) => {
            eprintln!("vesper-search: {m}\n{USAGE}");
            ExitCode::from(2)
        }
        Err(Fail::Other(m)) => {
            eprintln!("vesper-search: {m}");
            ExitCode::from(1)
        }
    }
}

fn default_db() -> Result<PathBuf, Fail> {
    let state = match std::env::var_os("XDG_STATE_HOME") {
        Some(s) if Path::new(&s).is_absolute() => PathBuf::from(s),
        _ => match std::env::var_os("HOME") {
            Some(h) if !h.is_empty() => PathBuf::from(h).join(".local/state"),
            _ => {
                return Err(Fail::Other(
                    "neither XDG_STATE_HOME nor HOME is set; use --db".into(),
                ));
            }
        },
    };
    Ok(state.join("vesper/search/index.sqlite"))
}

/// An absolute form of `p`, with symbolic links resolved when it exists.
fn absolute(p: &OsStr) -> Result<PathBuf, Fail> {
    let p = Path::new(p);
    if let Ok(c) = fs::canonicalize(p) {
        return Ok(c);
    }
    Ok(std::env::current_dir()?.join(p))
}

/// The index file as given (made absolute) and, if that is a link, the file it points
/// to: never indexed or shown, even with --hidden. Call once the index exists.
fn private_dbs(db: &Path) -> Result<Vec<PathBuf>, Fail> {
    // Resolve the folder, not the name: the name may be a link, and both are private.
    let dir = db
        .parent()
        .filter(|d| !d.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    let given = match db.file_name() {
        Some(name) => absolute(dir.as_os_str())?.join(name),
        None => absolute(db.as_os_str())?,
    };
    let mut paths = vec![given.clone()];
    if let Ok(real) = fs::canonicalize(db) {
        if real != given {
            paths.push(real);
        }
    }
    Ok(paths)
}

fn with_private(mut rules: Rules, db: &Path) -> Result<Rules, Fail> {
    for p in private_dbs(db)? {
        rules = rules.with_private(&p);
    }
    Ok(rules)
}

fn value(args: &mut std::vec::IntoIter<OsString>, flag: &str) -> Result<OsString, Fail> {
    args.next()
        .ok_or_else(|| Fail::Usage(format!("{flag} needs a value")))
}

fn run(args: Vec<OsString>) -> Result<(), Fail> {
    if args.first().is_some_and(|c| c == "ctl") {
        return ctl(&args[1..]);
    }
    let mut args = args.into_iter();
    let command = args.next().ok_or_else(|| Fail::Usage("no command".into()))?;
    let mut db: Option<PathBuf> = None;
    let mut excludes: Vec<PathBuf> = Vec::new();
    let mut hidden = false;
    let mut limit: usize = 20;
    let mut nul = false;
    let mut rest: Vec<OsString> = Vec::new();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--db") => db = Some(PathBuf::from(value(&mut args, "--db")?)),
            Some("--exclude") if command == "index" => {
                excludes.push(absolute(&value(&mut args, "--exclude")?)?)
            }
            Some("--hidden") if command == "index" => hidden = true,
            Some("-0") if command == "query" => nul = true,
            Some("--limit") if command == "query" => {
                let v = value(&mut args, "--limit")?;
                limit = v
                    .to_str()
                    .and_then(|s| s.parse().ok())
                    .filter(|n| *n > 0)
                    .ok_or_else(|| Fail::Usage("--limit needs a positive number".into()))?;
            }
            Some("--") => {
                rest.extend(args.by_ref());
                break;
            }
            // Not echoed for query: it may be search text that starts with "--".
            Some(a) if a.starts_with("--") && command == "index" => {
                return Err(Fail::Usage(format!("unknown option {a}")));
            }
            Some(a) if a.starts_with("--") => {
                return Err(Fail::Usage(
                    "unknown option (put -- before TEXT that starts with --)".into(),
                ));
            }
            _ => rest.push(arg),
        }
    }
    // The policy file governs the default index, however it is named.
    let default = match (&db, default_db()) {
        (None, _) => true,
        (Some(d), Ok(def)) => same_index(d, &def),
        (Some(_), Err(_)) => false,
    };
    let db = match db {
        Some(d) => d,
        None => default_db()?,
    };
    match command.to_str() {
        Some("index") => index(&db, rest, excludes, hidden, default),
        Some("query") => query(&db, rest, limit, nul, default),
        Some("daemon") if rest.is_empty() => daemon(&db),
        Some("daemon") => Err(Fail::Usage("daemon takes no arguments".into())),
        _ => Err(Fail::Usage(format!(
            "unknown command {}",
            command.to_string_lossy()
        ))),
    }
}

/// Whether `a` and `b` name the same index file: the same file if both exist, else the
/// same resolved path.
fn same_index(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (fs::metadata(a), fs::metadata(b)) {
        (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
        _ => resolved(a).is_some_and(|x| resolved(b).is_some_and(|y| x == y)),
    }
}

/// `p` made absolute with its nearest existing folder resolved (the file, and folders
/// above it, may not exist yet).
fn resolved(p: &Path) -> Option<PathBuf> {
    let p = std::path::absolute(p).ok()?;
    let mut rest = Vec::new();
    let mut at = p.as_path();
    loop {
        if let Ok(real) = fs::canonicalize(at) {
            return Some(rest.iter().rev().fold(real, |acc, part| acc.join(part)));
        }
        rest.push(at.file_name()?.to_owned());
        at = at.parent()?;
    }
}

fn index(
    db: &Path,
    roots: Vec<OsString>,
    excludes: Vec<PathBuf>,
    hidden: bool,
    default: bool,
) -> Result<(), Fail> {
    if roots.is_empty() {
        return Err(Fail::Usage("index needs at least one ROOT folder".into()));
    }
    // File search off means no default index: it isn't made again here.
    if default {
        policy_rules()?;
    }
    let roots = roots.iter().map(|r| absolute(r)).collect::<Result<Vec<_>, _>>()?;
    for r in &roots {
        if !r.is_dir() {
            // No path in the message: errors may end up in logs (step 2's journal).
            return Err(Fail::Other("a ROOT is not a folder".into()));
        }
    }
    if let Some(dir) = db.parent().filter(|d| !d.as_os_str().is_empty()) {
        if !dir.exists() {
            fs::create_dir_all(dir)?;
            fs::set_permissions(dir, Permissions::from_mode(0o700))?;
        }
    }
    let _lock = match store::lock_writer(db) {
        Err(store::Error::InUse) if default => {
            return Err(Fail::Other(
                "the daemon keeps this index; use vesper-search ctl reindex".into(),
            ));
        }
        other => other?,
    };
    let started = Instant::now();
    let rules = Rules::new(roots.clone(), excludes.clone(), hidden)
        .with_default_excludes()
        .with_system_mounts()?;
    let rules = with_private(rules, db)?;
    let store = Store::open(db)?;
    // All at once, before crawling: searches follow the new policy straight away.
    store.set_policy(&roots, &excludes, hidden)?;
    let stats = crawl(&store, &rules)?;
    eprintln!(
        "vesper-search: indexed {} entries ({} unreadable, {} removed) in {} ms",
        stats.entries,
        stats.errors,
        stats.swept,
        started.elapsed().as_millis()
    );
    Ok(())
}

#[cfg(target_os = "linux")]
fn daemon(db: &Path) -> Result<(), Fail> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|h| h.is_absolute())
        .ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let policy = policy::default_path().ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let db = std::path::absolute(db)?;
    vesper_search::daemon::run(&vesper_search::daemon::Options { db, policy, home }).map_err(Fail::Other)
}

#[cfg(not(target_os = "linux"))]
fn daemon(_: &Path) -> Result<(), Fail> {
    Err(Fail::Other("the daemon needs Linux (inotify)".into()))
}

fn ctl(args: &[OsString]) -> Result<(), Fail> {
    use vesper_search::ctl::{self, Error, Places};
    let request = ctl::parse(args).map_err(|e| Fail::Usage(e.to_string()))?;
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|h| h.is_absolute())
        .ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let policy = policy::default_path().ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let places = Places {
        db: default_db()?,
        policy,
        home,
    };
    ctl::run(request, &places, &mut io::stdout().lock()).map_err(|e| match e {
        Error::Usage(m) => Fail::Usage(m),
        Error::Failed(m) => Fail::Other(m),
    })
}

/// The policy file's rules for the default index, and whether opens are remembered; None
/// when there is no policy file. File search off is an error.
fn policy_rules() -> Result<Option<(Rules, bool)>, Fail> {
    let Some(path) = policy::default_path() else {
        return Ok(None);
    };
    let Some(mut p) = Policy::load(&path)? else {
        return Ok(None);
    };
    if !p.enabled {
        return Err(Fail::Other("file search is off".into()));
    }
    for r in p.roots.iter_mut().chain(p.excludes.iter_mut()) {
        if let Ok(real) = fs::canonicalize(&*r) {
            *r = real;
        }
    }
    Ok(Some((
        Rules::new(p.roots, p.excludes, p.hidden)
            .with_default_excludes()
            .with_system_mounts()?,
        p.remember_opens,
    )))
}

fn query(db: &Path, words: Vec<OsString>, limit: usize, nul: bool, default: bool) -> Result<(), Fail> {
    let text = words
        .iter()
        .map(|w| w.to_str().ok_or_else(|| Fail::Usage("TEXT must be UTF-8".into())))
        .collect::<Result<Vec<_>, _>>()?
        .join(" ");
    if text.trim().is_empty() {
        return Err(Fail::Usage("query needs TEXT".into()));
    }
    // Search off is checked first: it holds whether or not an index exists.
    let from_policy = if default { policy_rules()? } else { None };
    let store = match Store::open_read(db) {
        Err(store::Error::Io(e)) if e.kind() == io::ErrorKind::NotFound => {
            return Err(Fail::Other("no index yet; run vesper-search index first".into()));
        }
        Err(store::Error::OldSchema) => {
            return Err(Fail::Other(
                "the index was made by another version; run vesper-search index again".into(),
            ));
        }
        other => other?,
    };
    // The default index follows the policy file, which the daemon also follows; another
    // index follows what is stored in it.
    // Opens count only when the policy file says they are remembered.
    let (rules, opens) = match from_policy {
        Some(r) => r,
        None => (stored_rules(&store)?, false),
    };
    let rules = with_private(rules, db)?;
    let hits = search_query(&store, &parse(&text), limit, &|p| showable(&rules, p), opens)?;
    let mut out = io::stdout().lock();
    for h in hits {
        out.write_all(h.path.as_os_str().as_bytes())?;
        out.write_all(if nul { b"\0" } else { b"\n" })?;
    }
    out.flush()?;
    Ok(())
}
