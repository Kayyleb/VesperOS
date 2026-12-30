//! text.rs
//!
//! Text files, and what the program for PDFs writes.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

#![no_main]

use libfuzzer_sys::fuzz_target;
use vesper_search::extract::Group;
use vesper_search::{pdf, text_file};
use vesper_search_fuzz::check;

fuzz_target!(|input: &[u8]| {
    for whole in [true, false] {
        check(
            Group::Text,
            text_file::decode(input, whole).map(|text| (text, whole)),
        );
        check(Group::Pdf, Ok(pdf::tidy(input, !whole)));
    }
});
