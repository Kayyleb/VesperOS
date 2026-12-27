//! text_search.rs
//!
//! Searches the text of documents beside the search by name, on a thread with a connection of its
//! own, so that a slow answer never holds up the names (`docs/plans/content-search.md`, "Queries").
//!
//! The writer deletes and makes the text index again when it has to, and by then nobody else may
//! have it open: the text would stay on the disk as long as they do. So the connection is behind a
//! [`Gate`] that the writer's `Store` opens once it has attached the index and closes before it
//! detaches it.
//!
//! Author: Kayyleb
//! Created: 2026-12-27
//! License: GPL-3.0-or-later

use std::collections::HashSet;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use crate::content::{self, Budget, Shown};
use crate::never_read::NeverRead;
use crate::query::Query;
use crate::rules::Rules;
use crate::search::Hit;
use crate::showable;
use crate::store::{Error, Result, Store};

/// Since the query arrived: until when the best matches are looked for, then any matches, and until
/// when the reply waits for them and the text around them. The middle one leaves time to hand over
/// what was found.
pub const RANKED: Duration = Duration::from_millis(15);
pub const ANY: Duration = Duration::from_millis(24);
pub const REPLY: Duration = Duration::from_millis(30);

/// Lets the search thread at the text index, or not.
pub struct Gate {
    /// The names index; the text index is beside it.
    db: PathBuf,
    inside: Mutex<Inside>,
}

#[derive(Default)]
struct Inside {
    open: bool,
    store: Option<Store>,
    /// An error that says the index is damaged, for the writer.
    damaged: Option<Error>,
}

impl Gate {
    pub fn new(db: &Path) -> Arc<Gate> {
        Arc::new(Gate {
            db: db.to_path_buf(),
            inside: Mutex::default(),
        })
    }

    fn lock(&self) -> MutexGuard<'_, Inside> {
        self.inside.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn open(&self) {
        self.lock().open = true;
    }

    /// Waits for a search that is under way, then closes its connection.
    fn close(&self) {
        *self.lock() = Inside::default();
    }

    /// `f` with the connection, opened if it isn't yet. None while the gate is closed. After an
    /// error (in words for the log) the next one opens it again.
    fn with<T>(&self, f: impl FnOnce(&Store) -> Result<T>) -> Option<std::result::Result<T, String>> {
        let mut inside = self.lock();
        if !inside.open {
            return None;
        }
        let done = match inside.store.take() {
            Some(store) => Ok(store),
            None => self.connect(),
        }
        .and_then(|store| f(&store).map(|done| (store, done)));
        Some(match done {
            Ok((store, done)) => {
                inside.store = Some(store);
                Ok(done)
            }
            Err(e) => {
                let why = e.private();
                inside.damaged = Some(e).filter(Error::needs_rebuild);
                Err(why)
            }
        })
    }

    fn connect(&self) -> Result<Store> {
        let store = Store::open_beside_writer(&self.db)?;
        store.attach_content_beside_writer(&content::path_beside(&self.db)?)?;
        Ok(store)
    }
}

/// The writer's hold on a [`Gate`]. Dropped with its store, and then the gate is closed.
pub(crate) struct Key(pub Arc<Gate>);

impl Key {
    pub fn open(&self) {
        self.0.open();
    }

    pub fn close(&self) {
        self.0.close();
    }

    pub fn take_damaged(&self) -> Option<Error> {
        self.0.lock().damaged.take()
    }
}

impl Drop for Key {
    fn drop(&mut self) {
        self.0.close();
    }
}

/// What may never be read, with the places the user chose.
pub type Never = dyn Fn(&[PathBuf]) -> io::Result<NeverRead> + Send;

/// One query for the thread.
struct Ask {
    query: Query,
    limit: usize,
    rules: Arc<Rules>,
    chosen: Arc<Vec<PathBuf>>,
    came: Instant,
    to: Sender<Answer>,
}

enum Answer {
    Hits(Vec<Hit>),
    /// The text around the match in the file of this entry, if there is one to show.
    Snippet(i64, Option<String>),
}

/// The search thread. It ends when this is dropped.
pub struct TextSearch {
    asks: Sender<Ask>,
}

impl TextSearch {
    pub fn start(gate: Arc<Gate>, never: Box<Never>) -> io::Result<TextSearch> {
        let (asks, asked) = channel::<Ask>();
        std::thread::Builder::new().name("texts".into()).spawn(move || {
            let mut said = None;
            while let Ok(mut ask) = asked.recv() {
                // Only the newest is waited for.
                while let Ok(newer) = asked.try_recv() {
                    ask = newer;
                }
                let why = match gate.with(|store| answer(store, &ask, &never)) {
                    Some(done) => done.err(),
                    None => continue,
                };
                // Once, not at each letter that is typed.
                if let Some(why) = why.as_ref().filter(|_| why != said) {
                    eprintln!("vesper-search: searching the text of documents: {why}");
                }
                said = why;
            }
        })?;
        Ok(TextSearch { asks })
    }

    /// Starts to look for up to `limit` files with the text of `query`, which arrived at `came`.
    /// `rules` and the places the user `chosen` to have unread are those of now.
    pub fn ask(
        &self,
        query: &Query,
        limit: usize,
        rules: &Arc<Rules>,
        chosen: &Arc<Vec<PathBuf>>,
        came: Instant,
    ) -> Asked {
        let (to, from) = channel();
        // If the thread is gone, so is `to`, and nothing is waited for.
        let _ = self.asks.send(Ask {
            query: query.clone(),
            limit,
            rules: Arc::clone(rules),
            chosen: Arc::clone(chosen),
            came,
            to,
        });
        Asked {
            from,
            until: came + REPLY,
        }
    }
}

/// Finds and sends the files, then the text around each match, until nobody waits any more.
fn answer(store: &Store, ask: &Ask, never: &Never) -> Result<()> {
    if ask.came.elapsed() >= ANY {
        return Ok(());
    }
    // Asked again here: a folder may have been hidden since its files were read.
    let never = never(&ask.chosen)?;
    let keep = |p: &Path| showable(&ask.rules, p) && never.file(p).is_none();
    let budget = Budget {
        ranked: ask.came + RANKED,
        until: ask.came + ANY,
    };
    let found = content::search_content(store, &ask.query, ask.limit, &keep, budget)?;
    let ids: Vec<i64> = found.hits.iter().map(|h| h.id).collect();
    if ask.to.send(Answer::Hits(found.hits)).is_err() {
        return Ok(());
    }
    let until = ask.came + REPLY;
    for id in ids {
        if Instant::now() >= until {
            break;
        }
        let snippet = content::snippet(store, &ask.query.text, id, until)?;
        if ask.to.send(Answer::Snippet(id, snippet)).is_err() {
            break;
        }
    }
    Ok(())
}

/// An answer that is on its way.
pub struct Asked {
    from: Receiver<Answer>,
    until: Instant,
}

impl Asked {
    /// `names` with what was found, `total` in all, as [`content::merge`]. Waits for it, and for
    /// the text around the matches that are shown, but no longer than [`REPLY`] after the query
    /// arrived: what isn't there by then is left out.
    pub fn merge(self, names: Vec<Hit>, total: usize) -> Vec<Shown> {
        let next = || {
            let left = self.until.saturating_duration_since(Instant::now());
            self.from.recv_timeout(left).ok()
        };
        let Some(Answer::Hits(hits)) = next() else {
            return content::merge(names, &[], total);
        };
        let mut shown = content::merge(names, &hits, total);
        let mut missing: HashSet<i64> = shown.iter().filter(|s| s.text).map(|s| s.hit.id).collect();
        while !missing.is_empty() {
            let Some(Answer::Snippet(id, snippet)) = next() else {
                break;
            };
            if missing.remove(&id) {
                if let Some(s) = shown.iter_mut().find(|s| s.hit.id == id) {
                    s.snippet = snippet;
                }
            }
        }
        shown
    }
}
