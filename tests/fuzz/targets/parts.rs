//! parts.rs
//!
//! Office documents and books again, with the archive made around the input: what is in the XML.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

#![no_main]

use libfuzzer_sys::fuzz_target;
use vesper_search::extract::MAX_OFFICE;
use vesper_search::{epub, office};
use vesper_search_fuzz::{archive, check};

fuzz_target!(|input: &[u8]| {
    let made = archive(input);
    check(office::read(&made[..], MAX_OFFICE));
    check(epub::read(&made[..], MAX_OFFICE));
});
