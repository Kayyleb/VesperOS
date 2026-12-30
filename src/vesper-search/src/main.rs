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
use std::sync::Arc;
use std::time::{Duration, Instant};

use vesper_search::content::{self, Budget, Identity, Shown};
use vesper_search::crawl::crawl;
use vesper_search::documents::read_documents;
use vesper_search::extract::{Helpers, Kind, Worker};
use vesper_search::mime::MimeTable;
use vesper_search::never_read::{Choice, NeverRead};
use vesper_search::policy::{self, Policy};
use vesper_search::query::{Query, parse};
use vesper_search::rules::Rules;
use vesper_search::search::{Hit, search_query};
use vesper_search::store::{self, Store};
use vesper_search::{showable, stored_rules};

const USAGE: &str = "usage:
  vesper-search index [--db FILE] [--exclude DIR]... [--hidden] [--content] ROOT...
  vesper-search query [--db FILE] [--limit N] [-0] TEXT...
  vesper-search daemon [--db FILE] [--own-helpers]
  vesper-search ctl COMMAND (status, policy, pause, resume, reindex, on, off,
                    add PATH, remove PATH, exclude PATH, include PATH,
                    hidden on|off, reset, content on|off|now|unread,
                    content limit MIB, content types LIST|all,
                    content snippets on|off,
                    content exclude PATH, content include PATH)

index   crawls the ROOT folders into the index (replacing its roots and exclusions)
query   prints the paths of the best matches, one per line; TEXT may hold the
        launcher's filters: ext:pdf;odt type:image file: folder: in:NAME
        A file found by its text is followed by a line of it, after four spaces, unless
        content snippets is off
daemon  keeps the index current, following the search policy, and answers the
        launcher and Settings on the session bus (Linux)
ctl     file search's controls: through the daemon when it runs, else on the
        policy file (off also deletes the index). content on reads text documents too
        while the computer is plugged in and nobody uses it, so that they are found by what
        they say; content off deletes their text; content limit is how large that index may
        get, 64 to 65536, before the oldest documents make room; content types is what is read,
        of text, office (Word, Excel, PowerPoint and LibreOffice), ebook (EPUB), html (web
        pages) and pdf, with a comma between them, or all; content snippets off shows files found by
        their text without a line of it; content exclude is a folder whose files are found by
        name, but whose text isn't read
--content  also reads the text documents and keeps their text beside FILE, never those
        that are hidden or look like keys or passwords. Needs --db: the default index has
        ctl content on. Without it, a text index beside FILE is deleted
--own-helpers  starts the helpers that read documents itself instead of asking systemd, which
        locks them in better: for tests
-0      ends each path with a NUL byte instead (a name may contain a newline), and
        prints no text
--db    the index file (default: $XDG_STATE_HOME/vesper/search/index.sqlite)

The policy ($XDG_CONFIG_HOME/vesper/search.conf) applies to the default index: with
file search off, query shows nothing and daemon deletes the index.";

enum Fail {
    Usage(String),
    Other(String),
    /// `ctl content off` deleted the text, but couldn't change the setting.
    NotSaved(String),
}

impl<E: std::fmt::Display> From<E> for Fail {
    fn from(e: E) -> Self {
        Fail::Other(e.to_string())
    }
}

fn main() -> ExitCode {
    // Started by the index for itself, so not in the usage. Before anything else: it locks
    // itself in, and what ran before stays in reach of a crafted file.
    for kind in [Kind::Own, Kind::Pdf] {
        if std::env::args_os().nth(1).is_some_and(|a| a == kind.command()) {
            vesper_search::extract_worker::main(kind)
        }
    }
    vesper_search::name_no_text_in_panics();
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
        // vesper-file-search tells it from text that is left.
        Err(Fail::NotSaved(m)) => {
            eprintln!("vesper-search: {m}");
            ExitCode::from(3)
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
/// to, and its text index: never indexed or shown, even with --hidden. Call once the index
/// exists.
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
    paths.push(content::path_beside(db)?);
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
    let mut documents = false;
    let mut limit: usize = 20;
    let mut nul = false;
    let mut own_helpers = false;
    let mut proc = PathBuf::from("/proc");
    let mut rest: Vec<OsString> = Vec::new();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--db") => db = Some(PathBuf::from(value(&mut args, "--db")?)),
            Some("--exclude") if command == "index" => {
                excludes.push(absolute(&value(&mut args, "--exclude")?)?)
            }
            Some("--hidden") if command == "index" => hidden = true,
            Some("--content") if command == "index" => documents = true,
            Some("-0") if command == "query" => nul = true,
            Some("--own-helpers") if command == "daemon" => own_helpers = true,
            // For tests, so not in the usage text.
            Some("--proc") if command == "daemon" => proc = PathBuf::from(value(&mut args, "--proc")?),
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
        Some("index") if documents && default => Err(Fail::Usage(
            "--content needs --db FILE: for the default index there is vesper-search ctl content on".into(),
        )),
        Some("index") => index(&db, rest, excludes, hidden, default, documents),
        Some("query") => query(&db, rest, limit, nul, default),
        Some("daemon") if rest.is_empty() => daemon(&db, own_helpers, proc),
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
    documents: bool,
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
    let rules = Rules::new(roots.clone(), excludes.clone(), hidden)
        .with_default_excludes()
        .with_system_mounts()?;
    let rules = with_private(rules, db)?;
    let store = Store::open(db)?;
    // All at once, before crawling: searches follow the new policy straight away.
    store.set_policy(&roots, &excludes, hidden)?;
    let text = content::path_beside(db)?;
    if !documents {
        if !default {
            match store.delete_content(&text) {
                // Somebody else's file of that name.
                Err(store::Error::NotAnIndex) => {}
                other => other?,
            }
        }
        return Ok(crawl_names(&store, &rules)?);
    }
    // Before the crawl, so that a file that is gone takes its text along.
    store.attach_content(&text)?;
    let never = NeverRead::system()?;
    let work = || {
        store.check_content()?;
        crawl_names(&store, &rules)?;
        read_texts(&store, &rules, &never)
    };
    match work() {
        // A damaged text index is made again, from the files, wherever the damage shows.
        Err(e) if e.needs_rebuild() => {
            // The crawl may have been in the middle of one; there may be none.
            let _ = store.rollback();
            store.delete_content(&text)?;
            store.attach_content(&text)?;
            Ok(work()?)
        }
        other => Ok(other?),
    }
}

fn crawl_names(store: &Store, rules: &Rules) -> store::Result<()> {
    let started = Instant::now();
    let stats = crawl(store, rules)?;
    eprintln!(
        "vesper-search: indexed {} entries ({} unreadable, {} removed) in {} ms",
        stats.entries,
        stats.errors,
        stats.swept,
        started.elapsed().as_millis()
    );
    Ok(())
}

/// Reads the documents among the names just crawled, and empties the text index of all that
/// was deleted.
fn read_texts(store: &Store, rules: &Rules, never: &NeverRead) -> store::Result<()> {
    let started = Instant::now();
    let program = std::env::current_exe()?;
    let mut helpers = Helpers::new(|kind| Worker::spawn(&program, kind));
    store.rekey_content()?;
    // Those that aren't read again, as a helper fails, are checked too.
    store.settle_noted()?;
    // Nothing is renamed on the way here, as far as this can know: the last look at once.
    for at in [Duration::ZERO, content::LAST_LOOK] {
        store.settle(rules, never, &Identity::of, at, Duration::MAX)?;
    }
    let read = read_documents(store, rules, never, &MimeTable::system(), &mut |file, group| {
        helpers.read(file, group)
    });
    if read.as_ref().is_err_and(store::Error::needs_rebuild) {
        return read.map(drop);
    }
    // A few of the deleted texts at a time. Also when no file can be read: every run would
    // leave them there.
    while store.owes_texts() {
        store.checkpoint()?;
    }
    // And their words, if they were many. No daemon does that for an index of one's own.
    while store.texts_due(store::unix_now())? == content::Due::Now {
        store.clean_texts(vesper_search::live::CLEAN_PAGES, store::unix_now())?;
    }
    let empty = store.checkpoint()?;
    let stats = read?;
    if !empty {
        eprintln!("vesper-search: deleted text stays in the index until the next run: it is being read");
    }
    eprintln!(
        "vesper-search: read {} documents ({} in part), {} unchanged, {} skipped, {} failed, {} left for \
         the next run, {} removed, in {} ms",
        stats.read,
        stats.partial,
        stats.kept,
        stats.skipped,
        stats.failed,
        stats.later,
        stats.removed,
        started.elapsed().as_millis()
    );
    Ok(())
}

#[cfg(target_os = "linux")]
fn daemon(db: &Path, own_helpers: bool, proc: PathBuf) -> Result<(), Fail> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|h| h.is_absolute())
        .ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let policy = policy::default_path().ok_or_else(|| Fail::Other("HOME is not set".into()))?;
    let db = std::path::absolute(db)?;
    let options = vesper_search::daemon::Options {
        db,
        policy,
        home,
        own_helpers,
        proc,
    };
    vesper_search::daemon::run(&options).map_err(Fail::Other)
}

#[cfg(not(target_os = "linux"))]
fn daemon(_: &Path, _: bool, _: PathBuf) -> Result<(), Fail> {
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
        Error::NotSaved(_) => Fail::NotSaved(e.to_string()),
    })
}

/// The policy file, with its rules for the default index; None when there is none. File search off
/// is an error.
fn policy_rules() -> Result<Option<(Rules, Policy)>, Fail> {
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
    p.content_excludes = policy::with_real(&p.content_excludes);
    Ok(Some((
        Rules::new(p.roots.clone(), p.excludes.clone(), p.hidden)
            .with_default_excludes()
            .with_system_mounts()?,
        p,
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
    // So do texts: one that is left there although the policy says off isn't shown.
    let snippets = !nul && from_policy.as_ref().is_none_or(|(_, p)| p.content_snippets);
    let (rules, opens, texts) = match from_policy {
        Some((rules, p)) => (rules, p.remember_opens, p.content.then(|| p.choice())),
        None => (stored_rules(&store)?, false, (!default).then(Choice::default)),
    };
    let rules = with_private(rules, db)?;
    let query = parse(&text);
    let names = search_query(&store, &query, limit, &|p| showable(&rules, p), opens)?;
    // Without a usable text index there still are the names.
    let (shown, problem) = match texts {
        None => (content::merge(names, &[], limit), None),
        Some(choice) => {
            match with_documents(&store, db, &query, &names, limit, (&rules, &choice), snippets) {
                Ok(shown) => (shown, None),
                Err(e) => {
                    let problem = if e.needs_rebuild() {
                        // The daemon's is its to make again.
                        let hint = if default {
                            ""
                        } else {
                            "; run vesper-search index --content again"
                        };
                        Fail::Other(format!(
                            "the text index is damaged or from another version, so only names were searched{hint}"
                        ))
                    } else {
                        e.into()
                    };
                    (content::merge(names, &[], limit), Some(problem))
                }
            }
        }
    };
    let mut out = io::stdout().lock();
    for s in shown {
        out.write_all(s.hit.path.as_os_str().as_bytes())?;
        out.write_all(if nul { b"\0" } else { b"\n" })?;
        if let Some(snippet) = s.snippet {
            writeln!(out, "    {snippet}")?;
        }
    }
    out.flush()?;
    problem.map_or(Ok(()), Err)
}

/// The results by name, then those by text, if the index at `db` has a text index, with a
/// line of the text if asked for `snippets`. Not of files outside the rules, or that the user
/// chose not to have read.
fn with_documents(
    store: &Store,
    db: &Path,
    query: &Query,
    names: &[Hit],
    limit: usize,
    (rules, choice): (&Rules, &Choice),
    snippets: bool,
) -> store::Result<Vec<Shown>> {
    let search = || -> store::Result<Vec<Shown>> {
        let mut found = content::Found::default();
        if store.attach_content_read(&content::path_beside(db)?)? {
            // Asked again here: a folder may have been hidden since its files were read.
            // Only needed to tell which files are of the types that were chosen.
            let table = choice.types.as_ref().map(|_| MimeTable::system());
            let never = NeverRead::system()?.with(choice, &Arc::new(table.unwrap_or_default()));
            let keep = |p: &Path| showable(rules, p) && never.file(p).is_none();
            found = content::search_content(store, query, limit, &keep, Budget::unlimited())?;
        }
        let mut shown = content::merge(names.to_vec(), &found.hits, limit);
        if snippets && store.has_content() {
            content::snippets(store, &query.text, &mut shown, Budget::unlimited().until)?;
        }
        Ok(shown)
    };
    match search() {
        // Somebody else's file of that name.
        Err(store::Error::NotAnIndex) => Ok(content::merge(names.to_vec(), &[], limit)),
        other => other,
    }
}
