//! archive.rs
//!
//! Office documents and books as they come: the archive itself, and OpenDocument in one XML file.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

#![no_main]

use libfuzzer_sys::fuzz_target;
use vesper_search::extract::{Group, MAX_OFFICE};
use vesper_search::{epub, office};
use vesper_search_fuzz::check;

fuzz_target!(|input: &[u8]| {
    check(Group::Office, office::read(input, MAX_OFFICE));
    check(Group::Ebook, epub::read(input, MAX_OFFICE));
});
