//! idle.rs
//!
//! The Wayland idle client against a stand-in compositor on a socket pair.
//!
//! Author: Kayyleb
//! Created: 2026-12-15
//! License: GPL-3.0-or-later

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;
use vesper_search::idle::{Arg, IdleWatch, TIMEOUT, encode};

#[cfg(target_os = "linux")]
mod common;

/// Reads whole messages the client sent: (object, opcode, body).
fn requests(server: &mut UnixStream, count: usize) -> Vec<(u32, u32, Vec<u8>)> {
    server.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let mut buf = Vec::new();
    let mut out = Vec::new();
    while out.len() < count {
        let mut chunk = [0u8; 512];
        let n = server.read(&mut chunk).unwrap();
        assert!(n > 0, "the client closed");
        buf.extend_from_slice(&chunk[..n]);
        while buf.len() >= 8 {
            let object = u32::from_ne_bytes(buf[0..4].try_into().unwrap());
            let word = u32::from_ne_bytes(buf[4..8].try_into().unwrap());
            let size = (word >> 16) as usize;
            if buf.len() < size {
                break;
            }
            out.push((object, word & 0xffff, buf[8..size].to_vec()));
            buf.drain(..size);
        }
    }
    out
}

fn words(body: &[u8]) -> Vec<u32> {
    body.chunks(4)
        .map(|c| u32::from_ne_bytes(c.try_into().unwrap()))
        .collect()
}

/// Reads until the client reports something or `tries` reads pass.
fn read_until(w: &mut IdleWatch) -> std::io::Result<Option<bool>> {
    for _ in 0..200 {
        match w.read()? {
            Some(v) => return Ok(Some(v)),
            None => std::thread::sleep(Duration::from_millis(5)),
        }
    }
    Ok(None)
}

fn announce(server: &mut UnixStream, globals: &[(u32, &str)]) {
    for (name, iface) in globals {
        server
            .write_all(&encode(2, 0, &[Arg::Uint(*name), Arg::Str(iface), Arg::Uint(1)]))
            .unwrap();
    }
    server.write_all(&encode(3, 0, &[Arg::Uint(0)])).unwrap();
}

#[test]
fn asks_for_a_five_minute_notice_and_reports_idle_and_resumed() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    let first = requests(&mut server, 2);
    // wl_display.get_registry(2), wl_display.sync(3)
    assert_eq!((first[0].0, first[0].1, words(&first[0].2)), (1, 1, vec![2]));
    assert_eq!((first[1].0, first[1].1, words(&first[1].2)), (1, 0, vec![3]));
    announce(
        &mut server,
        &[(3, "wl_compositor"), (7, "wl_seat"), (9, "ext_idle_notifier_v1")],
    );
    assert_eq!(read_until(&mut w).unwrap(), None);
    let asks = requests(&mut server, 3);
    // wl_registry.bind(9, "ext_idle_notifier_v1", 1, 4), written out by hand: the
    // string's length counts its NUL (21), padded to 24 bytes with zeros.
    assert_eq!((asks[0].0, asks[0].1), (2, 0));
    let mut want = Vec::new();
    for w in [9u32, 21] {
        want.extend_from_slice(&w.to_ne_bytes());
    }
    want.extend_from_slice(b"ext_idle_notifier_v1\0\0\0\0");
    for w in [1u32, 4] {
        want.extend_from_slice(&w.to_ne_bytes());
    }
    assert_eq!(asks[0].2, want);
    // wl_registry.bind(7, "wl_seat", 1, 5): length 8, no padding needed.
    let mut want = Vec::new();
    for w in [7u32, 8] {
        want.extend_from_slice(&w.to_ne_bytes());
    }
    want.extend_from_slice(b"wl_seat\0");
    for w in [1u32, 5] {
        want.extend_from_slice(&w.to_ne_bytes());
    }
    assert_eq!((asks[1].0, asks[1].1), (2, 0));
    assert_eq!(asks[1].2, want);
    // ext_idle_notifier_v1.get_idle_notification(6, 300000, seat 5)
    assert_eq!((asks[2].0, asks[2].1), (4, 1));
    assert_eq!(words(&asks[2].2), vec![6, TIMEOUT.as_millis() as u32, 5]);
    assert_eq!(TIMEOUT, Duration::from_secs(300));
    assert!(!w.idle());
    // The seat's capabilities are ignored; idled and resumed are reported once each.
    server.write_all(&encode(5, 0, &[Arg::Uint(3)])).unwrap();
    server.write_all(&encode(6, 0, &[])).unwrap();
    assert_eq!(read_until(&mut w).unwrap(), Some(true));
    assert!(w.idle());
    server.write_all(&encode(6, 0, &[])).unwrap();
    assert_eq!(read_until(&mut w).unwrap(), None);
    server.write_all(&encode(6, 1, &[])).unwrap();
    assert_eq!(read_until(&mut w).unwrap(), Some(false));
}

#[test]
fn messages_split_across_reads_are_put_together() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    announce(&mut server, &[(7, "wl_seat"), (9, "ext_idle_notifier_v1")]);
    read_until(&mut w).unwrap();
    requests(&mut server, 3);
    let idled = encode(6, 0, &[]);
    server.write_all(&idled[..5]).unwrap();
    assert_eq!(w.read().unwrap(), None);
    server.write_all(&idled[5..]).unwrap();
    assert_eq!(read_until(&mut w).unwrap(), Some(true));
}

#[test]
fn a_compositor_without_the_protocol_is_an_error() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    announce(&mut server, &[(7, "wl_seat")]);
    let e = read_until(&mut w).unwrap_err();
    assert_eq!(e.kind(), std::io::ErrorKind::Unsupported);
}

#[test]
fn a_compositor_without_a_seat_yet_is_a_different_error() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    announce(&mut server, &[(9, "ext_idle_notifier_v1")]);
    let e = read_until(&mut w).unwrap_err();
    assert_eq!(e.kind(), std::io::ErrorKind::NotFound);
}

#[test]
fn the_watch_counts_as_set_up_once_the_notification_is_asked_for() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    assert!(!w.watching());
    announce(&mut server, &[(7, "wl_seat"), (9, "ext_idle_notifier_v1")]);
    read_until(&mut w).unwrap();
    requests(&mut server, 3);
    assert!(w.watching());
}

#[cfg(target_os = "linux")]
#[test]
fn connecting_to_a_compositor_with_a_full_queue_fails_at_once_instead_of_waiting() {
    use std::os::fd::AsRawFd;
    let t = common::TempDir::new();
    let path = t.path("wayland-full");
    let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
    // A backlog of none: Linux lets one connection wait, and that one is never accepted.
    // SAFETY: listen on a descriptor the listener owns.
    assert_eq!(unsafe { libc::listen(listener.as_raw_fd(), 0) }, 0);
    let _waiting = UnixStream::connect(&path).unwrap();
    let (tx, rx) = std::sync::mpsc::channel();
    let at = path.clone();
    std::thread::spawn(move || {
        let _ = tx.send(IdleWatch::connect(&at).map(|_| ()).map_err(|e| e.kind()));
    });
    let got = rx.recv_timeout(Duration::from_secs(3));
    // Closing the listener ends a connect that waited.
    drop(listener);
    assert_eq!(
        got.expect("the connect waited for the compositor"),
        Err(std::io::ErrorKind::WouldBlock)
    );
}

#[test]
fn a_protocol_error_or_a_closed_connection_is_an_error() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    server
        .write_all(&encode(1, 0, &[Arg::Uint(1), Arg::Uint(0), Arg::Str("bad")]))
        .unwrap();
    assert!(read_until(&mut w).is_err());

    let (client, server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    drop(server);
    assert!(read_until(&mut w).is_err());
}

#[test]
fn a_malformed_size_is_an_error() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    let mut bad = encode(6, 0, &[]);
    // A size of 6 (not a multiple of 4), opcode 0.
    bad[4..8].copy_from_slice(&(6u32 << 16).to_ne_bytes());
    server.write_all(&bad).unwrap();
    assert_eq!(
        read_until(&mut w).unwrap_err().kind(),
        std::io::ErrorKind::InvalidData
    );
}

#[test]
fn the_header_holds_the_size_above_the_opcode() {
    // wl_display.sync(3): object 1, then size 12 << 16 | opcode 0, then the id.
    let msg = encode(1, 0, &[Arg::Uint(3)]);
    let mut want = Vec::new();
    for w in [1u32, 12 << 16, 3] {
        want.extend_from_slice(&w.to_ne_bytes());
    }
    assert_eq!(msg, want);
}

#[test]
fn the_seat_in_use_going_away_ends_the_watch_but_another_global_does_not() {
    let (client, mut server) = UnixStream::pair().unwrap();
    let mut w = IdleWatch::start(client).unwrap();
    requests(&mut server, 2);
    announce(
        &mut server,
        &[(3, "wl_compositor"), (7, "wl_seat"), (9, "ext_idle_notifier_v1")],
    );
    read_until(&mut w).unwrap();
    requests(&mut server, 3);
    server.write_all(&encode(2, 1, &[Arg::Uint(3)])).unwrap();
    server.write_all(&encode(6, 0, &[])).unwrap();
    assert_eq!(read_until(&mut w).unwrap(), Some(true));
    server.write_all(&encode(2, 1, &[Arg::Uint(7)])).unwrap();
    assert_eq!(
        read_until(&mut w).unwrap_err().kind(),
        std::io::ErrorKind::ConnectionReset
    );
}

#[test]
fn requests_wait_while_the_socket_is_full_and_go_out_whole() {
    let (client, mut server) = UnixStream::pair().unwrap();
    // Fill the client's send buffer before it starts.
    client.set_nonblocking(true).unwrap();
    let filler = vec![0u8; 4096];
    let mut sent = 0usize;
    loop {
        match (&client).write(&filler) {
            Ok(n) => sent += n,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => break,
            Err(e) => panic!("{e}"),
        }
    }
    let mut w = IdleWatch::start(client).unwrap();
    assert!(w.wants_write());
    // Drain the filler; then the two requests arrive whole.
    server.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let mut left = sent;
    let mut chunk = vec![0u8; 65536];
    while left > 0 {
        let n = server.read(&mut chunk[..left.min(65536)]).unwrap();
        left -= n;
    }
    for _ in 0..100 {
        w.flush().unwrap();
        if !w.wants_write() {
            break;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(!w.wants_write());
    let first = requests(&mut server, 2);
    assert_eq!((first[0].0, first[0].1, words(&first[0].2)), (1, 1, vec![2]));
    assert_eq!((first[1].0, first[1].1, words(&first[1].2)), (1, 0, vec![3]));
}
