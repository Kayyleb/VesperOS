//! page.rs
//!
//! Web pages.
//!
//! Author: Kayyleb
//! Created: 2026-12-30
//! License: GPL-3.0-or-later

#![no_main]

use libfuzzer_sys::fuzz_target;
use vesper_search::extract::Group;
use vesper_search::html;
use vesper_search_fuzz::check;

fuzz_target!(|input: &[u8]| check(Group::Html, html::read(input)));
