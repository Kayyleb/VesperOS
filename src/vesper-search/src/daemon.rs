//! `vesper-search daemon` (Linux): keeps the index current until it is stopped.
//!
//! Reads the policy first. With search off it deletes the index (finishing a delete
//! left half done) and exits without walking anything. Otherwise it takes the writer
//! lock, opens the index, lowers its own priority to idle (CPU and I/O), and waits on
//! inotify, the mount table and signals. Logs counts and timings only.

use std::fs;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use crate::inotify::Inotify;
use crate::live::{Engine, Never, Notify, STEP};
use crate::policy::Policy;
use crate::store::{self, Store};

/// How long events wait before they are applied together.
const BATCH: Duration = Duration::from_secs(2);
/// Applied sooner when this many are queued.
const BATCH_EVENTS: usize = 4096;
/// How often to retry emptying the WAL after deletes when a reader blocked it.
const CHECKPOINT_RETRY: Duration = Duration::from_secs(30);
/// After the first half of a rename, how long to wait for the second.
const PAIR_WAIT: Duration = Duration::from_millis(10);

pub struct Options {
    pub db: PathBuf,
    pub policy: PathBuf,
    pub home: PathBuf,
}

pub fn run(opts: &Options) -> Result<(), String> {
    // The descriptor that signals mount changes is opened before the table is read, so
    // a mount made in between is either in the table or signalled.
    let mounts =
        fs::File::open("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
    let mountinfo =
        fs::read("/proc/self/mountinfo").map_err(|e| format!("can't read the mount table: {e}"))?;
    let policy = match Policy::load(&opts.policy).map_err(|e| e.to_string())? {
        Some(p) => p,
        None => {
            // First start: write the default, so Settings shows what is in effect.
            let p = Policy::default_for(&opts.home, &mountinfo);
            p.save(&opts.policy)
                .map_err(|e| format!("can't write the search policy: {e}"))?;
            p
        }
    };
    if let Some(dir) = opts.db.parent() {
        if !dir.exists() && policy.enabled {
            fs::create_dir_all(dir).map_err(|e| e.to_string())?;
            fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700))
                .map_err(|e| e.to_string())?;
        }
    }
    if !policy.enabled {
        // Off really means off: no index, no walk. A missing folder means no index.
        if opts.db.parent().is_some_and(|d| d.exists()) {
            let _lock = store::lock_writer(&opts.db).map_err(|e| e.to_string())?;
            store::delete_index(&opts.db).map_err(|e| e.to_string())?;
        }
        eprintln!("vesper-search: file search is off");
        return Ok(());
    }
    let mut policy = policy;
    // Roots and exclusions are kept resolved, as the index stores paths.
    for p in policy.roots.iter_mut().chain(policy.excludes.iter_mut()) {
        if let Ok(real) = fs::canonicalize(&*p) {
            *p = real;
        }
    }
    let _lock = store::lock_writer(&opts.db).map_err(|e| e.to_string())?;
    let store = Store::open(&opts.db).map_err(|e| e.to_string())?;
    lower_priority();
    let signals = signal_fd().map_err(|e| format!("can't set up signals: {e}"))?;
    let inotify = Inotify::new().map_err(|e| format!("can't start inotify: {e}"))?;
    let started = Instant::now();
    let mut engine = Engine::start(store, &policy, inotify, &mountinfo, &private_files(&opts.db))
        .map_err(|e| e.to_string())?;
    eprintln!(
        "vesper-search: started in {} ms, {} folders watched, {} walks queued",
        started.elapsed().as_millis(),
        engine.notify.watches(),
        engine.walks_queued()
    );
    let gate = Never;
    let mut first_pending: Option<Instant> = None;
    let mut walks_logged = 0;
    loop {
        let timeout = if engine.has_work(&gate) {
            0
        } else if let Some(t) = first_pending {
            BATCH.saturating_sub(t.elapsed()).as_millis() as i32
        } else if engine.needs_checkpoint {
            // Deleted names still in the WAL (a reader blocked emptying it): retry.
            CHECKPOINT_RETRY.as_millis() as i32
        } else {
            -1
        };
        let mut fds = [
            poll_fd(engine.notify.raw_fd(), libc::POLLIN),
            poll_fd(mounts.as_raw_fd(), libc::POLLPRI),
            poll_fd(signals.as_raw_fd(), libc::POLLIN),
        ];
        // SAFETY: fds is a valid array of pollfd for its length.
        let n = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) };
        if n < 0 && std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
            return Err(format!("poll: {}", std::io::Error::last_os_error()));
        }
        if fds[2].revents != 0 {
            break;
        }
        if fds[0].revents != 0 {
            let events = engine.notify.read();
            engine.queue(events);
            if engine.awaits_pair() {
                let mut one = [poll_fd(engine.notify.raw_fd(), libc::POLLIN)];
                // SAFETY: as above.
                unsafe { libc::poll(one.as_mut_ptr(), 1, PAIR_WAIT.as_millis() as i32) };
                let more = engine.notify.read();
                engine.queue(more);
            }
            if engine.pending() > 0 && first_pending.is_none() {
                first_pending = Some(Instant::now());
            }
        }
        if fds[1].revents & (libc::POLLPRI | libc::POLLERR) != 0 {
            // New rules first, so queued events under a new Vault mount are skipped.
            let text = fs::read("/proc/self/mountinfo").map_err(|e| e.to_string())?;
            engine.mounts_changed(&text, &policy).map_err(|e| e.to_string())?;
        }
        engine.flush_deleted().map_err(|e| e.to_string())?;
        let due = first_pending.is_some_and(|t| t.elapsed() >= BATCH)
            || engine.pending() >= BATCH_EVENTS
            || (engine.pending() > 0 && engine.has_work(&gate));
        if due {
            engine.apply().map_err(|e| e.to_string())?;
            first_pending = None;
        }
        if engine.has_work(&gate) {
            engine.step(&gate, STEP).map_err(|e| e.to_string())?;
            if engine.status.walks_done != walks_logged && engine.walks_queued() == 0 {
                walks_logged = engine.status.walks_done;
                eprintln!(
                    "vesper-search: index current: {} entries, {} unreadable, {} folders not watched",
                    engine.store.entry_count().unwrap_or(0),
                    engine.status.errors,
                    engine.unwatched.len()
                );
            }
        }
    }
    engine.apply().map_err(|e| e.to_string())?;
    engine.store.checkpoint().map_err(|e| e.to_string())?;
    eprintln!("vesper-search: stopped");
    Ok(())
}

/// The index and its side files: never indexed, even with hidden files on.
fn private_files(db: &Path) -> Vec<PathBuf> {
    let mut out = vec![db.to_path_buf()];
    if let Ok(real) = fs::canonicalize(db) {
        if real != db {
            out.push(real);
        }
    }
    out
}

fn poll_fd(fd: i32, events: libc::c_short) -> libc::pollfd {
    libc::pollfd {
        fd,
        events,
        revents: 0,
    }
}

/// Idle CPU scheduling and the idle I/O class: indexing yields to everything else.
fn lower_priority() {
    let param = libc::sched_param { sched_priority: 0 };
    // SAFETY: plain syscalls on the calling thread; failure leaves the priority as is.
    unsafe {
        libc::sched_setscheduler(0, libc::SCHED_IDLE, &param);
        const IOPRIO_WHO_PROCESS: libc::c_long = 1;
        const IOPRIO_CLASS_IDLE: libc::c_long = 3;
        libc::syscall(
            libc::SYS_ioprio_set,
            IOPRIO_WHO_PROCESS,
            0,
            IOPRIO_CLASS_IDLE << 13,
        );
    }
}

/// SIGTERM, SIGINT and SIGHUP, delivered through a descriptor (so `poll` sees them)
/// instead of interrupting the writer mid-transaction.
fn signal_fd() -> std::io::Result<OwnedFd> {
    // SAFETY: the set is initialized by sigemptyset before use; the calls only change
    // this thread's signal mask and create a descriptor.
    // Blocked here, before any other thread exists (2b's), so all threads inherit it.
    unsafe {
        // Zeroed first: sigemptyset may not write every byte of the type.
        let mut set: libc::sigset_t = std::mem::zeroed();
        libc::sigemptyset(&mut set);
        for s in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
            libc::sigaddset(&mut set, s);
        }
        let rc = libc::pthread_sigmask(libc::SIG_BLOCK, &set, std::ptr::null_mut());
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        let fd = libc::signalfd(-1, &set, libc::SFD_CLOEXEC);
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(OwnedFd::from_raw_fd(fd))
    }
}
